import SharedModels
import XCTest

private func awaitStart(_ event: AsyncStream<Void>) async throws {
  try await withTimeout(.seconds(3)) {
    for await _ in event { return }
    throw CancellationError()
  }
}

final class ProviderRequestsTests: XCTestCase {
  func testCancelledWorkCannotReturnAStaleSuccess() async throws {
    for invalidate in [true, false] {
      let requests = ProviderRequests()
      let (started, sender) = AsyncStream<Void>.makeStream()
      let (responses, replies) = AsyncStream<CocoaError.Code?>.makeStream()
      let work = requests.run {
        sender.yield()
        try? await Task.sleep(for: .seconds(2))
        return 5  // A nonthrowing operation might ignore cancellation.
      } completion: { value, error in
        XCTAssertNil(value)
        replies.yield((error as? CocoaError)?.code)
        replies.finish()
      }
      try await awaitStart(started)
      if invalidate { requests.invalidate() } else { work.cancel() }
      let result = try await withTimeout(.seconds(3)) {
        var codes = [CocoaError.Code?]()
        for await code in responses { codes.append(code) }
        return codes
      }
      XCTAssertEqual(result, [.userCancelled])
      XCTAssertTrue(work.isCancelled)
    }
  }

  func testInvalidatedDomainRejectsNewRequests() {
    let requests = ProviderRequests()
    requests.invalidate()
    let work = requests.run {
      XCTFail("Invalidated domain ran a new operation")
    } completion: { _, error in
      XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
    }
    XCTAssertTrue(work.isCancelled)
  }
}

@MainActor
final class DomainCoordinatorTests: XCTestCase {
  func testPendingAddIsRemovedExactlyOnceWhenPhoneDisappears() async throws {
    let (started, sender) = AsyncStream<Void>.makeStream()
    let (resume, release) = AsyncStream<Void>.makeStream()
    var events = [String]()
    let coordinator = FinderDomainCoordinator { device, adding in
      events.append((adding ? "+" : "-") + device.id)
      if adding {
        sender.yield(())
        try await awaitStart(resume)
      }
    }
    let online = Device(id: "test", state: .online)
    coordinator.reconcile(devices: [online, Device(id: "offline", state: .offline)])
    try await awaitStart(started)
    coordinator.reconcile(devices: [online])
    coordinator.reconcile(devices: [])
    release.yield(())
    await coordinator.stop()
    XCTAssertEqual(events, ["+test", "-test"])
  }
}
