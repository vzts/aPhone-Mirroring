import Foundation
import SharedModels

/// High-level API on top of `ADBConnection`.
///
/// Every call opens a fresh connection: the adb server's protocol is single-shot,
/// so reusing connections across services would require state-tracking we don't need.
public actor ADBClient {
  public struct Config: Sendable {
    public var serverHost: String
    public var serverPort: Int
    public var serviceTimeout: Duration
    public init(serverHost: String = "127.0.0.1", serverPort: Int = 5037, serviceTimeout: Duration = .seconds(10)) {
      self.serverHost = serverHost
      self.serverPort = serverPort
      self.serviceTimeout = serviceTimeout
    }
  }

  public let config: Config

  public init(config: Config = .init()) {
    self.config = config
  }

  /// Bound the handshake, including any immediate reply. Long-lived services
  /// return their connection here and manage their own lifetime afterwards.
  private func request<T: Sendable>(
    _ service: String, serial: String? = nil,
    reply: @escaping @Sendable (ADBConnection) async throws -> T
  ) async throws -> T {
    let conn = ADBConnection(host: config.serverHost, port: config.serverPort)
    do {
      return try await withTimeout(config.serviceTimeout) {
        try await conn.open()
        if let serial { try await conn.sendCommand("host:transport:\(serial)") }
        try await conn.sendCommand(service)
        return try await reply(conn)
      }
    } catch {
      conn.close()
      throw error
    }
  }

  private func openService(_ service: String, serial: String? = nil) async throws -> ADBConnection {
    try await request(service, serial: serial) { $0 }
  }

  public func serverVersion() async throws -> Int {
    let hex = try await request("host:version") { try await $0.readLengthPrefixedString() }
    guard hex.utf8.count == 4, hex.allSatisfy(\.isHexDigit), let version = Int(hex, radix: 16) else {
      throw DroidMirroringError.adbProtocol("invalid server version")
    }
    return version
  }

  public func listDevices() async throws -> [Device] {
    let body = try await request("host:devices-l") { try await $0.readLengthPrefixedString() }
    return body.split(whereSeparator: \.isNewline).compactMap(Self.parseDeviceLine)
  }

  /// Command-line clients must never fall back to a different phone when
  /// a requested serial is missing, offline or ambiguous.
  public static func selectDevice(_ devices: [Device], serial: String?) throws -> Device {
    let candidates = devices.filter { $0.state == .online && (serial == nil || $0.id == serial) }
    guard candidates.count == 1, let device = candidates.first else {
      let reason = candidates.isEmpty ? "no matching online device" : "specify a single online serial"
      throw DroidMirroringError.deviceNotFound("\(reason) (online: \(devices.filter { $0.state == .online }.map(\.id)))")
    }
    return device
  }

  public func openDeviceTracker() async throws -> ADBConnection {
    try await openService("host:track-devices-l")
  }

  public func shell(_ command: String, serial: String, timeout: Duration = .seconds(30)) async throws -> String {
    let conn = try await openShell(command, serial: serial)
    defer { conn.close() }
    return try await withTimeout(timeout) {
      try await String(decoding: conn.readToEOF(), as: UTF8.self)
    }
  }

  /// Keep the shell open for commands such as logcat. Closing ends the command.
  public func openShell(_ command: String, serial: String) async throws -> ADBConnection {
    try await openService("shell:\(command)", serial: serial)
  }

  func openMacInputSocket(_ name: String, serial: String) async throws -> ADBConnection {
    try await openService("localabstract:\(name)", serial: serial)
  }

  // The first OKAY accepts the service, the second reports the bind or removal.
  public func forward(localPort: Int, remoteUnixSocket: String, serial: String) async throws {
    try await request("host-serial:\(serial):forward:tcp:\(localPort);localabstract:\(remoteUnixSocket)") {
      try await $0.readStatus()
    }
  }

  public func reverse(remoteUnixSocket: String, localPort: Int, serial: String) async throws {
    try await request("reverse:forward:localabstract:\(remoteUnixSocket);tcp:\(localPort)", serial: serial) {
      try await $0.readStatus()
    }
  }

  public func removeReverse(remoteUnixSocket: String, serial: String) async throws {
    try await request("reverse:killforward:localabstract:\(remoteUnixSocket)", serial: serial) {
      try await $0.readStatus()
    }
  }

  public func push(localPath: URL, remotePath: String, serial: String, mode: UInt32 = 0o644) async throws {
    try await withSyncSession(serial: serial) { session in
      try await session.send(localPath, to: remotePath, mode: mode)
    }
  }

  public func pull(remotePath: String, localPath: URL, serial: String) async throws {
    try await withSyncSession(serial: serial) { session in
      try await session.recv(remotePath, into: localPath)
    }
  }

  public func openSyncTransport(serial: String) async throws -> ADBConnection {
    try await openService("sync:", serial: serial)
  }

  /// Reuse one sync stream across a batch. An interrupted transaction may
  /// still be inside a DATA frame, so close it without writing a QUIT packet.
  public func withSyncSession<T: Sendable>(
    serial: String,
    isolation: isolated (any Actor)? = #isolation,
    _ operation: (SyncSession) async throws -> T
  ) async throws -> T {
    let conn = try await openSyncTransport(serial: serial)
    let session = SyncSession(connection: conn, idleTimeout: config.serviceTimeout)
    do {
      let result = try await operation(session)
      await session.quit()
      return result
    } catch {
      conn.close()
      throw error
    }
  }

  // MARK: parsing

  /// Parse one line of `host:devices-l` output into a Device.
  public static func parseDeviceLine(_ line: Substring) -> Device? {
    let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
    guard parts.count >= 2 else { return nil }
    let serial = parts[0]
    let stateRaw = parts[1]
    let state: Device.State
    switch stateRaw {
    case "device": state = .online
    case "offline": state = .offline
    case "unauthorized": state = .unauthorized
    case "recovery": state = .recovery
    default: state = .offline
    }
    var model = ""
    var transport: Device.Transport = .unknown
    for token in parts.dropFirst(2) {
      if token.hasPrefix("model:") {
        model = String(token.dropFirst("model:".count)).replacingOccurrences(of: "_", with: " ")
      } else if token.hasPrefix("usb:") {
        transport = .usb
      }
    }
    transport = detectTransport(serial: serial, current: transport)
    return Device(id: serial, model: model, transport: transport, state: state)
  }

  /// Determine whether a device is connected via USB or Wi-Fi from its serial
  /// and the parsed host:devices-l tokens.
  private static func detectTransport(serial: String, current: Device.Transport) -> Device.Transport {
    if current == .usb { return .usb }
    // A network serial includes a port.
    if serial.contains(":") {
      return .wifi
    }
    // Bonjour service names may omit the port.
    if serial.contains("._adb") {
      return .wifi
    }
    return .usb
  }
}
