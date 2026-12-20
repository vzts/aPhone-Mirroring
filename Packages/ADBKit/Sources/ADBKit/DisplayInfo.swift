import Foundation

/// Android logical display information used to pick the active panel.
public struct DisplayInfo: Sendable, Equatable {
  public enum State: String, Sendable {
    case on = "ON"
    case doze = "DOZE"
    case dozeSuspend = "DOZE_SUSPEND"
    case onSuspend = "ON_SUSPEND"
    case off = "OFF"
    case unknown = "UNKNOWN"

    public var isActive: Bool { self != .off && self != .unknown }

    /// Higher = more "user is here right now". Used by pickActiveDisplay to break ties
    /// on foldable devices when both panels are momentarily live during a transition.
    public var rank: Int {
      switch self {
      case .on:           return 100
      case .onSuspend:    return 80
      case .doze:         return 50
      case .dozeSuspend:  return 30
      case .off, .unknown: return 0
      }
    }
  }

  public let id: Int           // logical display id (what scrcpy --display-id expects)
  public let width: Int        // physical pixels
  public let height: Int       // physical pixels
  public let state: State
  public let isInternal: Bool
  /// Current device rotation, in 90° steps (0=natural, 1=90 CW, 2=180, 3=270).
  public let rotation: Int

  public var area: Int {
    let (area, overflow) = width.multipliedReportingOverflow(by: height)
    return overflow ? 0 : area
  }

  public init(id: Int, width: Int, height: Int, state: State, isInternal: Bool, rotation: Int = 0) {
    self.id = id
    self.width = width
    self.height = height
    self.state = state
    self.isInternal = isInternal
    self.rotation = rotation
  }
}

public extension ADBClient {
  /// The periodic panel check only needs a few fields from DisplayManager.
  /// Avoid asking WindowManager to dump every window during a gesture.
  func physicalDisplays(serial: String) async throws -> [DisplayInfo] {
    let summary = try await shell(
      "cmd display get-displays 2>/dev/null | grep -oE "
        + "'Display id [0-9]+:|real [0-9]+ x [0-9]+|rotation [0-9]+|state [A-Z_]+|type [A-Z_]+'",
      serial: serial)
    if let panels = DisplayInfoParser.parseDisplaySummary(summary) { return panels }

    // Older or vendor-specific builds may omit rotation, size or type.
    let raw = try await shell("dumpsys window | grep -E 'Display\\{#'", serial: serial)
    let types = DisplayInfoParser.parseDisplayTypes(summary)
    let displays = DisplayInfoParser.parseWindowDump(raw, types: types)
    if !displays.isEmpty { return displays }

    // Some vendors omit the compact WindowManager records. Only ask for
    // the three relevant fields of the much larger DisplayManager dump.
    let legacy = try await shell(
      "dumpsys display | grep -E 'DisplayDeviceInfo\\{|mDisplayId=[0-9]|mPrimaryDisplayDevice='",
      serial: serial)
    return DisplayInfoParser.parse(legacy).filter(\.isInternal)
  }

  func pickActiveDisplay(serial: String) async throws -> DisplayInfo? {
    try await DisplayInfo.preferred(in: physicalDisplays(serial: serial))
  }
}

public extension DisplayInfo {
  /// Pick the best display to mirror.
  ///
  /// Foldables briefly have BOTH panels active during the unfold animation, so a naive
  /// "largest active" picker bounces. Use a strict state ranking instead:
  ///   ON  >  ON_SUSPEND  >  DOZE  >  DOZE_SUSPEND  >  OFF/UNKNOWN
  /// Ties within the same state break by area (largest first) — that gives us the
  /// inner panel on unfold and the cover on fold.
  static func preferred(in displays: [DisplayInfo]) -> DisplayInfo? {
    displays.max { a, b in
      if a.state.rank != b.state.rank { return a.state.rank < b.state.rank }
      if a.area != b.area { return a.area < b.area }
      return a.id > b.id
    }
  }
}

