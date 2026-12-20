import XCTest
import ADBKit
@testable import DeviceDiscovery

@MainActor
final class MobileReconnectTests: XCTestCase {
  func testOfflineThenOnlineAndReconnectAfterDrop() async {
    var ticks = 0, attempts = 0, published = 0
    var active = false
    await MobileReconnect.watch(shouldConnect: { !active }, connect: {
      attempts += 1
      if attempts == 1 { throw TailscaleClient.Failure.network }
    }, publish: {
      active = true
      published += 1
    }, sleep: { delay in
      ticks += 1
      if ticks == 2 { XCTAssertEqual(delay, .seconds(6)) }
      if ticks == 4 { active = false }
      if ticks > 4 { throw CancellationError() }
    })
    XCTAssertEqual(attempts, 3)
    XCTAssertEqual(published, 2)
  }

  func testManualPauseOrLocalConnectionDuringAttempt() async {
    var eligible = true, ticks = 0, attempts = 0
    await MobileReconnect.watch(shouldConnect: { eligible }, connect: {
      attempts += 1
      eligible = false
    }, publish: { XCTFail("Do not take over the phone") }, sleep: { _ in
      ticks += 1
      if ticks > 3 { throw CancellationError() }
    })
    XCTAssertEqual(attempts, 1)
  }

  func testBackoffAndStopOnWrongIdentity() async {
    var delays: [Duration] = []
    await MobileReconnect.watch(shouldConnect: { true }, connect: {
      if delays.count == 4 { throw TailscaleClient.Failure.wrongPhone }
      throw TailscaleClient.Failure.unavailable
    }, publish: { XCTFail() }, sleep: { delay in
      delays.append(delay)
      if delays.count > 4 { throw CancellationError() }
    })
    XCTAssertEqual(delays, [.seconds(2), .seconds(4), .seconds(8), .seconds(16)])
  }
}
