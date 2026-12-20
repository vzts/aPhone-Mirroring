import Foundation
import XCTest
@testable import ADBKit

final class ADBServerTests: XCTestCase {
  private let binary = URL(fileURLWithPath: "/Applications/aPhone Mirroring.app/Contents/Resources/adb")

  private func commands(
    executableURL: URL? = nil, image: String = "", changedPID: Bool = false,
    path: String? = nil, release: String = "35.0.2", build: String = "12147458",
    devices: String = "", sockets: String? = "p123\ncadb\nf8\nn127.0.0.1:5037\nTST=LISTEN\n",
    replacementPath: String? = nil, environment: [String: String] = [:]
  ) async throws -> [String] {
    let binary = executableURL ?? self.binary
    var calls: [String] = []
    try await ADBServer(binary: binary).start(environment: environment) { executable, args in
      let command = executable == binary ? args.last! : executable.path
      calls.append(command)
      switch command {
      case "start-server", "kill-server": return ""
      case "server-status":
        let currentPath = calls.contains("/usr/sbin/lsof") ? replacementPath ?? path : path
        return """
          usb_backend: LIBUSB
          version: "\(release)"
          build: "\(build)"
          executable_absolute_path: "\(currentPath ?? binary.path)"
          """
      case "version":
        return "Android Debug Bridge version 1.0.41\nVersion 37.0.4-17106620\nInstalled as \(binary.path)\n"
      case "devices": return "List of devices attached\n\(devices)\n"
      case "/usr/sbin/lsof":
        if args.contains("txt") { return image }
        guard let sockets else { throw CocoaError(.fileReadNoPermission) }
        if changedPID, calls.filter({ $0 == command }).count > 1 {
          return sockets.replacingOccurrences(of: "p123", with: "p456")
        }
        return sockets
      default: XCTFail("Unexpected command \(command)"); return ""
      }
    }
    return calls
  }

  func testReplacesOnlyIdleOlderBundledServer() async throws {
    let calls = try await commands()
    XCTAssertEqual(calls, ["start-server", "server-status", "version", "/usr/sbin/lsof",
                           "server-status", "devices", "/usr/sbin/lsof", "kill-server", "start-server"])
    let olderBuild = try await commands(release: "37.0.4", build: "9999999")
    XCTAssertEqual(olderBuild.suffix(2), ["kill-server", "start-server"])
  }

  func testPreservesExternalCurrentNewerAndUnknownServers() async throws {
    for calls in try await [
      commands(changedPID: true),
      commands(path: "/opt/homebrew/bin/adb"),
      commands(replacementPath: "/opt/homebrew/bin/adb"),
      commands(release: "37.0.4", build: "17106620"),
      commands(release: "37.0.10"),
      commands(release: "unknown"),
      commands(build: "")
    ] {
      XCTAssertFalse(calls.contains("kill-server"))
    }
    let custom = try await commands(environment: ["ADB_SERVER_SOCKET": "tcp:remote:5037"])
    XCTAssertEqual(custom, ["start-server"])
  }

  func testPreservesDevicesOtherClientsAndUnverifiedServers() async throws {
    for calls in try await [
      commands(devices: "phone\tdevice"),
      commands(devices: "phone\toffline"),
      commands(sockets: "p123\ncadb\nf8\nn127.0.0.1:5037\nTST=LISTEN\nf9\nn127.0.0.1:5037->127.0.0.1:51225\nTST=ESTABLISHED"),
      commands(sockets: ""),
      commands(sockets: nil)
    ] {
      XCTAssertFalse(calls.contains("kill-server"))
    }
  }

  func testSameBuildAfterAtomicAppReplacement() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("adb")
    try Data("same bytes".utf8).write(to: file)
    let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
    let device = try XCTUnwrap(attrs[.systemNumber] as? NSNumber).uint64Value
    let inode = try XCTUnwrap(attrs[.systemFileNumber] as? NSNumber).uint64Value
    let image = "p123\ncadb\nftxt\nD0x\(String(device, radix: 16))\ni\(inode)\nn/Applications/.update/aPhone Mirroring.app/Contents/Resources/adb\n"
    let same = try await commands(executableURL: file, image: image, release: "37.0.4", build: "17106620")
    XCTAssertFalse(same.contains("kill-server"))
    try Data("same bytes".utf8).write(to: file, options: .atomic)
    let stale = try await commands(executableURL: file, image: image, release: "37.0.4", build: "17106620")
    XCTAssertEqual(stale.suffix(2), ["kill-server", "start-server"])
    for calls in try await [
      commands(executableURL: file, image: image, changedPID: true, release: "37.0.4", build: "17106620"),
      commands(executableURL: file, image: image, release: "37.0.4", build: "17106620", devices: "phone\tdevice"),
      commands(executableURL: file, image: image.replacingOccurrences(of: "/adb", with: "/libfoo"), release: "37.0.4", build: "17106620")
    ] {
      XCTAssertFalse(calls.contains("kill-server"))
    }
  }

  func testPairingFailures() {
    for message in [
      "failed to connect to '192.0.2.4:41791': No route to host",
      "Failed: Unable to start pairing client.",
      "error: protocol fault (couldn't read status message): Undefined error: 0",
      "Connection refused"
    ] {
      XCTAssertEqual(ADBWirelessClient.classifyPairing(output: message), .pairingConnectionFailed)
    }
    XCTAssertEqual(ADBWirelessClient.classifyPairing(output: "Wrong password"), .pairingInvalidCode)
    XCTAssertEqual(ADBWirelessClient.classifyPairing(output: "Timed out"), .pairingTimeout)
    XCTAssertEqual(ADBWirelessClient.classifyPairing(output: "Failed"), .pairingFailed)
    XCTAssertEqual(ADBWirelessClient.classifyPairing(output: "Wrong password or connection was dropped."), .pairingFailed)
  }
}

extension ADBServerTests {
  func testWirelessCommandsUseFinalStatusLine() async throws {
    let executable = try mockADB(script: #"""
      echo '* daemon started successfully'
      case "$1" in
        pair) printf 'Successfully paired to %s [guid=test]\r\n' "$2" ;;
        connect) printf 'already connected to %s\r\n' "$2" ;;
        disconnect) printf 'disconnected %s\r\n' "$2" ;;
      esac
      """#)
    let client = ADBWirelessClient(adbBinary: executable)
    try await client.pair(host: "test.invalid", port: 1234, code: "000123")
    try await client.connect(host: "test.invalid", port: 1234)
    try await client.disconnect(serial: "test._adb-tls-connect._tcp")
  }

  func testWirelessCommandsRejectMisleadingSuccessText() async throws {
    let executable = try mockADB(script: #"""
      case "$1" in
        pair) echo 'Failed: Successfully paired but server returned unknown response' ;;
        connect) echo "connected to $2"; echo 'failed to authenticate' ;;
        disconnect) echo "not disconnected $2" ;;
      esac
      """#)
    let client = ADBWirelessClient(adbBinary: executable)
    do {
      try await client.pair(host: "test.invalid", port: 1234, code: "000123")
      XCTFail("Accepted a failed pairing")
    } catch ADBWirelessClient.WirelessError.pairingFailed {}
    do {
      try await client.connect(host: "test.invalid", port: 1234)
      XCTFail("Accepted a failed connection")
    } catch ADBWirelessClient.WirelessError.connectUnverified {}
    do {
      try await client.disconnect(serial: "test._adb-tls-connect._tcp")
      XCTFail("Accepted a failed disconnect")
    } catch ADBWirelessClient.WirelessError.adb {}
  }
}
