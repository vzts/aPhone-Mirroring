import Foundation
import Network
import Synchronization

/// Each write contains exactly one complete message. Both ends advance in
/// the same order, even if ADB delivers a later message on another socket first.
public actor ControlSocketWriter {
  private let lanes: [NWConnection]
  private enum Phase { case open, finishing, closed }
  private struct State {
    var phase = Phase.open
    var next = 0
  }
  private nonisolated let state = Mutex(State())

  public nonisolated let supportsPhoneCursor: Bool

  public init(connection: NWConnection, additional: [NWConnection] = [], supportsPhoneCursor: Bool = false) {
    self.supportsPhoneCursor = supportsPhoneCursor
    lanes = [connection] + additional
  }

  /// Submit directly from the AppKit event stream. Spawning an independent
  /// task per event can reorder a short down/move/up sequence under load.
  /// The UI cannot retry stale input. Use send() to observe a write failure.
  public nonisolated func enqueue(_ message: ControlMessage) {
    _ = submit(message, phase: .open) { _ in }
  }

  // enqueue() bypasses the actor. Choose the lane and submit the write
  // under the same lock that reserves the final screen restore.
  private nonisolated func submit(_ message: ControlMessage, phase: Phase,
                                  completion: @escaping @Sendable (NWError?) -> Void) -> Bool {
    guard message.type != .phoneCursor || supportsPhoneCursor else { return false }
    let data = message.serialize()
    return state.withLock { state in
      guard state.phase == phase else { return false }
      lanes[state.next].send(content: data, completion: .contentProcessed(completion))
      state.next = (state.next + 1) % lanes.count
      return true
    }
  }

  public func send(_ message: ControlMessage) async throws {
    try await write(message, phase: .open)
  }

  private func write(_ message: ControlMessage, phase: Phase) async throws {
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
      let accepted = submit(message, phase: phase) { error in
        if let error { cont.resume(throwing: error) } else { cont.resume() }
      }
      if !accepted { cont.resume(throwing: POSIXError(.EPIPE)) }
    }
  }

  /// Bound the final write when the phone has left the network.
  public func sendAndClose(_ message: ControlMessage, timeout: Duration = .seconds(1)) async {
    let reserved = state.withLock { state in
      guard state.phase == .open else { return false }
      state.phase = .finishing
      return true
    }
    guard reserved else { return }
    let deadline = Task {
      do { try await Task.sleep(for: timeout) } catch { return }
      close()
    }
    try? await write(message, phase: .finishing)
    deadline.cancel()
    close()
  }

  public func close() {
    state.withLock { state in
      guard state.phase != .closed else { return }
      state.phase = .closed
      lanes.forEach { $0.cancel() }
    }
  }
}
