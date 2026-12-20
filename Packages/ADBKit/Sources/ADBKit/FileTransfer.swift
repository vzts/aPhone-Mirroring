import Foundation
import SharedModels

/// A batch has one fixed source and destination, even if the browser navigates
/// elsewhere while we are walking the directory tree.
public struct FileTransferProgress: Equatable, Sendable {
  public enum Kind: Sendable { case download, upload }
  public let kind: Kind
  public fileprivate(set) var fileCount = 0
  public fileprivate(set) var currentIndex = 0
  public fileprivate(set) var currentName = ""
  public fileprivate(set) var currentBytes: UInt64 = 0
  public fileprivate(set) var currentTotal: UInt64 = 0
  public fileprivate(set) var totalBytes: UInt64 = 0
  fileprivate var completedBytes: UInt64 = 0

  public init(kind: Kind) { self.kind = kind }

  public var batchFraction: Double {
    guard totalBytes > 0 else { return 0 }
    return min(1, Double(completedBytes + currentBytes) / Double(totalBytes))
  }
}

public typealias FileTransferObserver = @Sendable (FileTransferProgress) -> Void

private struct TransferBatch {
  struct Item {
    let relative: String
    let local: URL
    let remote: String
    let size: UInt64?  // nil means directory
  }
  var items: [Item] = []
  var state: FileTransferProgress

  mutating func add(relative: String, local: URL, remote: String, size: UInt64?) {
    items.append(Item(relative: relative, local: local, remote: remote, size: size))
    if let size {
      state.fileCount += 1
      state.totalBytes += size
    }
  }
}

public extension ADBClient {
  static func shellArgument(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }

  /// Legacy ADB shell does not send exit codes. Require an explicit success
  /// line for a silent filesystem command, including mkdir, mv and rm.
  func runFileCommand(_ command: String, serial: String) async throws {
    let output = try await shell("(\(command)) && echo OK", serial: serial)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard output == "OK" else {
      throw DroidMirroringError.fileTransfer(output.isEmpty ? "command failed" : output)
    }
  }

  static func childPath(_ name: String, in directory: String) throws -> String {
    guard SyncEntry.validName(name), directory.hasPrefix("/"),
          directory.split(separator: "/").allSatisfy({ SyncEntry.validName(String($0)) }) else {
      throw DroidMirroringError.fileTransfer("invalid file name or directory")
    }
    return directory.hasSuffix("/") ? directory + name : directory + "/" + name
  }

  /// Publish a replacement only after SEND succeeds. A cancelled
  /// or failed transfer must leave the previous phone file intact.
  func uploadFile(_ file: URL, to path: String, replacing: Bool, serial: String,
                  session: SyncSession, progress: SyncProgress? = nil) async throws {
    let parent = (path as NSString).deletingLastPathComponent
    guard try Self.childPath((path as NSString).lastPathComponent, in: parent) == path else {
      throw DroidMirroringError.fileTransfer("invalid upload destination")
    }
    let staging = try Self.childPath(".aphone-\(UUID()).partial", in: parent)
    let temporary = Self.shellArgument(staging)
    let destination = Self.shellArgument(path)
    let check = replacing ? "-f" : "! -e"
    do {
      try await session.send(file, to: staging, progress: progress)
      try Task.checkCancellation()
      let command = "[ ! -L \(destination) ] && [ \(check) \(destination) ] && mv \(temporary) \(destination)"
      try await runFileCommand(command, serial: serial)
    } catch {
      _ = await Task { try? await runFileCommand("rm -f \(temporary)", serial: serial) }.value
      throw error
    }
  }

  /// Symlinks can point outside the selected tree, and reading a FIFO blocks.
  /// Only directories and regular files are part of a folder transfer.
  func upload(_ urls: [URL], to directory: String, serial: String,
              progress: @escaping FileTransferObserver) async throws {
    var batch = TransferBatch(state: FileTransferProgress(kind: .upload))
    var names = Set<String>()
    for url in urls {
      try Task.checkCancellation()
      let name = url.lastPathComponent
      guard url.isFileURL, names.insert(name).inserted else {
        throw DroidMirroringError.fileTransfer("invalid or duplicate upload: \(name)")
      }
      let remote = try Self.childPath(name, in: directory)
      let count = batch.items.count
      try Self.collect(url, relative: name, remote: remote, into: &batch)
      guard batch.items.count > count else {
        throw DroidMirroringError.fileTransfer("unsupported item: \(name)")
      }
    }
    guard !batch.items.isEmpty else { return }
    try await withSyncSession(serial: serial) { session in
      try await self.transfer(batch, serial: serial, session: session, progress: progress)
    }
  }

