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
    case pairingConnectionFailed  // adb could not establish or keep the connection
    case pairingFailed            // no specific reason from adb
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
    try await ADBServer(binary: adbBinary).start { executable, args in
      let result = try await CommandRunner.run(executable, args, timeout: args.last == "start-server" ? 10 : 3)
      guard result.status == 0 else { throw WirelessError.adb(stderr: result.output) }
      return result.output
    }
  }

  /// 자동으로 붙은 기기도 다음 연결에서 쓸 주소를 기억합니다.
  public func announcedAddress(for serial: String) async throws -> (host: String, port: Int)? {
    let result = try await runAdb(["mdns", "services"], timeout: 3)
    guard result.status == 0 else { return nil }
    return Self.address(for: serial, in: result.output)
  }

  static func address(for serial: String, in services: String) -> (host: String, port: Int)? {
    for row in services.split(whereSeparator: \.isNewline) {
      let fields = row.split(whereSeparator: \.isWhitespace)
      guard fields.count == 3, fields[1] == "_adb-tls-connect._tcp",
            "\(fields[0]).\(fields[1])" == serial else { continue }
      let parts = fields[2].split(separator: ":", omittingEmptySubsequences: false)
      guard parts.count == 2, parts[1].utf8.allSatisfy({ (48...57).contains($0) }),
            let port = Int(parts[1]), (1...65535).contains(port),
            let address = IPv4Address(String(parts[0])) else { continue }
      return (address.debugDescription, port)
    }
    return nil
  }

  /// `adb pair <host>:<port> <6-digit-code>`.
  /// Returns when adb reports success; throws WirelessError otherwise.
  public func pair(host: String, port: Int, code: String) async throws {
    try validate(host: host, port: port)
    guard code.count == 6, code.utf8.allSatisfy({ (48...57).contains($0) }) else {
      throw WirelessError.pairingInvalidCode
    }
    let result = try await runAdb(["pair", "\(host):\(port)", code], timeout: 20)
    guard result.reports("successfully paired to ") else {
      throw Self.classifyPairing(output: result.output)
    }
  }

  /// `adb connect <host>:<port>`.
  public func connect(host: String, port: Int) async throws {
    try validate(host: host, port: port)
    let result = try await runAdb(["connect", "\(host):\(port)"], timeout: 10)
    guard result.reports("connected to ", "already connected to ") else {
      throw classifyConnect(text: result.output.lowercased())
    }
  }

  /// `adb disconnect <host>:<port>`. Best-effort.
  public func disconnect(host: String, port: Int) async throws {
    try validate(host: host, port: port)
    try await disconnect(serial: "\(host):\(port)")
  }

  /// A serial may be a resolved endpoint or an mDNS service name.
  public func disconnect(serial: String) async throws {
    guard !serial.isEmpty, !serial.hasPrefix("-"), !serial.contains(where: \.isWhitespace),
          !serial.utf8.contains(0) else { throw WirelessError.addressInvalid(serial) }
    let result = try await runAdb(["disconnect", serial], timeout: 5)
    guard result.reports("disconnected ") else {
      throw WirelessError.adb(stderr: result.output)
    }
  }

  // MARK: helpers

  /// The UI has separate host and port fields. Reject a second port, flags
  /// or malformed numeric input before invoking the bundled command.
  public static func validHost(_ host: String) -> Bool {
    guard (1...253).contains(host.utf8.count) else { return false }
    if host.utf8.allSatisfy({ $0 == 46 || (48...57).contains($0) }) {
      return IPv4Address(host) != nil
    }
    let name = host.hasSuffix(".") ? host.dropLast() : host[...]
    return name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { part in
      (1...63).contains(part.utf8.count) && part.first != "-" && part.last != "-" &&
        part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }
  }

  private func validate(host: String, port: Int) throws {
    guard Self.validHost(host) else { throw WirelessError.addressInvalid(host) }
    guard (1...65_535).contains(port) else { throw WirelessError.addressInvalid("port \(port) out of range") }
  }

  private func runAdb(_ args: [String], timeout: TimeInterval) async throws -> CommandRunner.Result {
    guard FileManager.default.isExecutableFile(atPath: adbBinary.path) else { throw WirelessError.adbMissing }
    do {
      return try await CommandRunner.run(adbBinary, args, timeout: timeout)
    } catch POSIXError.ETIMEDOUT {
      throw args.first == "pair" ? WirelessError.pairingTimeout : WirelessError.unreachable
    }
  }

  static func classifyPairing(output: String) -> WirelessError {
    let text = output.lowercased()
    if text.contains("timeout") || text.contains("timed out") {
      return .pairingTimeout
    }
    if text.contains("wrong password or connection was dropped") { return .pairingFailed }
    if ["wrong password", "invalid pairing code", "invalid code", "incorrect pairing code"]
      .contains(where: text.contains) {
      return .pairingInvalidCode
    }
    // Some adb versions only report a protocol fault to the CLI when
    // PairingClient cannot reach the phone. The socket error stays in adb's log.
    if ["no route to host", "network is unreachable", "connection refused", "connection reset",
        "unable to start pairing client", "failed to connect", "protocol fault", "connection was dropped"]
      .contains(where: text.contains) {
      return .pairingConnectionFailed
    }
    if text.contains("not found") || text.contains("cannot resolve") {
      return .missingMDNS
    }
    return .pairingFailed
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
    if text.contains("connection refused") || text.contains("no route") || text.contains("timeout") || text.contains("timed out") {
      return .unreachable
    }
    return .adb(stderr: text)
  }
}

private extension CommandRunner.Result {
  /// adb can print startup notices before the result. A diagnostic such as
  /// "Failed: Successfully paired but server returned unknown response" is
  /// never a success, even if the command exits with status zero.
  func reports(_ prefixes: String...) -> Bool {
    guard status == 0 else { return false }
    for line in output.split(whereSeparator: \.isNewline).reversed() {
      let result = line.trimmingCharacters(in: .whitespaces).lowercased()
      if !result.isEmpty { return prefixes.contains(where: result.hasPrefix) }
    }
    return false
  }
}
