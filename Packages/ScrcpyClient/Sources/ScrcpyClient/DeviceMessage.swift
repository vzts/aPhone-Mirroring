import Foundation
import Network
import SharedModels

/// Wire-format messages sent FROM scrcpy-server TO the client on the control socket.
/// Reference: scrcpy/server/src/main/java/com/genymobile/scrcpy/control/DeviceMessage.java
public enum DeviceMessageType: UInt8, Sendable {
  case clipboard = 0           // device clipboard text
  case ackClipboard = 1        // ack for a SET_CLIPBOARD round-trip (sequence echo)
  case uhidOutput = 2          // virtual HID device response
}

public enum DeviceMessage: Sendable {
  case clipboard(text: String)
  case ackClipboard(sequence: UInt64)
  case uhidOutput(id: UInt16, data: Data)
}

/// Reads `DeviceMessage`s off the control socket. The scrcpy control socket is
/// bidirectional — clients can write `ControlMessage`s and the server pushes
/// `DeviceMessage`s back. Run alongside `ControlSocketWriter` on the same NWConnection.
public actor DeviceMessageReader {
  private let conn: NWConnection
  private var closed = false

  public init(connection: NWConnection) {
    self.conn = connection
  }

  /// Subscribe to the stream of device messages. The stream terminates when the
  /// underlying connection is closed.
  public nonisolated func messages() -> AsyncStream<DeviceMessage> {
    AsyncStream(bufferingPolicy: .bufferingNewest(32)) { continuation in
      let task = Task { [weak self] in
        guard let self else { continuation.finish(); return }
        while !Task.isCancelled, await !self.closed {
          do {
            let msg = try await self.nextMessage()
            continuation.yield(msg)
          } catch {
            continuation.finish()
            return
          }
        }
        continuation.finish()
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }

  public func close() {
    closed = true
    conn.cancel()
  }

  // MARK: framing

  private func nextMessage() async throws -> DeviceMessage {
    let typeByte = try await conn.readExactly(1).first!
    guard let type = DeviceMessageType(rawValue: typeByte) else {
      // Unknown type — we don't know the payload length, so we can't safely skip.
      // Close the channel to avoid desync.
      closed = true
      throw DroidMirroringError.scrcpyProtocol("unknown device message type \(typeByte)")
    }
    switch type {
    case .clipboard:
      let len: UInt32 = try await conn.readExactly(4).bigEndian()
      guard len <= 262_139 else { throw DroidMirroringError.scrcpyProtocol("oversized clipboard") }
      let bytes = try await conn.readExactly(Int(len))
      return .clipboard(text: String(decoding: bytes, as: UTF8.self))
    case .ackClipboard:
      let seq: UInt64 = try await conn.readExactly(8).bigEndian()
      return .ackClipboard(sequence: seq)
    case .uhidOutput:
      let header = try await conn.readExactly(4)
      let id: UInt16 = header.bigEndian()
      let len: UInt16 = header.bigEndian(at: 2)
      let data = try await conn.readExactly(Int(len))
      return .uhidOutput(id: id, data: data)
    }
  }
}
