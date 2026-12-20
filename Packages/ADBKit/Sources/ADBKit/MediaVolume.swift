import Foundation

/// The phone's media (music) volume, read and set over the shell.
///
/// The `media volume` command this used to call is gone on recent Android
/// (the Android 16 emulator and a Galaxy S23 have no `media`). The shell
/// answers "inaccessible or not found" as text, so muting for the "Mac" and
/// "None" sound modes failed silently and the phone kept playing. Its
/// successor, `cmd media_session volume`, runs but leaves the volume as it
/// is on Android 16. `cmd audio set-volume` does change it. Each tool is
/// tried in turn, and a change only counts once the phone reports it.
public enum MediaVolume {
  public typealias Shell = @Sendable (String) async throws -> String

  static let stream = 3  // STREAM_MUSIC

  struct Tool: Sendable {
    let get: String
    let set: @Sendable (Int) -> String
    let reading: String  // regex; the volume is its only number
  }

  static let tools = [
    Tool(get: "cmd audio get-stream-volume \(stream)",
         set: { "cmd audio set-volume \(stream) \($0)" },
         reading: #"getStreamVolume\(\#(stream)\) -> \d+"#),
    Tool(get: "cmd media_session volume --stream \(stream) --get",
         set: { "cmd media_session volume --stream \(stream) --set \($0)" },
         reading: #"volume is \d+"#),
    Tool(get: "media volume --stream \(stream) --get",
         set: { "media volume --stream \(stream) --set \($0)" },
         reading: #"volume is \d+"#),
  ]

  public static func get(_ shell: Shell) async -> Int? {
    for tool in tools {
      if let level = parse((try? await shell(tool.get)) ?? "", tool) { return level }
    }
    return nil
  }

  /// True once the phone reports `level`.
  @discardableResult
  public static func set(_ level: Int, _ shell: Shell) async -> Bool {
    guard level >= 0 else { return false }
    for tool in tools {
      let out = (try? await shell("\(tool.set(level)) >/dev/null 2>&1; \(tool.get)")) ?? ""
      if parse(out, tool) == level { return true }
    }
    return false
  }

  /// How a mute was done, so it can be undone the same way.
  public enum Mute: Sendable, Equatable {
    /// The user had already silenced the phone.
    case unchanged
    /// A stream mute; the level is untouched.
    case stream
    /// The level was set to 0 from this one (phones without stream mute).
    case level(Int)
  }

  /// Silences media without changing its level where the phone can (a stream
  /// mute); otherwise sets the level to 0 and remembers it. Nil if neither
  /// took.
  public static func mute(_ shell: Shell) async -> Mute? {
    let check = "cmd audio is-stream-mute \(stream)"
    switch lastWord((try? await shell(check)) ?? "") {
    case "true": return .unchanged
    case "false":
      let result = try? await shell("cmd audio adj-mute \(stream) >/dev/null 2>&1; \(check)")
      if lastWord(result ?? "") == "true" { return .stream }
    default: break
    }
    guard let level = await get(shell) else { return nil }
    if level == 0 { return .unchanged }
    return await set(0, shell) ? .level(level) : nil
  }

  @discardableResult
  public static func unmute(_ mute: Mute, _ shell: Shell) async -> Bool {
    switch mute {
    case .unchanged: return true
    case .stream:
      let out = (try? await shell("cmd audio adj-unmute \(stream) >/dev/null 2>&1; cmd audio is-stream-mute \(stream)")) ?? ""
      return lastWord(out) == "false"
    case .level(let level):
      // A volume key pressed during mirroring supersedes our old value.
      guard let current = await get(shell) else { return false }
      return current == 0 ? await set(level, shell) : true
    }
  }

  private static func lastWord(_ output: String) -> String? {
    output.split(whereSeparator: \.isWhitespace).last.map(String.init)
  }

  static func parse(_ output: String, _ tool: Tool) -> Int? {
    guard let range = output.range(of: tool.reading, options: [.regularExpression, .caseInsensitive]) else { return nil }
    let match = output[range]
    guard let number = match.range(of: #"\d+$"#, options: .regularExpression) else { return nil }
    return Int(match[number])
  }
}
