import Foundation

/// Where paired phones were last seen on the network, most recent first: the
/// IPv4 address and the hardware (MAC) address that answered for it.
public struct KnownWirelessPhones {
  public struct Phone: Equatable, Sendable {
    public let host: String
    public let hardwareAddress: String?
    public init(host: String, hardwareAddress: String?) {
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
      return Phone(host: host, hardwareAddress: entry["mac"] as? String)
    }
  }

  public var hosts: [String] { phones.map(\.host) }

  /// Moves `host` to the front. A nil hardware address keeps the one known for
  /// that host: the phone is still there, the Mac just couldn't read it now.
  public func record(host: String, hardwareAddress: String?) {
    guard !host.isEmpty else { return }
    let known = phones
    let mac = hardwareAddress ?? known.first { $0.host == host }?.hardwareAddress
    let list = [Phone(host: host, hardwareAddress: mac)] + known.filter { $0.host != host }
    defaults.set(list.prefix(Self.limit).map { phone -> [String: String] in
      var entry = ["host": phone.host]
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
    /// Addresses where a phone is announcing itself; adb connects those on its own.
    public var announcedHosts: () -> Set<String>
    /// True when some phone is already connected, or a pairing is under way.
    public var isBusy: () async -> Bool
    /// The hardware address answering at an address now; nil when nothing
    /// answers or it can't be read.
    public var hardwareAddress: (String) async -> String?
    /// Finds the phone at an address and connects; returns its serial.
    public var connect: (String) async throws -> String

    public init(
      phones: @escaping () -> [KnownWirelessPhones.Phone],
      announcedHosts: @escaping () -> Set<String>,
      isBusy: @escaping () async -> Bool,
      hardwareAddress: @escaping (String) async -> String?,
      connect: @escaping (String) async throws -> String
    ) {
      self.phones = phones
      self.announcedHosts = announcedHosts
      self.isBusy = isBusy
      self.hardwareAddress = hardwareAddress
      self.connect = connect
    }
  }

  /// Waits before each look: soon after the window opens (mDNS usually wins
  /// within a second or two), then less and less often, for about eight minutes.
  public static let defaultSchedule: [Duration] =
    [.seconds(5), .seconds(15), .seconds(30), .seconds(60), .seconds(120), .seconds(240)]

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
      for delay in schedule {
        try? await Task.sleep(for: delay)
        guard !Task.isCancelled, let self else { return }
        let found = await self.look()
        // Stopped or started over meanwhile: the newer run owns `task`.
        guard !Task.isCancelled else { return }
        if let found {
          onConnected(found.serial, found.host)
          break
        }
      }
      self?.task = nil
    }
  }

  public func stop() {
    task?.cancel()
    task = nil
  }

  /// One look at every address that isn't announcing a phone.
  func look() async -> (serial: String, host: String)? {
    guard !(await environment.isBusy()) else { return nil }
    let announced = environment.announcedHosts()
    for phone in environment.phones() where !announced.contains(phone.host) {
      if Task.isCancelled { return nil }
      let host = phone.host
      guard let expected = phone.hardwareAddress else {
        print("[wireless] not looking at \(host): the phone's hardware address was never seen")
        continue
      }
      guard let seen = await environment.hardwareAddress(host) else {
        print("[wireless] not looking at \(host): no hardware address answers there")
        continue
      }
      guard seen == expected else {
        print("[wireless] not looking at \(host): \(seen) answers there, not the phone (\(expected))")
        continue
      }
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
