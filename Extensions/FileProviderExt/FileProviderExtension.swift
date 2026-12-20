import FileProvider
import Foundation
import ADBKit
import SharedModels

final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension, Sendable {
  private let displayName: String
  private let serial: String?
  private let adb = ADBClient()
  private let requests = ProviderRequests()

  required init(domain: NSFileProviderDomain) {
    displayName = domain.displayName
    serial = FileProviderConfig.serial(fromDomain: domain.identifier)
    super.init()
  }

  func invalidate() { requests.invalidate() }

  private func device(for path: String, mutation: Bool = false) throws -> String {
    guard let serial else { throw NSFileProviderError(.notAuthenticated) }
    guard DeviceRoot.allows(path, mutation: mutation) else {
      throw NSFileProviderError(mutation ? .cannotSynchronize : .noSuchItem)
    }
    return serial
  }

  func item(
    for identifier: NSFileProviderItemIdentifier,
    request: NSFileProviderRequest,
    completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void
  ) -> Progress {
    let path = identifier == .rootContainer ? "" : identifier.rawValue
    return requests.run { [self] () async throws -> DroidMirroringItem in
      if path.isEmpty { return DroidMirroringItem.folder(name: displayName) }
      let serial = try device(for: path)
      if let root = DeviceRoot(rawValue: path) {
        return DroidMirroringItem.folder(name: root.displayName, path: path)
      }
      return try await adb.withSyncSession(serial: serial) {
        try await DroidMirroringItem.existing(path, session: $0)
      }
    } completion: { (item: DroidMirroringItem?, error: Error?) in
      completionHandler(item, error)
    }
  }

  func enumerator(
    for containerItemIdentifier: NSFileProviderItemIdentifier,
    request: NSFileProviderRequest
  ) throws -> NSFileProviderEnumerator {
    guard let serial else { throw NSFileProviderError(.notAuthenticated) }
    let root = containerItemIdentifier == .rootContainer
    let path = root ? "" : containerItemIdentifier.rawValue
    if !root { _ = try device(for: path) }
    return DirectoryEnumerator(path: path, serial: serial, adb: adb)
  }

  func fetchContents(
    for itemIdentifier: NSFileProviderItemIdentifier,
    version requestedVersion: NSFileProviderItemVersion?,
    request: NSFileProviderRequest,
    completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void
  ) -> Progress {
    let path = itemIdentifier.rawValue
    let version = requestedVersion?.contentVersion
    return requests.run { [self] () async throws -> (URL, DroidMirroringItem) in
      let serial = try device(for: path)
      return try await adb.withSyncSession(serial: serial) { session in
        let item = try await DroidMirroringItem.existing(path, session: session)
        guard item.entry.isFile else { throw CocoaError(.fileReadUnsupportedScheme) }
        if let version, item.itemVersion.contentVersion != version {
          throw NSFileProviderError(.versionNoLongerAvailable)
        }
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try await session.recv(path, into: local, total: UInt64(item.entry.size))
        return (local, item)
      }
    } completion: { result, error in
      completionHandler(result?.0, result?.1, error)
    }
  }

  func createItem(
    basedOn itemTemplate: NSFileProviderItem,
    fields: NSFileProviderItemFields,
    contents url: URL?,
    options: NSFileProviderCreateItemOptions = [],
    request: NSFileProviderRequest,
    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
  ) -> Progress {
    let parent = itemTemplate.parentItemIdentifier.rawValue
    let name = itemTemplate.filename
    let folder = itemTemplate.contentType == .folder
    return requests.run { [self] () async throws -> DroidMirroringItem in
      let path = try ADBClient.childPath(name, in: parent)
      let serial = try device(for: path, mutation: true)
      return try await adb.withSyncSession(serial: serial) { session in
        guard try await session.stat(path).mode == 0 else { throw NSFileProviderError(.filenameCollision) }
        let destination = ADBClient.shellArgument(path)
        if folder {
          try await adb.runFileCommand("mkdir \(destination)", serial: serial)
        } else if let url {
          try await adb.uploadFile(url, to: path, replacing: false, serial: serial, session: session)
        } else {
          try await adb.runFileCommand("set -C; : > \(destination)", serial: serial)
        }
        return try await DroidMirroringItem.existing(path, session: session)
      }
    } completion: { (item: DroidMirroringItem?, error: Error?) in
      completionHandler(item, [], false, error)
    }
  }

  func modifyItem(
    _ item: NSFileProviderItem,
    baseVersion version: NSFileProviderItemVersion,
    changedFields: NSFileProviderItemFields,
    contents newContents: URL?,
    options: NSFileProviderModifyItemOptions = [],
    request: NSFileProviderRequest,
    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
  ) -> Progress {
    let path = item.itemIdentifier.rawValue
    let base = version.contentVersion
    let modifyingContents = changedFields.contains(.contents)
    let moving = !changedFields.intersection([.filename, .parentItemIdentifier]).isEmpty
    return requests.run { [self] () async throws -> DroidMirroringItem in
      let serial = try device(for: path, mutation: true)
      // The identifier is the path itself. A rename or move would invalidate
      // it. Never acknowledge one without applying it.
      guard !moving, modifyingContents, let newContents else { throw NSFileProviderError(.cannotSynchronize) }
      return try await adb.withSyncSession(serial: serial) { session in
        let current = try await DroidMirroringItem.existing(path, session: session)
        guard current.entry.isFile, current.itemVersion.contentVersion == base else {
          throw NSFileProviderError(.cannotSynchronize)
        }
        try await adb.uploadFile(newContents, to: path, replacing: true, serial: serial, session: session)
        return try await DroidMirroringItem.existing(path, session: session)
      }
    } completion: { (item: DroidMirroringItem?, error: Error?) in
      completionHandler(item, changedFields.subtracting(.contents), false, error)
    }
  }

  func deleteItem(
    identifier: NSFileProviderItemIdentifier,
    baseVersion version: NSFileProviderItemVersion,
    options: NSFileProviderDeleteItemOptions = [],
    request: NSFileProviderRequest,
    completionHandler: @escaping (Error?) -> Void
  ) -> Progress {
    let path = identifier.rawValue
    let base = version.contentVersion
    let recursive = options.contains(.recursive)
    return requests.run { [self] () async throws -> Void in
      let serial = try device(for: path, mutation: true)
      let item = try await adb.withSyncSession(serial: serial) {
        try await DroidMirroringItem.existing(path, session: $0)
      }
      guard item.itemVersion.contentVersion == base else { throw NSFileProviderError(.deletionRejected) }
      let command = item.entry.isDirectory ? (recursive ? "rm -r" : "rmdir") : "rm"
      try await adb.runFileCommand("\(command) \(ADBClient.shellArgument(path))", serial: serial)
    } completion: { _, error in completionHandler(error) }
  }
}
