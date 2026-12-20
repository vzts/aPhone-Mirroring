import Foundation
import FileProvider
import UniformTypeIdentifiers
import ADBKit
import SharedModels

final class DroidMirroringItem: NSObject, NSFileProviderItem, Sendable {
  let entry: SyncEntry
  let remotePath: String

  init(entry: SyncEntry, remotePath: String) {
    self.entry = entry
    self.remotePath = remotePath
  }

  static func folder(name: String, path: String = "") -> DroidMirroringItem {
    // A synthetic directory must not acquire a new version on every lookup.
    let entry = SyncEntry(mode: 0o040755, size: 0, mtime: 0, name: name)
    return DroidMirroringItem(entry: entry, remotePath: path)
  }

  static func existing(_ path: String, session: SyncSession) async throws -> DroidMirroringItem {
    let entry = try await session.stat(path)
    guard entry.isFile || entry.isDirectory else { throw NSFileProviderError(.noSuchItem) }
    return DroidMirroringItem(entry: entry, remotePath: path)
  }

  var itemIdentifier: NSFileProviderItemIdentifier {
    remotePath.isEmpty ? .rootContainer : .init(rawValue: remotePath)
  }

  var parentItemIdentifier: NSFileProviderItemIdentifier {
    if remotePath.isEmpty || DeviceRoot(rawValue: remotePath) != nil { return .rootContainer }
    return .init(rawValue: (remotePath as NSString).deletingLastPathComponent)
  }

  var filename: String { entry.name }

  var contentType: UTType {
    if entry.isDirectory { return .folder }
    return UTType(filenameExtension: (entry.name as NSString).pathExtension) ?? .data
  }

  var itemVersion: NSFileProviderItemVersion {
    let content = [entry.mtime.bigEndian, entry.size.bigEndian].withUnsafeBytes { Data($0) }
    let metadata = withUnsafeBytes(of: entry.mode.bigEndian) { Data($0) }
    return NSFileProviderItemVersion(contentVersion: content, metadataVersion: metadata)
  }

  var documentSize: NSNumber? { entry.isDirectory ? nil : NSNumber(value: entry.size) }

  var capabilities: NSFileProviderItemCapabilities {
    if entry.isFile { return [.allowsReading, .allowsWriting, .allowsDeleting] }
    var result: NSFileProviderItemCapabilities = [.allowsReading, .allowsContentEnumerating]
    if !remotePath.isEmpty, remotePath != DeviceRoot.sdCard.rawValue { result.insert(.allowsAddingSubItems) }
    if DeviceRoot.allows(remotePath, mutation: true) { result.insert(.allowsDeleting) }
    return result
  }

  var contentModificationDate: Date? {
    entry.mtime == 0 ? nil : Date(timeIntervalSince1970: TimeInterval(entry.mtime))
  }
}