  func download(_ entries: [SyncEntry], from directory: String, to root: URL, serial: String,
                progress: @escaping FileTransferObserver) async throws -> URL? {
    guard !entries.isEmpty else { return nil }
    try Self.ensureDirectory(root)
    return try await withSyncSession(serial: serial) { session in
      var batch = TransferBatch(state: FileTransferProgress(kind: .download))
      for entry in entries {
        try Task.checkCancellation()
        let remote = try Self.childPath(entry.name, in: directory)
        guard entry.isFile || entry.isDirectory else {
          throw DroidMirroringError.fileTransfer("unsupported item: \(entry.name)")
        }
        let local = root.appendingPathComponent(entry.name)
        batch.add(relative: entry.name, local: local, remote: remote, size: entry.isFile ? UInt64(entry.size) : nil)
        if entry.isDirectory {
          for (path, child) in try await session.listRecursive(remote) where child.isFile || child.isDirectory {
            batch.add(relative: entry.name + "/" + path, local: local.appendingPathComponent(path),
                      remote: remote + "/" + path, size: child.isFile ? UInt64(child.size) : nil)
          }
        }
      }
      // A case-sensitive phone can contain A.txt and a.txt alongside each
      // other. Do not silently overwrite one on a case-insensitive Mac.
      let caseSensitive = try root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        .volumeSupportsCaseSensitiveNames == true
      var names = Set<String>()
      for item in batch.items {
        let key = caseSensitive ? item.relative : item.relative.folding(options: .caseInsensitive, locale: nil)
        guard names.insert(key).inserted else {
          throw DroidMirroringError.fileTransfer("duplicate download destination: \(item.relative)")
        }
      }
      try await self.transfer(batch, serial: serial, session: session, progress: progress)
      return batch.items.first?.local
    }
  }
}

private extension ADBClient {
  static func collect(_ url: URL, relative: String, remote: String, into batch: inout TransferBatch) throws {
    try Task.checkCancellation()
    let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
    guard values.isSymbolicLink != true else { return }
    if values.isDirectory == true {
      batch.add(relative: relative, local: url, remote: remote, size: nil)
      let children = try FileManager.default.contentsOfDirectory(at: url,
        includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
      for child in children where !FileProviderConfig.shouldFilter(filename: child.lastPathComponent) {
        let name = child.lastPathComponent
        try collect(child, relative: relative + "/" + name, remote: childPath(name, in: remote), into: &batch)
      }
    } else if values.isRegularFile == true {
      batch.add(relative: relative, local: url, remote: remote, size: UInt64(values.fileSize ?? 0))
    }
  }

  /// Directory entries precede their children. Never descend into a local
  /// symlink left in a previous download.
  static func ensureDirectory(_ url: URL) throws {
    let fs = FileManager.default
    try fs.createDirectory(at: url, withIntermediateDirectories: true)
    let attributes = try fs.attributesOfItem(atPath: url.path)
    guard attributes[.type] as? FileAttributeType == .typeDirectory else {
      throw DroidMirroringError.fileTransfer("not a directory: \(url.lastPathComponent)")
    }
  }

  func transfer(_ batch: TransferBatch, serial: String, session: SyncSession,
                progress: @escaping FileTransferObserver) async throws {
    var state = batch.state
    for item in batch.items {
      try Task.checkCancellation()
      guard let size = item.size else {
        if state.kind == .upload {
          // Shell commands use separate transports. The sync session stays open.
          let destination = Self.shellArgument(item.remote)
          try await runFileCommand("[ ! -L \(destination) ] && mkdir -p \(destination)", serial: serial)
        } else {
          try Self.ensureDirectory(item.local)
        }
        continue
      }
      state.currentName = item.relative
      state.currentTotal = size
      progress(state)
      let update: SyncProgress = { [state] bytes, _ in
        var sample = state
        sample.currentBytes = bytes
        progress(sample)
      }
      switch state.kind {
      case .upload:
        // One STAT over the existing stream avoids a separate adb shell for
        // every new file. Direct SEND truncates an existing file immediately.
        let existing = try await session.stat(item.remote)
        if existing.mode == 0 {
          try await session.send(item.local, to: item.remote, progress: update)
        } else if existing.isFile {
          try await uploadFile(item.local, to: item.remote, replacing: true, serial: serial,
                               session: session, progress: update)
        } else {
          throw DroidMirroringError.fileTransfer("not a regular file: \(item.relative)")
        }
      case .download:
        try await session.recv(item.remote, into: item.local, total: size, progress: update)
      }
      state.completedBytes += size
      state.currentIndex += 1
    }
  }
}
