import Foundation
import Network
import SharedModels

/// Bind the authorized Android device to one Tailscale node. Never rediscover
/// a mobile phone by sweeping ports or by trusting a previously seen IP alone.
public struct TailscalePhone: Codable, Equatable, Sendable {
  public let name: String
  public let androidID: String
  public let nodeID: String
  public let host: String
  public let port: Int
  public var serial: String { "\(host):\(port)" }

  // Outside the wireless debugging search range used by ADBPortFinder.
  static let ports = 61000...65535

  static func isTailnetIP(_ ip: String) -> Bool {
    guard let address = IPv4Address(ip) else { return false }
    let octets = address.rawValue
    return octets[0] == 100 && (64...127).contains(octets[1])
  }
}

public struct TailscaleClient: Sendable {
  public enum Failure: Error { case network, usbDebugging, unsafeDevice, wrongPhone, unavailable }

  struct Status: Decodable {
    struct Node: Decodable {
      let ID: String
      let OS: String
      let Online: Bool
      let TailscaleIPs: [String]?
    }
    let BackendState: String
    let Peer: [String: Node]

    func android(at host: String) throws -> Node {
      let peers = Peer.values.filter { $0.TailscaleIPs?.contains(host) == true }
      guard BackendState == "Running", TailscalePhone.isTailnetIP(host),
            peers.count == 1, let peer = peers.first,
            peer.OS.lowercased() == "android", peer.Online, !peer.ID.isEmpty
      else { throw Failure.network }
      return peer
    }
  }

  struct PhoneState {
    let androidID: String
    let secure: Bool
    let usb: Bool
    let port: Int
    let persistentPort: Int
    let addresses: [String]

    init(_ output: String) throws {
      // Empty properties are significant. Swift treats CRLF as one newline.
      let lines = output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        .map { $0.trimmingCharacters(in: .whitespaces) }
      guard lines.count >= 5, let id = Device.androidID(lines[0]),
            let current = Int(lines[3].isEmpty ? "0" : lines[3]), (-1...65535).contains(current),
            let persistent = Int(lines[4].isEmpty ? "0" : lines[4]), (-1...65535).contains(persistent)
      else { throw Failure.unsafeDevice }
      androidID = id
      secure = lines[1] == "1"
      usb = lines[2] == "1"
      port = current
      persistentPort = persistent
      addresses = lines.dropFirst(5).compactMap { line in
        let fields = line.split(whereSeparator: \.isWhitespace)
        guard fields.count >= 4, fields[1].hasPrefix("tun"), fields[2] == "inet",
              let address = fields[3].split(separator: "/").first,
              TailscalePhone.isTailnetIP(String(address)) else { return nil }
        return String(address)
      }
    }
  }

  private let connector: UnannouncedConnector
  private let run: @Sendable ([String]) async throws -> String
  private let status: @Sendable (String) async throws -> Status

  init(connector: UnannouncedConnector, run: @escaping @Sendable ([String]) async throws -> String,
       status: @escaping @Sendable (String) async throws -> Status) {
    self.connector = connector
    self.run = run
    self.status = status
  }

  public init(adbBinary: URL) {
    connector = UnannouncedConnector(wireless: ADBWirelessClient(adbBinary: adbBinary))
    run = { args in
      let result = try await CommandRunner.run(adbBinary, args, timeout: 8)
      guard result.status == 0 else { throw Failure.unavailable }
      return result.output
    }
    status = { host in
      // The carrier or LAN may use the same address range when the VPN is down.
      guard TailscalePhone.isTailnetIP(host),
            let route = try? await CommandRunner.run(URL(fileURLWithPath: "/sbin/route"),
              ["-n", "get", host], timeout: 3), route.status == 0,
            route.output.contains("interface: utun") else { throw Failure.network }
      let cli = URL(fileURLWithPath: "/Applications/Tailscale.app/Contents/MacOS/Tailscale")
      // Apps opened from Finder have no terminal. Without this switch the
      // bundled executable can try to launch a second Tailscale GUI.
      guard let result = try? await CommandRunner.run(cli, ["status", "--json"], timeout: 5,
                                                         environment: ["TAILSCALE_BE_CLI": "1"]),
            result.status == 0,
            let state = try? JSONDecoder().decode(Status.self, from: Data(result.output.utf8))
      else { throw Failure.network }
      return state
    }
  }

  private func inspect(_ serial: String, expectedID: String) async throws -> PhoneState {
    let output = try await run(["-s", serial, "shell",
      "settings get secure android_id; getprop ro.adb.secure; settings get global adb_enabled; getprop service.adb.tcp.port; getprop persist.adb.tcp.port; ip -o -4 addr show"])
    let state = try PhoneState(output)
    guard state.androidID == Device.androidID(expectedID) else { throw Failure.wrongPhone }
    return state
  }

  public func prepare(serial: String, androidID: String, name: String) async throws -> TailscalePhone {
    let state = try await inspect(serial, expectedID: androidID)
    guard state.usb else { throw Failure.usbDebugging }
    guard state.secure, state.port <= 0, state.persistentPort <= 0 else { throw Failure.unsafeDevice }
    guard state.addresses.count == 1, let host = state.addresses.first else { throw Failure.network }
    let node = try await status(host).android(at: host)
    return TailscalePhone(name: name, androidID: state.androidID, nodeID: node.ID,
                          host: host, port: Int.random(in: TailscalePhone.ports))
  }

  private func checkPeer(_ phone: TailscalePhone) async throws {
    guard TailscalePhone.ports.contains(phone.port),
          try await status(phone.host).android(at: phone.host).ID == phone.nodeID else { throw Failure.wrongPhone }
  }

  public func enable(_ phone: TailscalePhone, via serial: String) async throws {
    try await checkPeer(phone)
    let state = try await inspect(serial, expectedID: phone.androidID)
    guard state.usb else { throw Failure.usbDebugging }
    guard state.secure, state.port <= 0, state.persistentPort <= 0,
          state.addresses.contains(phone.host) else { throw Failure.unsafeDevice }
    let reply = try await run(["-s", serial, "tcpip", String(phone.port)])
    guard reply.contains("restarting in TCP mode port: \(phone.port)") else { throw Failure.unavailable }
  }

  public func connect(_ phone: TailscalePhone, restarting: Bool = false) async throws {
    for attempt in 0..<(restarting ? 4 : 1) {
      if restarting { try await Task.sleep(for: .milliseconds(800)) }
      try await checkPeer(phone)
      do {
        _ = try await connector.connectOnline(host: phone.host, port: phone.port)
      } catch ADBWirelessClient.WirelessError.unreachable where attempt < 3 && restarting {
        continue
      }
      do {
        let state = try await inspect(phone.serial, expectedID: phone.androidID)
        guard state.secure, state.port == phone.port, state.addresses.contains(phone.host)
        else { throw Failure.wrongPhone }
        return
      } catch {
        await connector.disconnect(phone.host, phone.port)
        throw error
      }
    }
    throw Failure.unavailable
  }

  /// Can also be closed over USB if the VPN has gone down. Never change
  /// another tool's TCP listener, even on the same phone.
  public func disable(_ phone: TailscalePhone, via serial: String) async throws {
    let state = try await inspect(serial, expectedID: phone.androidID)
    guard state.port == phone.port else { return } // already off or changed
    let reply = try await run(["-s", serial, "usb"])
    guard reply.contains("restarting in USB mode") else { throw Failure.unavailable }
    await connector.disconnect(phone.host, phone.port)
  }
}
