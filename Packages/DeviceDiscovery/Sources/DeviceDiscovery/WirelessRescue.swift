import Foundation

/// Addresses where paired phones were last seen on the network, most recent first.
public struct KnownWirelessHosts {
  public static let defaultsKey = "wireless.knownHosts"
  public static let limit = 3

  private let defaults: UserDefaults

  public init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
  }

  public var hosts: [String] { defaults.stringArray(forKey: Self.defaultsKey) ?? [] }

  public func record(_ host: String) {
    guard !host.isEmpty else { return }
    let list = [host] + hosts.filter { $0 != host }
    defaults.set(Array(list.prefix(Self.limit)), forKey: Self.defaultsKey)
  }
}

/// A paired phone normally comes back on its own: it announces itself over
/// mDNS and adb connects. The first time Wireless debugging is turned on after
/// the phone starts, Android 16 can fail to announce (see `ADBPortFinder`), and
/// nothing connects. While the Connect window is open with no phone connected,
/// look for paired phones at the addresses they used, a few times.
@MainActor
public final class WirelessRescue {
  public struct Environment {
    /// Addresses to try, most likely first.
    public var hosts: () -> [String]
    /// Addresses where a phone is announcing itself; adb connects those on its own.
    public var announcedHosts: () -> Set<String>
    /// True when some phone is already connected, or a pairing is under way.
    public var isBusy: () async -> Bool
    /// Finds the phone at an address and connects; returns its serial.
    public var connect: (String) async throws -> String

    public init(
      hosts: @escaping () -> [String],
      announcedHosts: @escaping () -> Set<String>,
      isBusy: @escaping () async -> Bool,
      connect: @escaping (String) async throws -> String
    ) {
      self.hosts = hosts
      self.announcedHosts = announcedHosts
      self.isBusy = isBusy
      self.connect = connect
    }
  }

  /// Waits before each look: soon after the window opens (mDNS usually wins
  /// within a second or two), then less and less often, for about eight minutes.
  public static let defaultSchedule: [Duration] =
    [.seconds(8), .seconds(15), .seconds(30), .seconds(60), .seconds(120), .seconds(240)]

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
        if let found = await self.look() {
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
    for host in environment.hosts() where !announced.contains(host) {
      if Task.isCancelled { return nil }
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
