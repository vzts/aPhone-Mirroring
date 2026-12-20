import Foundation
import Network
import SharedModels
import Synchronization

/// A single-use connection to the adb server. Commands use four ASCII hex
/// length bytes. After "sync:" the transport switches to the binary protocol.
public actor ADBConnection {
  private let nw: NWConnection?
  private var started = false
  private var receivedEOF = false
  private nonisolated let closed = Atomic(false)

  public init(host: String = "127.0.0.1", port: Int = 5037) {
    guard let rawPort = UInt16(exactly: port), rawPort != 0,
          let endpointPort = NWEndpoint.Port(rawValue: rawPort) else {
      nw = nil
      return
    }
    let params: NWParameters = .tcp
    if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
      tcp.noDelay = true
      tcp.enableKeepalive = true
    }
    nw = NWConnection(host: NWEndpoint.Host(host), port: endpointPort, using: params)
  }

  deinit { close() }

  public func open() async throws {
    guard let nw else { throw DroidMirroringError.adbProtocol("invalid server port") }
    guard !closed.load(ordering: .relaxed) else { throw CancellationError() }
    guard !started else {
      if case .ready = nw.state { return }
      throw DroidMirroringError.adbProtocol("connection already started")
    }
    started = true
    try Task.checkCancellation()
    // The state handler can see both a failure and a queued cancellation.
    // AsyncThrowingStream makes finish idempotent, including early cancellation.
    let states = AsyncThrowingStream<Void, Error> { startup in
      nw.stateUpdateHandler = { state in
        switch state {
        case .ready:
          startup.yield(())
          startup.finish()
        case .failed(let error), .waiting(let error):
          startup.finish(throwing: error)
        case .cancelled:
          startup.finish(throwing: CancellationError())
        default: break
        }
      }
      nw.start(queue: .global(qos: .userInitiated))
    }
    defer { nw.stateUpdateHandler = nil }
    do {
      var iterator = states.makeAsyncIterator()
      guard try await iterator.next() != nil else { throw CancellationError() }
      try Task.checkCancellation()
    } catch {
      close()
      throw error
    }
  }

  /// Network.framework cancellation is thread-safe and wakes a blocked read.
  /// A timeout, explicit shutdown and deinit may all close the same socket.
  public nonisolated func close() {
    if !closed.exchange(true, ordering: .relaxed) { nw?.cancel() }
  }

  private func receive(minimum: Int, maximum: Int) async throws -> Data {
    guard started, let nw, minimum > 0, maximum >= minimum, maximum <= Int(UInt32.max) else {
      throw DroidMirroringError.adbProtocol("invalid read")
    }
    try Task.checkCancellation()
    if receivedEOF { return Data() }
    let (chunk, final): (Data, Bool) = try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { cont in
        nw.receive(minimumIncompleteLength: minimum, maximumLength: maximum) { data, _, complete, error in
          // The wireless shell can end with Darwin ENODATA instead of a FIN.
          // Preserve any last bytes delivered alongside that indication.
          if let error, error != .posix(.ENODATA) {
            cont.resume(throwing: error)
          } else {
            cont.resume(returning: (data ?? Data(), complete || error != nil))
          }
        }
      }
    } onCancel: {
      self.close()
    }
    // TCP may deliver the last bytes and EOF together. Another receive
    // after that is rejected by Network.framework.
    receivedEOF = final
    return chunk
  }

  public func readExact(_ count: Int) async throws -> Data {
    if count == 0 { return Data() }
    let data = try await receive(minimum: count, maximum: count)
    guard data.count == count else {
      throw DroidMirroringError.adbProtocol("eof while reading \(count) bytes (got \(data.count))")
    }
    return data
  }

  /// Returns empty data at EOF.
  public func readAvailable(maxLength: Int = 64 * 1024) async throws -> Data {
    try await receive(minimum: 1, maximum: maxLength)
  }

  public func readToEOF() async throws -> Data {
    var data = Data()
    while true {
      let chunk = try await readAvailable()
      if chunk.isEmpty { return data }
      data.append(chunk)
    }
  }

  public func write(_ data: Data) async throws {
    guard started, let nw else { throw DroidMirroringError.adbProtocol("connection not open") }
    try Task.checkCancellation()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
        nw.send(content: data, completion: .contentProcessed { error in
          if let error { cont.resume(throwing: error) } else { cont.resume() }
        })
      }
    } onCancel: {
      self.close()
    }
  }

  public func sendCommand(_ command: String) async throws {
    guard command.utf8.count <= UInt16.max else {
      throw DroidMirroringError.adbProtocol("command exceeds four-digit length field")
    }
    try await write(Self.frame(command))
    try await readStatus()
  }

  func readStatus() async throws {
    let status = try await readExact(4)
    switch String(decoding: status, as: UTF8.self) {
    case "OKAY": return
    case "FAIL":
      let message = try await readLengthPrefixedString()
      throw DroidMirroringError.adbProtocol("FAIL: \(message)")
    default:
      throw DroidMirroringError.adbProtocol("unexpected status: \(status as NSData)")
    }
  }

  public func readLengthPrefixedString() async throws -> String {
    let length = try await Self.parseLength(readExact(4))
    let payload = try await readExact(length)
    return String(decoding: payload, as: UTF8.self)
  }

  static func parseLength(_ bytes: Data) throws -> Int {
    guard bytes.count == 4, let text = String(data: bytes, encoding: .ascii),
          text.allSatisfy(\.isHexDigit), let length = Int(text, radix: 16) else {
      throw DroidMirroringError.adbProtocol("invalid length: \(bytes as NSData)")
    }
    return length
  }

  static func frame(_ command: String) -> Data {
    var data = Data(String(format: "%04x", command.utf8.count).utf8)
    data.append(contentsOf: command.utf8)
    return data
  }
}
