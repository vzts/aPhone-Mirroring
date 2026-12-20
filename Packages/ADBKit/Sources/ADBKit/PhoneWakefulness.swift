import Foundation

/// Android can be interactive even when scrcpy has blanked the physical panel.
public enum PhoneWakefulness: Sendable {
  case interactive, sleeping

  init?(powerOutput: String) {
    for line in powerOutput.split(whereSeparator: \.isNewline) {
      switch line.trimmingCharacters(in: .whitespaces) {
      case "mWakefulness=Awake", "mWakefulness=Dreaming": self = .interactive
      case "mWakefulness=Asleep", "mWakefulness=Dozing", "mWakefulness=Doze",
           "mWakefulness=DozeSuspend": self = .sleeping
      default: continue
      }
      return
    }
    return nil
  }
}

public extension ADBClient {
  func wakefulness(serial: String) async throws -> PhoneWakefulness? {
    // Filter on the phone. A full Galaxy power dump can exceed 300 KB.
    let output = try await shell("dumpsys power | grep -oE 'mWakefulness=[A-Za-z]+'", serial: serial)
    return PhoneWakefulness(powerOutput: output)
  }

  /// Use events as a hint only. The last buffered event may predate the connection.
  func watchScreenChanges(serial: String, refresh: @Sendable () async -> Void) async {
    guard let stream = try? await openShell("logcat -b events -v raw -T 1 -s screen_toggled", serial: serial)
    else { return }
    defer { stream.close() }
    while !Task.isCancelled {
      guard let data = try? await stream.readAvailable(), !data.isEmpty, !Task.isCancelled else { break }
      await refresh()
    }
  }
}
