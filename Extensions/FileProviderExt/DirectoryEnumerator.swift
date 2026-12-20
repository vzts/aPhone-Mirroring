import Foundation
import FileProvider
import ADBKit
import SharedModels

final class DirectoryEnumerator: NSObject, NSFileProviderEnumerator {
  private let path: String
  private let serial: String
  private let adb: ADBClient
  private let requests = ProviderRequests()

  init(path: String, serial: String, adb: ADBClient) {
    self.path = path
    self.serial = serial
    self.adb = adb
  }

  func invalidate() { requests.invalidate() }

  func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
    requests.run { [path, serial, adb] in
      if path.isEmpty {
        return DeviceRoot.allCases.map { DroidMirroringItem.folder(name: $0.displayName, path: $0.rawValue) }
      }
      let entries = try await adb.withSyncSession(serial: serial) { try await $0.list(path) }
      return entries.compactMap { entry -> DroidMirroringItem? in
        guard entry.isDirectory || entry.isFile else { return nil }
        let child = path + "/" + entry.name
        guard DeviceRoot.allows(child) else { return nil }
        return DroidMirroringItem(entry: entry, remotePath: child)
      }
    } completion: { items, error in
      if let error { observer.finishEnumeratingWithError(error); return }
      observer.didEnumerate(items ?? [])
      observer.finishEnumerating(upTo: nil)
    }
  }

  func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
    // No remote journal. Require a fresh listing instead of claiming that
    // nothing changed on the device.
    observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired))
  }
}
