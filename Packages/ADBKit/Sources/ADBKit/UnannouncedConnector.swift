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
    try await connect(host, match.port)
    let serial = "\(host):\(match.port)"
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: onlineTimeout)
    var state: Device.State?
    while true {
      if let device = try? await devices().first(where: { $0.id == serial }) {
        if device.state == .online { return serial }
        state = device.state
      }
      if clock.now >= deadline { break }
      try await Task.sleep(for: pollInterval)
    }
    // Don't leave a dead connection for adb to keep retrying.
    await disconnect(host, match.port)
    throw state == .unauthorized
      ? ADBWirelessClient.WirelessError.connectUnverified
      : ADBWirelessClient.WirelessError.notListening
  }
}