/// Parser kept separate for testability. `dumpsys display` has shifted shape
/// across Android versions; this version targets Android 14-16 specifically.
///
/// Android 16 layout (the one that broke our previous parser):
///
///   Display Devices: size=N
///     DisplayDeviceInfo{"...": uniqueId="local:1234", W x H, ..., state ON, ..., type INTERNAL, ...}
///     DisplayDeviceInfo{"...": uniqueId="local:5678", W x H, ..., state OFF, ..., type INTERNAL, ...}
///     DisplayDeviceInfo{"scrcpy": uniqueId="virtual:...", ..., type VIRTUAL, ...}
///
///   Logical Displays: size=N
///     Display 0:
///       mDisplayId=0
///       mPrimaryDisplayDevice=Built-in Screen(local:5678)
///       mBaseDisplayInfo=DisplayInfo{..., real 1080 x 2520, ...}
///
/// State lives on `DisplayDeviceInfo`, dims+logical-id on `LogicalDisplay`. We
/// bridge them via the device's `uniqueId`.
enum DisplayInfoParser {
  private struct DeviceState {
    let width: Int
    let height: Int
    let state: DisplayInfo.State
    let isInternal: Bool
    let isVirtual: Bool
    let rotation: Int
  }

  static func parse(_ dump: String) -> [DisplayInfo] {
    let lines = dump.split(whereSeparator: \.isNewline).map(String.init)
    let states = scanDeviceStates(lines)
    return scanLogicalDisplays(lines, states: states)
  }

  /// Each id starts a new record. Require complete panel data so a partial
  /// response cannot masquerade as a rotation or a fold.
  static func parseDisplaySummary(_ text: String) -> [DisplayInfo]? {
    var panels: [DisplayInfo] = []
    for record in text.components(separatedBy: "Display id ").dropFirst() {
      let lines = record.split(whereSeparator: \.isNewline)
      guard let header = lines.first, header.last == ":", let id = Int(header.dropLast()), (0...Int(Int32.max)).contains(id) else { return nil }
      func field(_ prefix: String) -> Substring? {
        lines.first { $0.hasPrefix(prefix) }?.dropFirst(prefix.count)
      }
      guard let type = field("type ") else { return nil }
      guard type == "INTERNAL" else { continue }
      guard let dimensions = field("real ")?.split(separator: " "), dimensions.count == 3,
            dimensions[1] == "x", let width = Int(dimensions[0]), let height = Int(dimensions[2]),
            (1...65535).contains(width), (1...65535).contains(height),
            let value = field("state "), let state = DisplayInfo.State(rawValue: String(value)),
            let rotation = field("rotation ").flatMap({ Int($0) }), (0...3).contains(rotation),
            !panels.contains(where: { $0.id == id }) else { return nil }
      panels.append(DisplayInfo(id: id, width: width, height: height, state: state,
                                isInternal: true, rotation: rotation))
    }
    return panels.isEmpty ? nil : panels.sorted { $0.id < $1.id }
  }

  /// `Display id 0:` … `type INTERNAL` pairs (from `grep -oE`) → [id: type].
  static func parseDisplayTypes(_ text: String) -> [Int: String] {
    var types: [Int: String] = [:]
    var current: Int?
    for token in text.components(separatedBy: .newlines).map({ $0.trimmingCharacters(in: .whitespaces) }) {
      if token.hasPrefix("Display id ") {
        current = token.hasSuffix(":") ? Int(token.dropFirst("Display id ".count).dropLast()) : nil
      } else if token.hasPrefix("type "), let id = current {
        types[id] = String(token.dropFirst("type ".count))
        current = nil
      }
    }
    return types
  }

  /// With explicit display types, an internal panel may have any logical
  /// ID. Use the older high-ID heuristic only on phones that omit types.
  static func parseWindowDump(_ dump: String, types: [Int: String] = [:]) -> [DisplayInfo] {
    var results: [DisplayInfo] = []
    var seenIDs = Set<Int>()
    let record = #/Display\{#([0-9]+)\s+state=([A-Z_]+)\s+size=([0-9]+)x([0-9]+)\s+ROTATION_([0-9]+)\}/#
    for line in dump.split(whereSeparator: \.isNewline) {
      guard let match = line.firstMatch(of: record),
            let id = Int(match.1), id <= Int(Int32.max),
            types.isEmpty ? id < 50 : types[id] == "INTERNAL",
            let width = Int(match.3), let height = Int(match.4),
            (1...65535).contains(width), (1...65535).contains(height),
            let degrees = Int(match.5), [0, 90, 180, 270].contains(degrees),
            seenIDs.insert(id).inserted else { continue }
      let state = DisplayInfo.State(rawValue: String(match.2)) ?? .unknown
      results.append(DisplayInfo(id: id, width: width, height: height, state: state,
                                 isInternal: true, rotation: degrees / 90))
    }
    return results.sorted { $0.id < $1.id }
  }

