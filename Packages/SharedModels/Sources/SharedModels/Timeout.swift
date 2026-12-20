import Foundation

/// Race a cancellation-aware operation against a deadline. The losing child
/// is cancelled and joined, so it cannot keep using a stream after return.
public func withTimeout<Value: Sendable>(
  _ timeout: Duration,
  error: any Error = POSIXError(.ETIMEDOUT),
  operation: @escaping @Sendable () async throws -> Value
) async throws -> Value {
  try Task.checkCancellation()
  guard timeout > .zero else { throw error }
  return try await withThrowingTaskGroup(of: Value.self) { group in
    group.addTask(operation: operation)
    group.addTask {
      try await Task.sleep(for: timeout)
      throw error
    }
    defer { group.cancelAll() }
    guard let value = try await group.next() else { throw CancellationError() }
    try Task.checkCancellation()
    return value
  }
}
