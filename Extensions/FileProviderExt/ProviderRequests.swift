import Foundation
import os

/// FileProvider can invalidate a domain or cancel one Progress at a time.
/// Keep each Objective-C callback in a single-use slot. Only the completing
/// task takes it, and no provider lock is held while calling back into Finder.
final class ProviderRequests: Sendable {
  private let active = OSAllocatedUnfairLock<[UUID: Progress]?>(initialState: [:])

  func invalidate() {
    let outstanding = active.withLock { pending in
      defer { pending = nil }
      return pending
    }
    outstanding?.values.forEach { $0.cancel() }
  }

  @discardableResult
  func run<Value: Sendable>(
    _ operation: @escaping @Sendable () async throws -> Value,
    completion: @escaping (Value?, Error?) -> Void
  ) -> Progress {
    let progress = Progress(totalUnitCount: 1)
    let id = UUID()
    let accepted = active.withLock { pending in
      guard pending != nil else { return false }
      pending?[id] = progress
      return true
    }
    guard accepted else {
      progress.cancel()
      completion(nil, CocoaError(.userCancelled))
      return progress
    }
    let callback = OSAllocatedUnfairLock(uncheckedState: Optional(completion))
    let task = Task {
      let reply = callback.withLockUnchecked { stored in
        defer { stored = nil }
        return stored
      }
      defer {
        active.withLock { $0?[id] = nil }
        progress.completedUnitCount = 1
        progress.cancellationHandler = nil
      }
      do {
        guard !progress.isCancelled else { throw CancellationError() }
        let value = try await operation()
        guard !progress.isCancelled, !Task.isCancelled else { throw CancellationError() }
        reply?(value, nil)
      } catch {
        reply?(nil, Task.isCancelled || progress.isCancelled ? CocoaError(.userCancelled) : error)
      }
    }
    progress.cancellationHandler = { task.cancel() }
    if progress.isCancelled { task.cancel() }
    return progress
  }
}
