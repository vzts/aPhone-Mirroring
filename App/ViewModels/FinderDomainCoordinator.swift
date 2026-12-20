import AppKit
import Combine
import DeviceDiscovery
import FileProvider
import SharedModels
import os

/// Domain registration is intentionally inactive until the app and extension
/// are signed for the same group. Serialize asynchronous changes so an add
/// that finishes after unplugging a phone is followed by its removal.
@MainActor
final class FinderDomainCoordinator {
  static let shared = FinderDomainCoordinator()
  private let log = Logger(subsystem: "io.github.vzts.aphonemirroring", category: "finder")
  private let change: (Device, Bool) async throws -> Void
  private var cancellable: AnyCancellable?
  private var registered: [String: Device] = [:]
  private var pending: [Device]?
  private var worker: Task<Void, Never>?

  init(change: @escaping (Device, Bool) async throws -> Void = { device, adding in
    let domain = NSFileProviderDomain(identifier: FileProviderConfig.domainIdentifier(forSerial: device.id),
                                      displayName: device.displayName)
    if adding { try await NSFileProviderManager.add(domain) }
    else { try await NSFileProviderManager.remove(domain) }
  }) {
    self.change = change
  }

  func start(monitor: DeviceMonitor) {
    cancellable = monitor.$devices.removeDuplicates().sink { [weak self] devices in
      self?.reconcile(devices: devices)
    }
  }

  func stop() async {
    cancellable?.cancel()
    cancellable = nil
    reconcile(devices: [])
    await worker?.value
  }

  func reconcile(devices: [Device]) {
    pending = devices.filter { $0.state == .online }
    guard worker == nil else { return }
    worker = Task {
      while let online = pending {
        pending = nil
        let desired = Set(online.map(\.id))
        let obsolete = registered.values.filter { !desired.contains($0.id) }
        for device in obsolete { await update(device, adding: false) }
        for device in online where registered[device.id] == nil {
          guard pending == nil else { break }
          await update(device, adding: true)
        }
      }
      worker = nil
    }
  }

  private func update(_ device: Device, adding: Bool) async {
    do {
      try await change(device, adding)
      registered[device.id] = adding ? device : nil
    } catch {
      log.error("Finder domain change failed: \(error.localizedDescription, privacy: .private)")
    }
  }
}
