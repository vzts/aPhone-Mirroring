import Foundation

/// Where paired phones were last seen on the network, most recent first: the
/// IPv4 address and the hardware (MAC) address that answered for it.
public struct KnownWirelessPhones {
  public struct Phone: Equatable, Sendable {
    public let host: String
    public let hardwareAddress: String?
    public let port: Int?
    public init(host: String, hardwareAddress: String?, port: Int? = nil) {
      self.port = port.flatMap { (1...65535).contains($0) ? $0 : nil }
      self.host = host
      self.hardwareAddress = hardwareAddress
    }
  }

  public static let defaultsKey = "wireless.knownPhones"
  public static let limit = 3

  private let defaults: UserDefaults

  public init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
  }

  public var phones: [Phone] {
    (defaults.array(forKey: Self.defaultsKey) ?? []).compactMap { item in
      guard let entry = item as? [String: Any], let host = entry["host"] as? String, !host.isEmpty else { return nil }
      return Phone(host: host, hardwareAddress: entry["mac"] as? String, port: (entry["port"] as? String).flatMap(Int.init))
    }
  }

  public var hosts: [String] { phones.map(\.host) }

  /// Moves `host` to the front. A nil hardware address keeps the one known for
  /// that host: the phone is still there, the Mac just couldn't read it now.
  public func record(host: String, hardwareAddress: String?, port: Int? = nil) {
    guard !host.isEmpty else { return }
    let known = phones
    let old = known.first { $0.host == host }
    let mac = hardwareAddress ?? old?.hardwareAddress
    let lastPort = mac == old?.hardwareAddress ? old?.port : nil
    let phone = Phone(host: host, hardwareAddress: mac, port: port ?? lastPort)
    let list = [phone] + known.filter { $0.host != host && (mac == nil || $0.hardwareAddress != mac) }
    guard list != known else { return }
    defaults.set(list.prefix(Self.limit).map { phone -> [String: String] in
      var entry = ["host": phone.host]
      if let port = phone.port { entry["port"] = String(port) }
      if let mac = phone.hardwareAddress { entry["mac"] = mac }
      return entry
    }, forKey: Self.defaultsKey)
  }
}

/// A paired phone normally comes back on its own: it announces itself over
/// mDNS and adb connects. The first time Wireless debugging is turned on after
/// the phone starts, Android 16 can fail to announce (see `ADBPortFinder`), and
/// nothing connects. While the Connect window is open with no phone connected,
/// look for paired phones at the addresses they used, a few times — only
/// where the device answering now has the phone's hardware address: DHCP can
/// give that address to someone else's laptop, and its ports aren't ours to sweep.
@MainActor
public final class WirelessRescue {
  public struct Environment {
    /// Phones to look for, most likely first.
    public var phones: () -> [KnownWirelessPhones.Phone]
    /// 연결 주소가 보이면 포트 전체를 검색하지 않습니다.
    public var announcedHosts: () -> Set<String>
    /// True when some phone is already connected, or a pairing is under way.
    public var isBusy: () async -> Bool
    /// The hardware address answering at an address now; nil when nothing
    /// answers or it can't be read.
    public var hardwareAddress: (String) async -> String?
    /// Finds the phone at an address and connects; returns its serial.
    public var connect: (String) async throws -> String

    public var endpoints: () -> [WirelessEndpoint]
    public var trusted: (String) -> Bool
    public var direct: ((String, Int, String?) async throws -> String)?

    public init(
      phones: @escaping () -> [KnownWirelessPhones.Phone],
      announcedHosts: @escaping () -> Set<String>,
      isBusy: @escaping () async -> Bool,
      hardwareAddress: @escaping (String) async -> String?,
      connect: @escaping (String) async throws -> String,
      endpoints: @escaping () -> [WirelessEndpoint] = { [] },
      trusted: @escaping (String) -> Bool = { _ in false },
      direct: ((String, Int, String?) async throws -> String)? = nil
    ) {
      self.phones = phones
      self.announcedHosts = announcedHosts
      self.isBusy = isBusy
      self.hardwareAddress = hardwareAddress
      self.connect = connect
      self.endpoints = endpoints
      self.trusted = trusted
      self.direct = direct
    }
  }

