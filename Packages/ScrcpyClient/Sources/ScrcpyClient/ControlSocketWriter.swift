import Foundation
import Network
import Synchronization

/// Each packet is submitted in one write. NWConnection queues writes in
/// submission order and never waits for the peer on the calling thread.
public actor ControlSocketWriter {
  private let conn: NWConnection
  // enqueue() bypasses the actor. Reserve the final write in the same
  // critical section used to submit input, before waiting for the network.
  private enum State { case open, finishing, closed }
  private nonisolated let state = Mutex(State.open)

  public init(connection: NWConnection) {
    self.conn = connection
  }

  /// Submit directly from the AppKit event stream. Spawning an independent
  /// task per event can reorder a short down/move/up sequence under load.
  /// The UI cannot retry stale input. Use send() to observe a write failure.
  public nonisolated func enqueue(_ message: ControlMessage) {
    let data = message.serialize()
    state.withLock { phase in
      guard phase == .open else { return }
      conn.send(content: data, completion: .contentProcessed { _ in })
    }
  }

  public func send(_ message: ControlMessage) async throws {
    guard state.withLock({ $0 == .open }) else { throw POSIXError(.EPIPE) }
    try await write(message)
  }

  private func write(_ message: ControlMessage) async throws {
    let data = message.serialize()
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
      conn.send(content: data, completion: .contentProcessed { error in
        if let error { cont.resume(throwing: error) } else { cont.resume() }
      })
    }
  }

  /// Bound the final write when the phone has left the network.
  public func sendAndClose(_ message: ControlMessage, timeout: Duration = .seconds(1)) async {
    let reserved = state.withLock { phase in
      guard phase == .open else { return false }
      phase = .finishing
      return true
    }
    guard reserved else { return }
    let deadline = Task {
      do { try await Task.sleep(for: timeout) } catch { return }
      close()
    }
    try? await write(message)
    deadline.cancel()
    close()
  }

  public func close() {
    state.withLock { phase in
      guard phase != .closed else { return }
      phase = .closed
      conn.cancel()
    }
  }
}