  /// Pass 1: collect (uniqueId → state) from every `DisplayDeviceInfo{...}` line.
  /// These appear up top in the "Display Devices" section, before any logical
  /// display block.
  private static func scanDeviceStates(_ lines: [String]) -> [String: DeviceState] {
    var map: [String: DeviceState] = [:]
    for line in lines {
      guard line.contains("DisplayDeviceInfo{"),
            let uid = extractUniqueId(line),
            let (w, h) = extractSize(line),
            let state = extractState(line)
      else { continue }
      let isVirtual = line.contains("type VIRTUAL")
      let isInternal = line.contains("type INTERNAL")
      let rotation = extractRotation(line)
      map[uid] = DeviceState(width: w, height: h, state: state, isInternal: isInternal, isVirtual: isVirtual, rotation: rotation)
    }
    return map
  }

  /// `rotation N` token within a DisplayDeviceInfo line. Defaults to 0 if not
  /// found. Bounded to [0, 3].
  private static func extractRotation(_ line: String) -> Int {
    guard let range = line.range(of: "rotation ") else { return 0 }
    let tail = line[range.upperBound...]
    let digits = tail.prefix(while: { $0.isNumber })
    guard let n = Int(digits) else { return 0 }
    return max(0, min(3, n))
  }

  /// Pass 2: walk LogicalDisplay blocks. For each `mDisplayId=N` followed by
  /// `mPrimaryDisplayDevice=...(uid)`, attach the device state we captured.
  private static func scanLogicalDisplays(_ lines: [String], states: [String: DeviceState]) -> [DisplayInfo] {
    var results: [DisplayInfo] = []
    var seenIds = Set<Int>()
    var pendingId: Int?

    for line in lines {
      if let id = extractStrictDisplayId(line) {
        pendingId = id
        continue
      }
      guard line.contains("mPrimaryDisplayDevice=") else { continue }
      defer { pendingId = nil }
      guard let logicalId = pendingId, logicalId <= Int(Int32.max),
            !seenIds.contains(logicalId),
            let uid = extractParenthesizedId(line),
            let device = states[uid]
      else { continue }
      if device.isVirtual { continue }
      results.append(DisplayInfo(
        id: logicalId,
        width: device.width,
        height: device.height,
        state: device.state,
        isInternal: device.isInternal,
        rotation: device.rotation
      ))
      seenIds.insert(logicalId)
    }
    return results
  }

  /// Match `mDisplayId=N` only when the character right after `=` is a digit.
  /// dumpsys prints variants like `mDisplayId=: 0` and `mDisplayId= 0` deeper
  /// in its output that we want to ignore.
  private static func extractStrictDisplayId(_ line: String) -> Int? {
    guard let range = line.range(of: "mDisplayId=") else { return nil }
    let tail = line[range.upperBound...]
    guard let first = tail.first, first.isNumber else { return nil }
    let digits = tail.prefix(while: { $0.isNumber })
    return Int(digits)
  }

  private static func extractUniqueId(_ line: String) -> String? {
    guard let range = line.range(of: "uniqueId=\"") else { return nil }
    let tail = line[range.upperBound...]
    guard let end = tail.firstIndex(of: "\"") else { return nil }
    return String(tail[..<end])
  }

  /// The display name before the parenthesized ID varies by device.
  private static func extractParenthesizedId(_ line: String) -> String? {
    guard let open = line.lastIndex(of: "(") else { return nil }
    let after = line.index(after: open)
    guard let close = line[after...].firstIndex(of: ")") else { return nil }
    return String(line[after..<close])
  }

  private static func extractSize(_ line: String) -> (Int, Int)? {
    guard let match = line.firstMatch(of: #/,\s*([0-9]+)\s*x\s*([0-9]+),/#),
          let width = Int(match.1), let height = Int(match.2),
          (1...65535).contains(width), (1...65535).contains(height) else { return nil }
    return (width, height)
  }

  private static func extractState(_ line: String) -> DisplayInfo.State? {
    // ' state ON,' or ' state DOZE,' etc. Capture the token after ' state '.
    guard let range = line.range(of: " state ") else { return nil }
    let tail = line[range.upperBound...]
    let token = tail.prefix(while: { $0.isLetter || $0 == "_" })
    return DisplayInfo.State(rawValue: String(token))
  }
}
