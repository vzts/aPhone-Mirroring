import XCTest
@testable import ADBKit

final class CommandRunnerTests: XCTestCase {
  func testDrainsLargeOutputAndErrorBeforeExit() async throws {
    let result = try await CommandRunner.run(URL(fileURLWithPath: "/bin/sh"),
      ["-c", "head -c 300000 /dev/zero; head -c 300000 /dev/zero >&2; exit 7"], timeout: 5)
    XCTAssertEqual(result.status, 7)
    XCTAssertEqual(result.output.utf8.count, 600000)
  }

  func testTimeoutIsNotSuccess() async {
    do {
      _ = try await CommandRunner.run(URL(fileURLWithPath: "/bin/sleep"), ["3"], timeout: 0.05)
      XCTFail("timeout ignored")
    } catch { XCTAssertEqual(error as? POSIXError, POSIXError(.ETIMEDOUT)) }
  }

  func testCancellationInterruptsCommand() async throws {
    let task = Task { try await CommandRunner.run(URL(fileURLWithPath: "/bin/sleep"), ["4"], timeout: 8) }
    try await Task.sleep(for: .milliseconds(60))
    let start = ContinuousClock.now
    task.cancel()
    do {
      _ = try await task.value
      XCTFail("cancelled command completed")
    } catch is CancellationError {
      XCTAssertLessThan(start.duration(to: .now), .seconds(2))
    }
  }

  func testTimeoutStillEndsAChildIgnoringTermination() async {
    let start = ContinuousClock.now
    do {
      _ = try await CommandRunner.run(URL(fileURLWithPath: "/bin/sh"),
        ["-c", "trap '' TERM; exec /bin/sleep 3"], timeout: 0.15)
      XCTFail("Ignored timeout")
    } catch {
      XCTAssertEqual(error as? POSIXError, POSIXError(.ETIMEDOUT))
      XCTAssertLessThan(start.duration(to: .now), .seconds(2))
    }
  }

  func testDoesNotWaitForInheritedOutputPipeAfterClientExit() async throws {
    let start = ContinuousClock.now
    let result = try await CommandRunner.run(URL(fileURLWithPath: "/bin/sh"),
      ["-c", "/bin/sleep 2 & printf done"], timeout: 4)
    XCTAssertEqual(result.status, 0)
    XCTAssertEqual(result.output, "done")
    XCTAssertLessThan(start.duration(to: .now), .seconds(1))
  }
}
