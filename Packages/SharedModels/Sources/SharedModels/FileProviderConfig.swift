import Foundation
import FileProvider

/// Stable identifiers shared between the main App and FileProviderExt.
public enum FileProviderConfig {
  /// One Finder sidebar entry per Android device.
  /// `domainIdentifier` == device serial, prefixed so we can tell ours apart in
  /// `NSFileProviderManager.getDomainsWithCompletionHandler`.
  public static let domainPrefix = "io.github.vzts.aphonemirroring.device."

  public static func domainIdentifier(forSerial serial: String) -> NSFileProviderDomainIdentifier {
    NSFileProviderDomainIdentifier(rawValue: "\(domainPrefix)\(serial)")
  }

  public static func serial(fromDomain id: NSFileProviderDomainIdentifier) -> String? {
    let raw = id.rawValue
    guard raw.hasPrefix(domainPrefix) else { return nil }
    let serial = String(raw.dropFirst(domainPrefix.count))
    guard !serial.isEmpty, !serial.utf8.contains(0), !serial.contains(where: \.isNewline) else { return nil }
    return serial
  }

  /// Filenames the macOS shell scatters everywhere — we filter them in createItem
  /// so they never reach the Android side.
  public static let filteredFilenames: Set<String> = [
    ".DS_Store",
    ".Spotlight-V100",
    ".Trashes",
    ".fseventsd",
    ".TemporaryItems",
    ".DocumentRevisions-V100",
    ".apdisk",
  ]

  public static func shouldFilter(filename: String) -> Bool {
    if filteredFilenames.contains(filename) { return true }
    if filename.hasPrefix("._") { return true }     // AppleDouble companion files
    return false
  }
}

/// The two virtual entries below Finder's root. The storage mounts themselves
/// may be enumerated but can never be replaced or removed.
public enum DeviceRoot: String, CaseIterable, Sendable {
  case storage = "/sdcard"
  case sdCard = "/storage"

  public var displayName: String { self == .storage ? "Internal Storage" : "SD Card" }

  public static func allows(_ path: String, mutation: Bool = false) -> Bool {
    let parts = path.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count >= 2, parts[0].isEmpty,
          parts.dropFirst().allSatisfy({
            !$0.isEmpty && $0 != "." && $0 != ".." && !$0.utf8.contains(0) &&
              !FileProviderConfig.shouldFilter(filename: String($0))
          }) else { return false }
    switch parts[1] {
    case "sdcard": return !mutation || parts.count > 2
    case "storage":
      // Do not expose /storage/self or /storage/emulated as removable media.
      if parts.count == 2 { return !mutation }
      guard parts[2].wholeMatch(of: #/[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}/#) != nil ||
            UUID(uuidString: String(parts[2])) != nil else { return false }
      return !mutation || parts.count > 3
    default: return false
    }
  }
}
