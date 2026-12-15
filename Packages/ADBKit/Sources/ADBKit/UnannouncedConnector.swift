import Foundation
import SharedModels

/// Connects to a paired phone that doesn't announce where wireless debugging
/// listens (see `ADBPortFinder`): finds the port, `adb connect`s to it, and
/// waits until adb lists it online.
public struct UnannouncedConnector: Sendable {
  public var findPort: @Sendable (_ host: String) async throws -> ADBPortFinder.Match?
  public var connect: @Sendable (_ host: String, _ port: Int) async throws -> Void
  public var disconnect: @Sendable (_ host: String, _ port: Int) async -> Void
  public var devices: @Sendable () async throws -> [Device]
  /// How long adb may take to finish TLS and list the phone online.
  public var onlineTimeout: Duration
  public var pollInterval: Duration

  public init(
    findPort: @escaping @Sendable (_ host: String) async throws -> ADBPortFinder.Match?,
    connect: @escaping @Sendable (_ host: String, _ port: Int) async throws -> Void,
    disconnect: @escaping @Sendable (_ host: String, _ port: Int) async -> Void,
    devices: @escaping @Sendable () async throws -> [Device],
    onlineTimeout: Duration = .seconds(8),
    pollInterval: Duration = .milliseconds(250)
  ) {
    self.findPort = findPort
    self.connect = connect
    self.disconnect = disconnect
    self.devices = devices
    self.onlineTimeout = onlineTimeout
    self.pollInterval = pollInterval
  }

  public init(wireless: ADBWirelessClient, adb: ADBClient = ADBClient(), options: ADBPortFinder.Options = .init()) {
    self.init(
      findPort: { try await ADBPortFinder.find(host: $0, options: options) },
      connect: { try await wireless.connect(host: $0, port: $1) },
      disconnect: { try? await wireless.disconnect(host: $0, port: $1) },
      devices: { try await adb.listDevices() }
    )
  }

  /// Returns the serial the phone came online as ("host:port").
  /// Throws `WirelessError.notListening` when nothing at `host` takes adb
  /// connections, `.unreachable` when nothing is at `host` at all.
  public func connect(host: String) async throws -> String {
    let match: ADBPortFinder.Match?
    do {
      match = try await findPort(host)
    } catch ADBPortFinder.FindError.unreachable {
      throw ADBWirelessClient.WirelessError.unreachable
    } catch ADBPortFinder.FindError.invalidHost(let host) {
      throw ADBWirelessClient.WirelessError.addressInvalid(host)
    } catch ADBPortFinder.FindError.socketFailed(let error) {
      throw ADBWirelessClient.WirelessError.adb(stderr: String(cString: strerror(error)))
    }
    guard let match else { throw ADBWirelessClient.WirelessError.notListening }
    return try await connectOnline(host: host, port: match.port)
  }

  /// adb가 성공을 출력해도 실제 목록에는 아직 offline일 수 있습니다.
  /// Bonjour가 먼저 연결했다면 같은 휴대폰의 그 연결을 그대로 씁니다.
  public func connectOnline(host: String, port: Int, announcedSerial: String? = nil) async throws -> String {
    try Task.checkCancellation()
    let serial = "\(host):\(port)"
    try await connect(host, port)
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: onlineTimeout)
    var state: Device.State?
    while true {
      try Task.checkCancellation()
      if let snapshot = try? await devices() {
        if let announcedSerial, snapshot.contains(where: { $0.id == announcedSerial && $0.state == .online }) {
          return announcedSerial
        }
        if let device = snapshot.first(where: { $0.id == serial }) {
          if device.state == .online { return serial }
          state = device.state
          if state == .unauthorized { break }
        }
      }
      if clock.now >= deadline { break }
      try await Task.sleep(for: pollInterval)
    }
    // Don't leave a dead connection for adb to keep retrying.
    try Task.checkCancellation()
    await disconnect(host, port)
    throw state == .unauthorized
      ? ADBWirelessClient.WirelessError.connectUnverified
      : ADBWirelessClient.WirelessError.notListening
  }
}
