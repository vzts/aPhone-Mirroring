import Darwin
import Foundation
import SharedModels

/// Sync commands carry a four-byte ID and little-endian binary fields.
public enum SyncCommand: String, Sendable {
  case stat = "STAT"   // stat one path
  case list = "LIST"   // list directory entries
  case send = "SEND"   // upload file
  case recv = "RECV"   // download file
  case data = "DATA"   // chunk of file contents (used within send/recv)
  case done = "DONE"   // end of stream marker (also: last-chunk for SEND with mtime)
  case okay = "OKAY"   // SEND finished ok
  case fail = "FAIL"   // error, followed by message
  case dent = "DENT"   // one LIST entry
  case quit = "QUIT"   // end sync session
}

public struct SyncEntry: Sendable, Hashable, Identifiable {
  /// Android file names are byte sequences. Swift String equality would
  /// merge distinct entries such as precomposed and decomposed accents.
  public struct ID: Hashable, Sendable {
    fileprivate let name: String

    public static func == (lhs: ID, rhs: ID) -> Bool {
      lhs.name.utf8.elementsEqual(rhs.name.utf8)
    }
  }

  public let mode: UInt32
  public let size: UInt32
  public let mtime: UInt32
  public let id: ID
  public var name: String { id.name }

  public var isDirectory: Bool { (mode & 0o170000) == 0o040000 }
  public var isFile: Bool { (mode & 0o170000) == 0o100000 }
  public var isSymlink: Bool { (mode & 0o170000) == 0o120000 }

  /// Directory replies describe a single path component, never a path.
  public static func validName(_ name: String) -> Bool {
    !name.isEmpty && name != "." && name != ".." && !name.utf8.contains(0x2F) && !name.utf8.contains(0)
  }

  public init(mode: UInt32, size: UInt32, mtime: UInt32, name: String) {
    self.mode = mode
    self.size = size
    self.mtime = mtime
    id = ID(name: name)
  }
}

/// Reports bytes transferred / total during sync recv/send.
/// `total` is nil when we don't know up-front (rare — STAT before recv gives it).
public typealias SyncProgress = @Sendable (_ bytes: UInt64, _ total: UInt64?) -> Void

