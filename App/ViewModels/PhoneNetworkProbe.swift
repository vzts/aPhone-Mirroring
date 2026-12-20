import ADBKit

/// A poll, a desktop launch and the mirror restart it triggers can ask for
/// the same route. Share one lookup, expiring it before the next 1 s poll.
@MainActor
final class PhoneNetworkProbe {
  private var serial: String?
  private var inFlight: Task<PhoneNetwork?, Never>?
  private var sampledAt: ContinuousClock.Instant?
  private var last: PhoneNetwork?

  func reset() {
    inFlight?.cancel()
    inFlight = nil
    serial = nil
    sampledAt = nil
    last = nil
  }

  func current(for serial: String, read: @escaping @Sendable () async throws -> PhoneNetwork?) async -> PhoneNetwork? {
    if self.serial != serial {
      reset()
      self.serial = serial
    }
    if let inFlight { return await inFlight.value }
    if let sampledAt, sampledAt.duration(to: .now) < .milliseconds(750) { return last }
    let task = Task<PhoneNetwork?, Never> {
      guard !Task.isCancelled else { return nil }
      let result = try? await read()
      guard !Task.isCancelled else { return nil }
      if let result { last = result }
      sampledAt = .now
      inFlight = nil
      return last
    }
    inFlight = task
    return await task.value
  }
}