  // 처음 두 번은 알려진 포트만 확인합니다. 넓은 검색은 횟수를 제한하고,
  // 이후에는 새 주소가 도착하거나 맥이 깨어나기 전까지 가볍게 확인합니다.
  public static let defaultSchedule: [Duration] =
    [.milliseconds(350), .seconds(1), .seconds(3), .seconds(15), .seconds(30), .seconds(60), .seconds(120), .seconds(240)]

  private let environment: Environment
  private let schedule: [Duration]
  private var task: Task<Void, Never>?

  public init(environment: Environment, schedule: [Duration] = WirelessRescue.defaultSchedule) {
    self.environment = environment
    self.schedule = schedule
  }

  public var isRunning: Bool { task != nil }

  /// Starts over from the first look. `onConnected` gets the serial and address.
  public func start(onConnected: @escaping (_ serial: String, _ host: String) -> Void) {
    task?.cancel()
    task = Task { [weak self, schedule] in
      var attempt = 0
      while attempt < schedule.count || (!schedule.isEmpty && self?.environment.direct != nil) {
        let delay = attempt < schedule.count ? schedule[attempt] : .seconds(60)
        try? await Task.sleep(for: delay)
        guard !Task.isCancelled, let self else { return }
        let broad = self.environment.direct == nil || (2..<schedule.count).contains(attempt)
        let found = await self.look(allowSearch: broad)
        attempt += 1
        // Stopped or started over meanwhile: the newer run owns `task`.
        guard !Task.isCancelled else { return }
        if let found {
          self.task = nil
          onConnected(found.serial, found.host)
          return
        }
      }
      self?.task = nil
    }
  }

  public func stop() {
    task?.cancel()
    task = nil
  }

  func look(allowSearch: Bool = true) async -> (serial: String, host: String)? {
    guard !Task.isCancelled, !(await environment.isBusy()), !Task.isCancelled else { return nil }
    if let direct = environment.direct {
      // 페어링 서비스와 다른 사람의 기기는 제외합니다. 새 IP와 포트를 우선합니다.
      for endpoint in environment.endpoints() where endpoint.kind == .tlsConnect && environment.trusted(endpoint.serial) {
        guard !Task.isCancelled else { return nil }
        if let serial = try? await direct(endpoint.host, endpoint.port, endpoint.serial) {
          return (serial, endpoint.host)
        }
        guard !Task.isCancelled, !(await environment.isBusy()) else { return nil }
      }
    }
    for phone in environment.phones() {
      guard !Task.isCancelled else { return nil }
      let host = phone.host
      // IP로 처음 등록했다면 아직 Bonjour 이름을 모를 수 있습니다.
      let candidate = environment.endpoints().first {
        $0.kind == .tlsConnect && $0.host == host && !environment.trusted($0.serial)
      }
      guard !environment.announcedHosts().contains(host) || candidate != nil else { continue }
      guard allowSearch || phone.port != nil || candidate != nil else { continue }
      guard let expected = phone.hardwareAddress,
            await environment.hardwareAddress(host) == expected else { continue }
      guard !Task.isCancelled, !(await environment.isBusy()), !Task.isCancelled else { return nil }
      if let candidate, let direct = environment.direct {
        if environment.endpoints().contains(candidate),
           let serial = try? await direct(host, candidate.port, candidate.serial) {
          return (serial, host)
        }
        continue
      }
      guard !environment.announcedHosts().contains(host) else { continue }
      if let port = phone.port, let direct = environment.direct,
         let serial = try? await direct(host, port, nil) {
        return (serial, host)
      }
      guard allowSearch, !Task.isCancelled, !environment.announcedHosts().contains(host),
            !(await environment.isBusy()), !Task.isCancelled else { continue }
      do {
        let serial = try await environment.connect(host)
        print("[wireless] found unannounced phone at \(host) -> \(serial)")
        return (serial, host)
      } catch is CancellationError {
        return nil
      } catch {
        print("[wireless] no phone at \(host): \(error)")
      }
    }
    return nil
  }
}