/// High-level sync session bound to one device. Open with
/// `ADBClient.openSyncTransport(serial:)` → wrap in `SyncSession(connection:)`.
public actor SyncSession {
  private let conn: ADBConnection
  private let idleTimeout: Duration
  private var unread = Data()
  private var closed = false
  private var busy = false

  /// Max chunk size adb supports in a single DATA frame. Larger payloads must be
  /// split. The wire protocol caps this at 64 KiB on older devices; modern adb
  /// uses 1 MiB. Going with 64 KiB is the safe lowest common denominator.
  public static let maxChunk = 64 * 1024

  public init(connection: ADBConnection, idleTimeout: Duration = .seconds(10)) {
    self.conn = connection
    self.idleTimeout = idleTimeout
  }

  // Actor isolation alone allows two commands to interleave at an await.
  private func begin() throws {
    try Task.checkCancellation()
    guard !closed, !busy else {
      throw DroidMirroringError.adbProtocol("sync session is closed or busy")
    }
    busy = true
  }

  public func list(_ remotePath: String) async throws -> [SyncEntry] {
    try begin()
    defer { busy = false }
    try await sendFrame(.list, payload: Data(remotePath.utf8))
    var entries: [SyncEntry] = []
    while true {
      let (id, mode) = try await readHeader()
      switch id {
      case .dent:
        let fields = try await read(12)
        let length = Int(fields.uint32LE(at: 8))
        guard (1...4096).contains(length) else {
          throw DroidMirroringError.adbProtocol("invalid directory entry length")
        }
        let bytes = try await read(length)
        guard let name = String(data: bytes, encoding: .utf8) else {
          throw DroidMirroringError.adbProtocol("invalid UTF-8 in directory entry")
        }
        if name == "." || name == ".." { continue }
        guard SyncEntry.validName(name) else {
          throw DroidMirroringError.adbProtocol("invalid directory entry name")
        }
        entries.append(SyncEntry(mode: mode, size: fields.uint32LE(at: 0),
                                 mtime: fields.uint32LE(at: 4), name: name))
      case .done:
        _ = try await read(12)
        return entries
      default:
        throw DroidMirroringError.adbProtocol("LIST: unexpected id \(id.rawValue)")
      }
    }
  }

  /// Recursive variant — depth-first walk from `remotePath`. Yields every file +
  /// directory under it as `(relativePath, entry)` tuples, where `relativePath`
  /// is relative to the original path (e.g. `"sub/foo.jpg"`).
  ///
  /// Directories are yielded BEFORE their children so callers can `mkdir` first.
  public func listRecursive(_ remotePath: String) async throws -> [(String, SyncEntry)] {
    var results: [(String, SyncEntry)] = []
    try await walk(absolute: remotePath, relative: "", into: &results)
    return results
  }

  private func walk(absolute: String, relative: String, into results: inout [(String, SyncEntry)]) async throws {
    let entries = try await list(absolute)
    for entry in entries {
      let childRel = relative.isEmpty ? entry.name : "\(relative)/\(entry.name)"
      let childAbs = absolute.hasSuffix("/") ? "\(absolute)\(entry.name)" : "\(absolute)/\(entry.name)"
      results.append((childRel, entry))
      if entry.isDirectory {
        try await walk(absolute: childAbs, relative: childRel, into: &results)
      }
    }
  }

  // MARK: STAT

  public func stat(_ remotePath: String) async throws -> SyncEntry {
    try begin()
    defer { busy = false }
    try await sendFrame(.stat, payload: Data(remotePath.utf8))
    let (id, mode) = try await readHeader()
    guard id == .stat else {
      throw DroidMirroringError.adbProtocol("STAT: unexpected id \(id.rawValue)")
    }
    let fields = try await read(8)
    return SyncEntry(mode: mode, size: fields.uint32LE(at: 0), mtime: fields.uint32LE(at: 4),
                     name: (remotePath as NSString).lastPathComponent)
  }

  /// Stage on the destination volume so rename can replace an existing file
  /// atomically. Never unlink the old file or recursively delete a directory.
  public func recv(
    _ remotePath: String,
    into local: URL,
    total: UInt64? = nil,
    maximumBytes: UInt64? = nil,
    progress: SyncProgress? = nil
  ) async throws {
    try begin()
    defer { busy = false }
    let tmp = local.deletingLastPathComponent().appendingPathComponent(".aphone-\(UUID()).partial")
    try Data().write(to: tmp, options: .withoutOverwriting)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let handle = try FileHandle(forWritingTo: tmp)
    defer { try? handle.close() }

    try await sendFrame(.recv, payload: Data(remotePath.utf8))
    var transferred: UInt64 = 0
    while true {
      let (id, length) = try await readHeader()
      switch id {
      case .data:
        guard length <= 1024 * 1024 else {
          throw DroidMirroringError.adbProtocol("oversized sync DATA frame")
        }
        if let maximumBytes, transferred + UInt64(length) > maximumBytes {
          throw DroidMirroringError.fileTransfer("download exceeds size limit")
        }
        let chunk = try await read(Int(length))
        try handle.write(contentsOf: chunk)
        transferred += UInt64(chunk.count)
        progress?(transferred, total)
      case .done:
        // Legacy LIST/STAT encode only the low 32 bits for a large file.
        if let total, transferred != total,
           total != UInt64(UInt32(truncatingIfNeeded: transferred)) {
          throw DroidMirroringError.fileTransfer("expected \(total) bytes, received \(transferred)")
        }
        try Task.checkCancellation()
        try handle.close()
        guard rename(tmp.path, local.path) == 0 else {
          throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return
      default:
        throw DroidMirroringError.adbProtocol("RECV: unexpected id \(id.rawValue)")
      }
    }
  }

  /// Open and validate the source before asking the phone to truncate its copy.
  public func send(
    _ local: URL,
    to remotePath: String,
    mode: UInt32 = 0o644,
    progress: SyncProgress? = nil
  ) async throws {
    try begin()
    defer { busy = false }
    let attrs = try FileManager.default.attributesOfItem(atPath: local.path)
    guard attrs[.type] as? FileAttributeType == .typeRegular else {
      throw DroidMirroringError.fileTransfer("not a regular file: \(local.lastPathComponent)")
    }
    let handle = try FileHandle(forReadingFrom: local)
    defer { try? handle.close() }
    let total = attrs[.size] as? UInt64
    try await sendFrame(.send, payload: Data("\(remotePath),\(mode)".utf8))
    var transferred: UInt64 = 0
    while let chunk = try handle.read(upToCount: Self.maxChunk), !chunk.isEmpty {
      try await sendFrame(.data, payload: chunk)
      transferred += UInt64(chunk.count)
      progress?(transferred, total)
    }

    if let total, transferred != total {
      throw DroidMirroringError.fileTransfer("file size changed during transfer")
    }
    let seconds = (attrs[.modificationDate] as? Date ?? Date()).timeIntervalSince1970
    let mtime = UInt32(min(max(0, seconds), Double(UInt32.max)))
    var done = Data(SyncCommand.done.rawValue.utf8)
    done.appendLE(UInt32: mtime)
    try await write(done)
    let (reply, _) = try await readHeader()
    guard reply == .okay else {
      throw DroidMirroringError.adbProtocol("SEND: unexpected reply \(reply.rawValue)")
    }
  }

  public func quit() async {
    guard !closed else { return }
    closed = true
    if !busy { try? await sendFrame(.quit, payload: Data()) }
    conn.close()
  }

  /// A single read often contains hundreds of DENT records. Slice complete
  /// fields in place, copying just the tail when a field spans reads. Bound
  /// each period without progress, never the duration of a whole transfer.
  private func read(_ count: Int) async throws -> Data {
    try Task.checkCancellation()
    if unread.count < count {
      var bytes = Data()
      if !unread.isEmpty { bytes.append(unread) }
      repeat {
        let chunk = try await withTimeout(idleTimeout) { [conn] in
          try await conn.readAvailable(maxLength: 4 * Self.maxChunk)
        }
        guard !chunk.isEmpty else { throw DroidMirroringError.adbProtocol("truncated sync reply") }
        if bytes.isEmpty { bytes = chunk } else { bytes.append(chunk) }
      } while bytes.count < count
      unread = bytes
    }
    defer { unread.removeFirst(count) }
    return unread.prefix(count)
  }

  private func write(_ bytes: Data) async throws {
    try await withTimeout(idleTimeout) { [conn] in try await conn.write(bytes) }
  }

  private func sendFrame(_ id: SyncCommand, payload: Data) async throws {
    var frame = Data(capacity: 8 + payload.count)
    frame.append(contentsOf: id.rawValue.utf8)
    frame.appendLE(UInt32: UInt32(payload.count))
    frame.append(payload)
    try await write(frame)
  }

  /// Every reply starts with an ID and a 32-bit field, even FAIL. Read
  /// them together to cut async round trips on large directory listings.
  private func readHeader() async throws -> (SyncCommand, UInt32) {
    let header = try await read(8)
    guard let id = SyncCommand(rawValue: String(decoding: header.prefix(4), as: UTF8.self)) else {
      throw DroidMirroringError.adbProtocol("invalid sync id")
    }
    let value = header.uint32LE(at: 4)
    if id == .fail {
      guard value <= 65536 else { throw DroidMirroringError.adbProtocol("oversized sync error") }
      let bytes = try await read(Int(value))
      throw DroidMirroringError.adbProtocol("sync FAIL: \(String(decoding: bytes, as: UTF8.self))")
    }
    return (id, value)
  }
}

private extension Data {
  func uint32LE(at offset: Int) -> UInt32 {
    withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }.littleEndian
  }

  mutating func appendLE(UInt32 v: UInt32) {
    var le = v.littleEndian
    Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
  }
}
