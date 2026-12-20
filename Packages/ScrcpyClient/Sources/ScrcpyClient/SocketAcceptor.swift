import Foundation
import Network
import SharedModels

/// The reverse tunnel opens video, optional audio and control connections
/// in that order, followed by any additional wireless streams. Socket
/// readiness is asynchronous and may arrive out of order.
public actor SocketAcceptor {
  public private(set) var port: NWEndpoint.Port
  private let expected: Int
  private var listener: NWListener?
  private var startup: CheckedContinuation<UInt16, Error>?
  private var pending: [NWConnection] = []
  private var waiters: [Waiter] = []
  private var abortReason: String?
  private var arrivals: AsyncStream<NWConnection>.Continuation?
  private var accepted = 0

  private struct Waiter {
    let id: UUID
    let continuation: CheckedContinuation<NWConnection, Error>
    let timer: Task<Void, Never>
  }

  public init(port: UInt16 = 0, expected: Int) throws {
    guard expected > 0, let requested = NWEndpoint.Port(rawValue: port) else {
      throw DroidMirroringError.scrcpyProtocol("invalid listener configuration")
    }
    self.port = requested
    self.expected = expected
  }

  /// Let the OS choose a free port and wait for the bind before installing
  /// the reverse tunnel. A bind failure should fail the launch immediately.
  public func start() async throws -> UInt16 {
    try Task.checkCancellation()
    guard listener == nil, abortReason == nil else {
      throw DroidMirroringError.scrcpyProtocol("acceptor already started or stopped")
    }
    let params: NWParameters = .tcp
    (params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)?.noDelay = true
    params.requiredInterfaceType = .loopback
    let listener = try NWListener(using: params, on: port)
    self.listener = listener
    listener.newConnectionLimit = expected
    let (stream, arrivals) = AsyncStream<NWConnection>.makeStream(bufferingPolicy: .bufferingOldest(expected))
    self.arrivals = arrivals
    listener.newConnectionHandler = { connection in
      if case .enqueued = arrivals.yield(connection) { return }
      connection.cancel()
    }
    // A single consumer preserves delivery order across actor hops.
    Task { [weak self] in
      for await connection in stream {
        guard let self else { connection.cancel(); continue }
        await self.accept(connection)
      }
    }
    listener.stateUpdateHandler = { [weak self] state in
      Task { await self?.listenerChanged(state) }
    }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { cont in
        startup = cont
        listener.start(queue: DispatchQueue(label: "io.github.vzts.aphonemirroring.accept"))
      }
    } onCancel: {
      Task { await self.stop() }
    }
  }

  private func listenerChanged(_ state: NWListener.State) {
    switch state {
    case .ready:
      guard let bound = listener?.port else { return }
      port = bound
      startup?.resume(returning: bound.rawValue)
      startup = nil
    case .failed(let error), .waiting(let error):
      abort("listener failed: \(error.localizedDescription)")
    case .cancelled:
      abort("acceptor stopped")
    default: break
    }
  }

  public func stop() {
    abort("acceptor stopped")
    pending.forEach { $0.cancel() }
    pending.removeAll()
  }

  /// Fail current and future waits, but preserve sockets already delivered.
  public func abort(_ reason: String) {
    guard abortReason == nil else { return }
    abortReason = reason
    listener?.cancel()
    listener = nil
    arrivals?.finish()
    arrivals = nil
    let error = DroidMirroringError.scrcpyProtocol(reason)
    startup?.resume(throwing: error)
    startup = nil
    for waiter in waiters {
      waiter.timer.cancel()
      waiter.continuation.resume(throwing: error)
    }
    waiters.removeAll()
  }

  public func next(timeout: TimeInterval = 10) async throws -> NWConnection {
    try Task.checkCancellation()
    if !pending.isEmpty { return pending.removeFirst() }
    if let abortReason { throw DroidMirroringError.scrcpyProtocol(abortReason) }
    guard listener != nil, timeout.isFinite, timeout > 0, accepted + waiters.count < expected else {
      throw DroidMirroringError.scrcpyProtocol("no more sockets expected or invalid timeout")
    }
    let id = UUID()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { cont in
        let timer = Task { [weak self] in
          do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
          await self?.failWaiter(id, error: DroidMirroringError.scrcpyProtocol("timeout waiting for scrcpy socket"))
        }
        waiters.append(Waiter(id: id, continuation: cont, timer: timer))
      }
    } onCancel: {
      Task { await self.failWaiter(id, error: CancellationError()) }
    }
  }

  private func accept(_ connection: NWConnection) {
    guard abortReason == nil, accepted < expected else { connection.cancel(); return }
    accepted += 1
    connection.start(queue: .global(qos: .userInitiated))
    if waiters.isEmpty {
      pending.append(connection)
    } else {
      let waiter = waiters.removeFirst()
      waiter.timer.cancel()
      waiter.continuation.resume(returning: connection)
    }
    if accepted == expected {
      // The queued sockets still belong to next(). Only retire the listener.
      abort("all expected sockets received")
    }
  }

  private func failWaiter(_ id: UUID, error: Error) {
    guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
    let waiter = waiters.remove(at: index)
    waiter.timer.cancel()
    waiter.continuation.resume(throwing: error)
  }
}
