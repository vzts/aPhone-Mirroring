import Foundation
import Network
import SharedModels

/// Pair / connect / disconnect operations for Android 11+ Wireless ADB.
///
/// Implemented by shelling out to the bundled `adb` binary — these flows
/// use TLS + SPAKE2 cryptography that's impractical to re-implement.
public actor ADBWirelessClient {
  public enum WirelessError: Error, Sendable, Equatable {
    case missingMDNS              // no _adb-tls-* services on this network
    case pairingTimeout           // device didn't respond to the code
    case pairingInvalidCode       // wrong 6-digit code
    case pairingSwitchFailed      // device rejected the pairing
    case connectUnverified        // device known but key not trusted
    case unreachable              // nothing answered at that ip:port
    case notListening             // the phone answers, but no port takes adb connections
    case addressInvalid(String)   // malformed ip:port
    case adbMissing               // bundled adb not found
    case adb(stderr: String)      // anything else from adb
  }

  private let adbBinary: URL

  public init(adbBinary: URL) {
    self.adbBinary = adbBinary
  }

  public func startServer() async throws {
    let result = try await runAdb(["start-server"], timeout: 10)
    guard result.status == 0 else { throw WirelessError.adb(stderr: result.stdout) }
  }

  /// 자동으로 붙은 기기도 다음 연결에서 쓸 주소를 기억합니다.
  public func announcedAddress(for serial: String) async throws -> (host: String, port: Int)? {
    let result = try await runAdb(["mdns", "services"], timeout: 3)
    guard result.status == 0 else { return nil }
    return Self.address(for: serial, in: result.stdout)
  }

  static func address(for serial: String, in services: String) -> (host: String, port: Int)? {
    for row in services.split(separator: "\n") {
      let fields = row.split(whereSeparator: \.isWhitespace)
      guard fields.count == 3, fields[1] == "_adb-tls-connect._tcp",
            "\(fields[0]).\(fields[1])" == serial else { continue }
      let parts = fields[2].split(separator: ":")
      guard parts.count == 2, let port = Int(parts[1]), (1...65535).contains(port),
            let address = IPv4Address(String(parts[0])) else { continue }
      return (address.debugDescription, port)
    }
    return nil
  }

  /// `adb pair <host>:<port> <6-digit-code>`.
  /// Returns when adb reports success; throws WirelessError otherwise.
  public func pair(host: String, port: Int, code: String) async throws {
    try validate(host: host, port: port)
    guard code.count == 6, code.allSatisfy(\.isNumber) else {
      throw WirelessError.pairingInvalidCode
    }
    print("[wireless] adb pair \(host):\(port) <code>")
    let result = try await runAdb(["pair", "\(host):\(port)", code], timeout: 20)
    print("[wireless] pair exit=\(result.status) stdout=\(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines))")
    if result.status != 0 || result.stdout.lowercased().contains("failed") {
      throw classifyPairing(output: result.stdout)
    }
  }

  /// `adb connect <host>:<port>`.
  public func connect(host: String, port: Int) async throws {
    try validate(host: host, port: port)
    print("[wireless] adb connect \(host):\(port)")
    let result = try await runAdb(["connect", "\(host):\(port)"], timeout: 10)
    print("[wireless] connect exit=\(result.status) stdout=\(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines))")
    let combined = result.stdout.lowercased()
    if result.status != 0 || combined.contains("failed") || combined.contains("cannot")
      || combined.contains("unable") || combined.contains("refused") {
      throw classifyConnect(text: combined)
    }
  }

  /// `adb disconnect <host>:<port>`. Best-effort.
  public func disconnect(host: String, port: Int) async throws {
    try validate(host: host, port: port)
    _ = try await runAdb(["disconnect", "\(host):\(port)"], timeout: 5)
  }

  // MARK: helpers

  private func validate(host: String, port: Int) throws {
    guard !host.isEmpty else { throw WirelessError.addressInvalid("host empty") }
    guard (1...65_535).contains(port) else { throw WirelessError.addressInvalid("port \(port) out of range") }
  }

  private struct AdbResult {
    let status: Int32
    let stdout: String
  }

  private func runAdb(_ args: [String], timeout: TimeInterval) async throws -> AdbResult {
    guard FileManager.default.fileExists(atPath: adbBinary.path) else {
      throw WirelessError.adbMissing
    }
    let process = Process()
    process.executableURL = adbBinary
    process.arguments = args
    let outPipe = Pipe()

    process.standardOutput = outPipe
    process.standardError = outPipe

    try Task.checkCancellation()
    try process.run()

    // Kill the process if it overruns; pairing in particular can hang waiting on user input.
    let killer = Task { @Sendable in
      try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
      if process.isRunning { process.terminate() }
    }

    let result: AdbResult = await withTaskCancellationHandler {
      await withCheckedContinuation { cont in
        DispatchQueue.global(qos: .userInitiated).async {
          let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
          process.waitUntilExit()
          killer.cancel()
          cont.resume(returning: AdbResult(
            status: process.terminationStatus,
            stdout: String(decoding: outData, as: UTF8.self)
          ))
        }
      }
    } onCancel: {
      if process.isRunning { process.terminate() }
    }
    try Task.checkCancellation()
    return result
  }

  private func classifyPairing(output: String) -> WirelessError {
    let text = output.lowercased()
    if text.contains("connection refused") || text.contains("timeout") || text.contains("timed out") {
      return .pairingTimeout
    }
    if text.contains("wrong password") || text.contains("invalid") {
      return .pairingInvalidCode
    }
    if text.contains("not found") || text.contains("cannot resolve") {
      return .missingMDNS
    }
    return .pairingSwitchFailed
  }

  private func classifyConnect(text: String) -> WirelessError {
    if text.contains("missing port") || text.contains("malformed") {
      return .addressInvalid(text)
    }
    if text.contains("authenticate") || text.contains("not authorized") || text.contains("unverified") || text.contains("not trusted") {
      return .connectUnverified
    }
    // No pairing happens on this path, so a pairing timeout would send people
    // to the wrong screen. The usual cause is a stale port: it changes every
    // time wireless debugging restarts.
    if text.contains("connection refused") || text.contains("no route") || text.contains("timeout") {
      return .unreachable
    }
    return .adb(stderr: text)
  }
}
