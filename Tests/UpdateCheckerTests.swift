import SharedModels
import XCTest
import os

private let newerRelease = AppRelease(tag: "v2.1", notes: "", page: AppRelease.releasePage(for: "v2.1"), download: nil)

@MainActor
final class UpdateCheckerTests: XCTestCase {
  private func preferences() throws -> UserDefaults {
    let suite = "aphone.updates.tests.\(UUID())"
    addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    return try XCTUnwrap(UserDefaults(suiteName: suite))
  }

  func testManualCheckJoinsPendingAutomaticCheckAndAnswersSkippedVersion() async throws {
    let defaults = try preferences()
    defaults.set("2.1.0", forKey: "updates.skippedVersion")
    let count = OSAllocatedUnfairLock(initialState: 0)
    let checker = UpdateChecker(defaults: defaults, current: AppVersion("2")!) { _ in
      count.withLock { $0 += 1 }
      return [newerRelease]
    }
    checker.beginCheck(manual: false)
    await checker.beginCheck(manual: true)?.value
    XCTAssertEqual(count.withLock { $0 }, 1)
    XCTAssertEqual(checker.pending, newerRelease)
    checker.skipThisVersion()
    XCTAssertNil(checker.pending)
    XCTAssertNil(checker.beginCheck(manual: false))
  }

  func testDisabledNoticesDiscardAnInFlightAnswer() async throws {
    let defaults = try preferences()
    let checker = UpdateChecker(defaults: defaults, current: AppVersion("2")!) { _ in [newerRelease] }
    let check = try XCTUnwrap(checker.beginCheck(manual: false))
    checker.setNotify(false)
    await check.value
    XCTAssertNil(checker.pending)
    XCTAssertNil(defaults.object(forKey: "updates.lastCheck"))
    XCTAssertNil(checker.beginCheck(manual: false))
    await checker.beginCheck(manual: true)?.value
    guard case .available(let releases) = checker.state else { return XCTFail("manual result was lost") }
    XCTAssertEqual(releases, [newerRelease])
    XCTAssertNil(checker.pending)
  }

  func testFutureTimestampAndEquivalentSkippedVersion() async throws {
    let defaults = try preferences()
    defaults.set(Date.distantFuture, forKey: "updates.lastCheck")
    defaults.set("2.1.0", forKey: "updates.skippedVersion")
    let checker = UpdateChecker(defaults: defaults, current: AppVersion("2")!) { _ in [newerRelease] }
    let check = try XCTUnwrap(checker.beginCheck(manual: false))
    await check.value
    XCTAssertNil(checker.pending)
    XCTAssertLessThanOrEqual(try XCTUnwrap(defaults.object(forKey: "updates.lastCheck") as? Date), Date())
  }

  func testFailedCheckDoesNotAdvertiseAnOldResult() async throws {
    let defaults = try preferences()
    let success = OSAllocatedUnfairLock(initialState: true)
    let checker = UpdateChecker(defaults: defaults, current: AppVersion("2")!) { _ in
      success.withLock { $0 } ? [newerRelease] : nil
    }
    await checker.beginCheck(manual: true)?.value
    XCTAssertNotNil(checker.pending)
    success.withLock { $0 = false }
    await checker.beginCheck(manual: true)?.value
    XCTAssertNil(checker.pending)
    guard case .failed = checker.state else { return XCTFail("missing failure") }
  }
}
