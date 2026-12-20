import Foundation

/// An app update can replace adb on disk while the previous server keeps
/// listening. Even the same adb build can still be mapped from the old app.
struct ADBServer {
  let binary: URL
  var port = 5037

  func start(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    run: (URL, [String]) async throws -> String
  ) async throws {
    // Respect an explicit server selection, including remote sockets.
    if ["ADB_SERVER_SOCKET", "ANDROID_ADB_SERVER_ADDRESS", "ANDROID_ADB_SERVER_PORT"]
      .contains(where: { environment[$0] != nil }) {
      _ = try await run(binary, ["start-server"])
      return
    }

    let target = ["-P", String(port)]
    let lsof = URL(fileURLWithPath: "/usr/sbin/lsof")
    _ = try await run(binary, target + ["start-server"])

    // Probe before DeviceMonitor opens its long-lived track-devices socket.
    func idlePID() async throws -> Int? {
      let sockets = try await run(lsof, ["-nP", "-iTCP:\(port)", "-FpcnT"])
      let fields = sockets.split(separator: "\n")
      let pids = fields.filter { $0.hasPrefix("p") }
      guard pids.count == 1, let pid = Int(pids[0].dropFirst()), pid > 0,
            fields.filter({ $0.hasPrefix("c") }) == ["cadb"],
            fields.filter({ $0.hasPrefix("n") }) == ["n127.0.0.1:\(port)"],
            fields.filter({ $0.hasPrefix("TST=") }) == ["TST=LISTEN"]
      else { return nil }
      return pid
    }

    guard let status = try? await run(binary, target + ["server-status"]),
          let version = try? await run(binary, ["version"]),
          let order = bundledVersionOrder(status: status, version: version),
          order != .orderedDescending,
          let pid = try? await idlePID()
    else { try Task.checkCancellation(); return }

    if order == .orderedSame {
      // server-status remembers the original launch path even after an
      // atomic bundle replacement. Compare the actual mapped file instead.
      guard let image = try? await run(lsof, ["-a", "-p", String(pid), "-d", "txt", "-FpcfDin"]),
            hasReplacedImage(image, pid: pid)
      else { try Task.checkCancellation(); return }
    }

    // A device, another client or a new server can appear during the probes.
    guard let current = try? await run(binary, target + ["server-status"]),
          current == status,
          let devices = try? await run(binary, target + ["devices"]),
          devices.trimmingCharacters(in: .whitespacesAndNewlines) == "List of devices attached",
          (try? await idlePID()) == pid
    else { try Task.checkCancellation(); return }

    try Task.checkCancellation()
    print("[wireless] restarting replaced bundled adb server")
    _ = try await run(binary, target + ["kill-server"])
    _ = try await run(binary, target + ["start-server"])
  }

  private func bundledVersionOrder(status: String, version: String) -> ComparisonResult? {
    guard status.split(separator: "\n").contains("executable_absolute_path: \"\(binary.path)\""),
          let release = status.firstMatch(of: #/(?m)^version: "([0-9]+\.[0-9]+\.[0-9]+)"$/#),
          let build = status.firstMatch(of: #/(?m)^build: "([0-9]+)"$/#),
          let bundled = version.firstMatch(of: #/(?m)^Version ([0-9]+\.[0-9]+\.[0-9]+-[0-9]+)$/#)
    else { return nil }
    let running = "\(release.1)-\(build.1)"
    return running.compare(String(bundled.1), options: .numeric)
  }

  private func hasReplacedImage(_ output: String, pid: Int) -> Bool {
    let fields = output.split(separator: "\n")
    guard fields.first == "p\(pid)", fields.contains("cadb"),
          let attributes = try? FileManager.default.attributesOfItem(atPath: binary.resolvingSymlinksInPath().path),
          let device = attributes[.systemNumber] as? NSNumber,
          let inode = attributes[.systemFileNumber] as? NSNumber else { return false }

    // lsof lists shared libraries as txt too. Only compare adb's own record.
    for file in fields.split(separator: "ftxt") {
      guard file.contains(where: { $0.hasPrefix("n/") && $0.hasSuffix("/adb") }),
            let hex = file.first(where: { $0.hasPrefix("D0x") }),
            let dev = UInt64(hex.dropFirst(3), radix: 16),
            let number = file.first(where: { $0.hasPrefix("i") }),
            let ino = UInt64(number.dropFirst()), ino > 0 else { continue }
      return dev != device.uint64Value || ino != inode.uint64Value
    }
    return false
  }
}
