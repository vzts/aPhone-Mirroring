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
    try await prepareSetup(serial: serial, androidID: androidID, name: name).phone
  }

  /// 다른 Mac의 aPhone이 이미 연 포트가 있으면 닫지 않고 같은 포트를 함께 씁니다.
  /// `shared`가 true이면 이 Mac이 연 포트가 아닙니다.
  public func prepareSetup(serial: String, androidID: String, name: String) async throws
    -> (phone: TailscalePhone, shared: Bool) {
    let state = try await inspect(serial, expectedID: androidID)
    guard state.usb else { throw Failure.usbDebugging }
    let shared = TailscalePhone.ports.contains(state.port)
    guard state.secure, state.port <= 0 || shared, state.persistentPort <= 0 else { throw Failure.unsafeDevice }
    guard state.addresses.count == 1, let host = state.addresses.first else { throw Failure.network }
    let node = try await status(host).android(at: host)
    let phone = TailscalePhone(name: name, androidID: state.androidID, nodeID: node.ID,
                               host: host, port: shared ? state.port : Int.random(in: TailscalePhone.ports))
    return (phone, shared)
  }

  private func checkPeer(_ phone: TailscalePhone) async throws {
    guard TailscalePhone.ports.contains(phone.port),
          try await status(phone.host).android(at: phone.host).ID == phone.nodeID else { throw Failure.wrongPhone }
  }

  /// 포트를 새로 열었으면 true를 돌려줍니다. 같은 포트가 이미 열려 있으면 그대로 씁니다.
  @discardableResult
  public func enable(_ phone: TailscalePhone, via serial: String) async throws -> Bool {
    try await checkPeer(phone)
    let state = try await inspect(serial, expectedID: phone.androidID)
    guard state.usb else { throw Failure.usbDebugging }
    guard state.secure, state.port <= 0 || state.port == phone.port, state.persistentPort <= 0,
          state.addresses.contains(phone.host) else { throw Failure.unsafeDevice }
    guard state.port != phone.port else { return false }
    let reply = try await run(["-s", serial, "tcpip", String(phone.port)])
    guard reply.contains("restarting in TCP mode port: \(phone.port)") else { throw Failure.unavailable }
    return true
  }

  /// 휴대폰을 다시 시작하면 TCP 포트가 닫힙니다. 연결된 USB나 무선 디버깅으로
  /// 저장한 포트만 다시 엽니다. 다른 도구가 연 포트는 바꾸지 않습니다.
  /// 포트를 새로 열었으면 true를 돌려줍니다.
  public func restore(_ phone: TailscalePhone, via serial: String) async throws -> Bool {
    guard TailscalePhone.ports.contains(phone.port) else { throw Failure.wrongPhone }
    let state = try await inspect(serial, expectedID: phone.androidID)
    guard state.port <= 0 else { return false }
    guard state.usb else { throw Failure.usbDebugging }
    guard state.secure, state.persistentPort <= 0 else { throw Failure.unsafeDevice }
    let reply = try await run(["-s", serial, "tcpip", String(phone.port)])
    guard reply.contains("restarting in TCP mode port: \(phone.port)") else { throw Failure.unavailable }
    return true
  }

  /// Tailscale이 꺼져 있어도 같은 포트는 휴대폰의 Wi-Fi 주소에서도 열려 있습니다.
  /// Android가 `_adb._tcp`로 알린 사설 주소 중 저장한 포트만 연결하고 Android ID를 확인합니다.
  /// 연결한 시리얼을 돌려주고, 찾지 못하면 `Failure.network`를 던집니다.
  public func connectLocal(_ phone: TailscalePhone) async throws -> String {
    guard TailscalePhone.ports.contains(phone.port) else { throw Failure.wrongPhone }
    let services = try await run(["mdns", "services"])
    for host in Self.localHosts(port: phone.port, in: services) {
      try Task.checkCancellation()
      guard (try? await connector.connectOnline(host: host, port: phone.port)) != nil else { continue }
      let serial = "\(host):\(phone.port)"
      // 같은 Wi-Fi의 다른 기기일 수 있습니다. 확인하지 못한 연결은 남기지 않습니다.
      if let state = try? await inspect(serial, expectedID: phone.androidID),
         state.secure, state.port == phone.port {
        return serial
      }
      await connector.disconnect(host, phone.port)
    }
    throw Failure.network
  }

  static func localHosts(port: Int, in services: String) -> [String] {
    services.split(whereSeparator: \.isNewline).compactMap { row in
      let fields = row.split(whereSeparator: \.isWhitespace)
      guard fields.count == 3, fields[1] == "_adb._tcp" else { return nil }
      let parts = fields[2].split(separator: ":", omittingEmptySubsequences: false)
      guard parts.count == 2, parts[1].utf8.allSatisfy({ (48...57).contains($0) }), Int(parts[1]) == port,
            let address = IPv4Address(String(parts[0])) else { return nil }
      let octets = address.rawValue
      let lan = octets[0] == 10 || (octets[0] == 172 && (16...31).contains(octets[1]))
        || (octets[0] == 192 && octets[1] == 168)
      return lan ? address.debugDescription : nil
    }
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
