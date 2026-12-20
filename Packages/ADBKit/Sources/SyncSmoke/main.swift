import Foundation
import ADBKit
import SharedModels

@main
struct SyncSmoke {
  static func main() async {
    setvbuf(stdout, nil, _IONBF, 0)
    do {
      try await run()
      print("\nSYNC SMOKE PASSED")
    } catch {
      print("\nSYNC SMOKE FAILED: \(error)")
      exit(1)
    }
  }

  static func run() async throws {
    guard CommandLine.arguments.count <= 2 else {
      print("usage: sync-smoke [serial]")
      exit(2)
    }
    let adb = ADBClient()
    let devices = try await adb.listDevices()
    let device = try ADBClient.selectDevice(devices, serial: CommandLine.arguments.dropFirst().first)
    print("==> Device: \(device.id) (\(device.model))")
    try await adb.withSyncSession(serial: device.id) { try await inspect($0) }
    print("==> QUIT")
  }

  static func inspect(_ session: SyncSession) async throws {
    print("==> LIST /sdcard …")
    let entries = try await session.list("/sdcard")
    print("    \(entries.count) entries")
    for e in entries.prefix(8) {
      let kind = e.isDirectory ? "DIR " : (e.isSymlink ? "LINK" : "FILE")
      print("    \(kind)  \(String(format: "%9u", e.size))  \(e.name)")
    }
    if entries.count > 8 { print("    … (+\(entries.count - 8) more)") }

    let maxRecvBytes: UInt32 = 5 * 1024 * 1024
    guard let firstFile = entries.first(where: { $0.isFile && $0.size <= maxRecvBytes }) else {
      print("==> no small plain file in /sdcard to pull — skipping STAT/RECV")
      return
    }
    let path = "/sdcard/\(firstFile.name)"
    print("==> STAT \(path) …")
    let st = try await session.stat(path)
    print("    mode=\(String(format: "%o", st.mode)) size=\(st.size) mtime=\(st.mtime)")
    guard st.isFile, st.size <= maxRecvBytes else {
      print("==> File changed or no longer accessible. Skipping RECV.")
      return
    }
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("sync-smoke-\(UUID())")
    defer { try? FileManager.default.removeItem(at: tmp) }
    print("==> RECV \(path) (\(st.size) bytes) …")
    try await session.recv(path, into: tmp, total: UInt64(st.size), maximumBytes: UInt64(maxRecvBytes))
  }
}
