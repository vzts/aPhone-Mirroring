import Foundation
import Combine
import ADBKit
import DeviceDiscovery
import SharedModels

@MainActor
final class MobileMirroring: ObservableObject {
  static let shared = MobileMirroring()
  static let lowDataKey = "mobile.lowData"

  @Published private(set) var network: PhoneNetwork?
  private let probe = PhoneNetworkProbe()

  /// A Tailscale IP is stable across Wi-Fi and cellular handoffs. Only the
  /// phone can tell which transport is carrying the tunnel right now.
  func shouldLimit(_ serial: String, adb: ADBClient) async -> Bool {
    guard !terminating, !Task.isCancelled, let phone, phone.serial == serial,
          UserDefaults.standard.bool(forKey: Self.lowDataKey) else { return false }
    let current = await probe.current(for: serial) { try await adb.tailscaleNetwork(serial: serial) }
    guard !terminating, !Task.isCancelled, self.phone == phone else { return false }
    // Keep the last known route through a momentary loss of connectivity.
    if let current, network != current { network = current }
    return network == .cellular && UserDefaults.standard.bool(forKey: Self.lowDataKey)
  }

  private static let key = "mobile.tailscalePhone"
  private var reconnectTask: Task<Void, Never>?
  private var manualTask: Task<Void, Never>?
  private var terminating = false
  @Published private(set) var busy = false
  @Published private(set) var message: String?
  @Published private(set) var phone: TailscalePhone? = UserDefaults.standard.data(forKey: key)
    .flatMap { try? JSONDecoder().decode(TailscalePhone.self, from: $0) }

  private func save(_ value: TailscalePhone?, monitor: DeviceMonitor) {
    probe.reset()
    network = nil
    phone = value
    UserDefaults.standard.set(value.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.key)
    monitor.setMobilePhone(value)
  }

  func enable(_ device: Device, androidID: String?) {
    perform { client, monitor in
      guard self.phone == nil, let id = androidID, monitor.phoneKey(device.id) == id,
            monitor.devices.contains(where: { $0.id == device.id && $0.state == .online })
      else { throw TailscaleClient.Failure.wrongPhone }
      let phone = try await client.prepare(serial: device.id, androidID: id, name: device.displayName)
      guard !self.terminating else { return }
      // Keep an undo path even if restarting adbd drops the original transport.
      self.save(phone, monitor: monitor)
      do {
        try await client.enable(phone, via: device.id)
        try await client.connect(phone, restarting: true)
        try await self.mirror(phone, monitor: monitor)
      } catch {
        // If the original transport returned, close our listener on failed setup.
        if let local = monitor.localSerial(for: phone),
           (try? await client.disable(phone, via: local)) != nil {
          self.save(nil, monitor: monitor)
        }
        throw error
      }
    }
  }

  func reconnect() {
    perform { client, monitor in
      guard let phone = self.phone else { return }
      try await client.connect(phone)
      try await self.mirror(phone, monitor: monitor)
    }
  }

  func startAutoReconnect(monitor: DeviceMonitor) {
    guard !terminating, reconnectTask == nil, let phone, ResourceLocator.hasADB else { return }
    let client = TailscaleClient(adbBinary: ResourceLocator.adb)
    reconnectTask = Task {
      await MobileReconnect.watch(shouldConnect: {
        self.phone == phone && !self.busy && !monitor.waitingForInitialDiscovery &&
          SessionCoordinator.shared.canReconnectMobile(androidID: phone.androidID) &&
          !monitor.devices.contains { device in
            device.state == .online && (device.id == phone.serial || monitor.phoneKey(device.id) == phone.androidID)
          }
      }, connect: {
        try await client.connect(phone)
        try await self.waitForIdentity(phone, monitor: monitor)
      }, publish: {
        // The normal device-list observer handles auto-mirroring exactly once.
        self.message = nil
        monitor.setMobilePhone(phone, verified: true)
      })
    }
  }

  /// A requested TCP change must finish or roll back before the app quits.
  /// Do not cancel a write after it may already have reached the phone.
  func beginShutdown() {
    terminating = true
    probe.reset()
    reconnectTask?.cancel()
  }

  func waitUntilStopped() async {
    await reconnectTask?.value
    await manualTask?.value
  }

  private func waitForIdentity(_ phone: TailscalePhone, monitor: DeviceMonitor) async throws {
    for attempt in 0...40 {
      try Task.checkCancellation()
      if let id = monitor.phoneKey(phone.serial) {
        guard id == phone.androidID else { throw TailscaleClient.Failure.wrongPhone }
        return
      }
      guard !terminating, attempt < 40 else { throw TailscaleClient.Failure.unavailable }
      try await Task.sleep(for: .milliseconds(200))
    }
  }

  private func mirror(_ phone: TailscalePhone, monitor: DeviceMonitor) async throws {
    try await waitForIdentity(phone, monitor: monitor)
    guard !terminating else { return }
    monitor.setMobilePhone(phone, verified: true)
    // DeviceMonitor's publisher schedules the coordinator's device update.
    let session = SessionCoordinator.shared
    session.autoMirrorIfNeeded(devices: monitor.devices)
    guard let device = monitor.devices.first(where: { $0.id == phone.serial && $0.state == .online })
    else { throw TailscaleClient.Failure.unavailable }
    await session.startMirror(for: device)
  }

  func disable() {
    perform { client, monitor in
      guard let phone = self.phone else { return }
      let serial: String
      if let local = monitor.localSerial(for: phone) {
        serial = local
      } else {
        if !monitor.devices.contains(where: { $0.id == phone.serial && $0.state == .online }) {
          try await client.connect(phone)
        }
        serial = phone.serial
      }
      try await client.disable(phone, via: serial)
      self.save(nil, monitor: monitor)
    }
  }

  private func perform(_ operation: @escaping (TailscaleClient, DeviceMonitor) async throws -> Void) {
    guard !terminating, !busy, let monitor = SessionCoordinator.shared.monitor else { return }
    guard ResourceLocator.hasADB else {
      message = String(localized: "Bundled adb is missing — reinstall \(AppInfo.name).")
      return
    }
    busy = true
    message = nil
    let previous = reconnectTask
    previous?.cancel()
    reconnectTask = nil
    manualTask = Task {
      await previous?.value
      defer {
        manualTask = nil
        busy = false
        startAutoReconnect(monitor: monitor)
      }
      guard !terminating else { return }
      do {
        try await operation(TailscaleClient(adbBinary: ResourceLocator.adb), monitor)
      } catch TailscaleClient.Failure.network {
        message = String(localized: "Connect both devices to the same Tailscale network and allow incoming connections on the phone.")
      } catch TailscaleClient.Failure.usbDebugging {
        message = String(localized: "Turn on USB debugging in Developer options and leave it on while using mobile data.")
      } catch TailscaleClient.Failure.unsafeDevice {
        message = String(localized: "This phone needs ADB authentication enabled and no existing TCP debugging port.")
      } catch TailscaleClient.Failure.wrongPhone {
        message = String(localized: "Couldn’t verify the phone. Reconnect it via USB or Wi-Fi.")
      } catch {
        message = String(localized: "Check Tailscale and accept any debugging prompt on the phone. After a restart, reconnect via USB or Wi-Fi and set up again.")
      }
    }
  }
}
