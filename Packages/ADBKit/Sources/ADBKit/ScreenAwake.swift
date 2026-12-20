import Foundation
import SharedModels

public extension ADBClient {
  /// The helper owns the Android wake lock. Closing its stdin releases it,
  /// including when the Mac app quits without running window cleanup.
  func keepScreenAwake(serial: String, helper: URL,
                       whileMirroring: @Sendable () async -> Bool) async throws {
    let path = "/data/local/tmp/aphone-awake-\(UUID().uuidString).dex"
    var loaded = false
    do {
      try await push(localPath: helper, remotePath: path, serial: serial, mode: 0o444)
      try Task.checkCancellation()
      // Disable PTY echo so only the helper can acknowledge each heartbeat.
      let stream = try await openShell(
        "stty raw -echo 2>/dev/null; CLASSPATH=\(path) exec app_process / io.github.vzts.aphone.KeepScreenOn",
        serial: serial)
      defer { stream.close() }
      while true {
        let reply = try await withTimeout(.seconds(5)) { try await stream.readExact(1) }
        guard reply == Data("1".utf8) else {
          throw DroidMirroringError.adbProtocol("Wake lock unavailable")
        }
        if !loaded {
          _ = try await shell("rm -f \(path)", serial: serial)
          loaded = true
        }
        try await Task.sleep(for: .seconds(10))
        guard await whileMirroring() else { break }
        try await stream.write(Data("\n".utf8))
      }
    } catch {
      // Cleanup must still run if the mirror was closed during startup.
      if !loaded { _ = await Task { try? await shell("rm -f \(path)", serial: serial) }.value }
      throw error
    }
  }
}
