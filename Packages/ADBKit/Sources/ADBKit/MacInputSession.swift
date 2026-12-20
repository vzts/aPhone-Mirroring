import CryptoKit
import Foundation
import SharedModels

/// A session uses one ordered ADB stream, separate from clipboard synchronization.
@MainActor
public final class MacInputSession {
  public enum Edit: UInt8, Sendable {
    case heartbeat = 0, previousIME, mark, commit, finish, selectAll, delete, enter
  }

  static let component = "io.github.vzts.aphone.input/.MacInput"
  static let current = "settings get secure default_input_method"
  private let socket: ADBConnection
  private let queue: AsyncStream<Data>.Continuation
  private var sender: Task<Void, Never>?
  private var heartbeat: Task<Void, Never>?
  private var monitor: Task<Void, Never>?
  public private(set) var connected = true
  public private(set) var editing = true
  public var onEditorChanged: (() -> Void)?
  public var onDisconnect: (() -> Void)?

  static func frame(_ edit: Edit, _ text: String) -> Data? {
    let bytes = Data(text.utf8)
    guard bytes.count <= 16384 else { return nil }
    var data = Data([edit.rawValue, UInt8(bytes.count >> 8), UInt8(truncatingIfNeeded: bytes.count)])
    data.append(bytes)
    return data
  }

  public func send(_ edit: Edit, _ text: String = "") {
    guard connected, let packet = Self.frame(edit, text) else { return }
    if case .dropped = queue.yield(packet) { stop() }
  }

  private init(socket: ADBConnection, previous: String) {
    self.socket = socket
    let (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(256))
    queue = continuation
    sender = Task { [weak self] in
      do {
        for await data in stream {
          guard !Task.isCancelled else { return }
          try await socket.write(data)
        }
      } catch { self?.stop() }
    }
    send(.previousIME, previous)
    heartbeat = Task { [weak self] in
      while !Task.isCancelled {
        do { try await Task.sleep(for: .seconds(2)) } catch { return }
        self?.send(.heartbeat)
      }
    }
    monitor = Task { [weak self] in
      while !Task.isCancelled, let bytes = try? await socket.readAvailable(maxLength: 16),
            let state = bytes.last, let self {
        self.editing = state == 1
        self.onEditorChanged?()
      }
      self?.stop()
    }
  }

  func stop() {
    guard connected else { return }
    connected = false
    queue.finish()
    sender?.cancel()
    heartbeat?.cancel()
    monitor?.cancel()
    socket.close()
    onDisconnect?()
    onDisconnect = nil
  }

  static func validIME(_ value: String) -> Bool {
    value.range(of: #"^[A-Za-z0-9_][A-Za-z0-9_.]*/[A-Za-z0-9_.\$]+$"#, options: .regularExpression) != nil
      && !value.contains("\n") && value != component
  }

  /// Only use an explicitly installed companion identical to the bundled APK.
  static func installed(adb: ADBClient, serial: String) async -> Bool {
    guard let url = Bundle.main.url(forResource: "MacInput", withExtension: "apk"),
          let data = try? Data(contentsOf: url) else { return false }
    let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    let command = #"p=$(pm path io.github.vzts.aphone.input | sed -n '1s/^package://p'); [ -n "$p" ] && sha256sum "$p" | cut -d' ' -f1"#
    let actual = try? await adb.shell(command, serial: serial)
    return actual?.trimmingCharacters(in: .whitespacesAndNewlines) == hash
  }

  static func connect(adb: ADBClient, serial: String, previous: String) async throws -> MacInputSession? {
    guard validIME(previous) else { return nil }
    _ = try await adb.shell("ime enable \(component) && ime set \(component)", serial: serial)
    for _ in 0..<6 {
      try await Task.sleep(for: .milliseconds(140))
      let result = try await adb.shell("dumpsys activity service \(component) aphone-v1 | grep APHONE", serial: serial)
      let fields = result.split(whereSeparator: \.isWhitespace).map(String.init)
      guard fields.count == 3, fields[0] == "APHONE", fields[1].hasPrefix("aphone-"),
            UUID(uuidString: String(fields[1].dropFirst(7))) != nil,
            UUID(uuidString: fields[2]) != nil else { continue }
      let socket = try await adb.openMacInputSocket(fields[1], serial: serial)
      let reply = try? await withTimeout(.seconds(2)) { try await socket.readExact(36) }
      guard reply == Data(fields[2].utf8) else {
        socket.close()
        return nil
      }
      return MacInputSession(socket: socket, previous: previous)
    }
    return nil
  }
}
