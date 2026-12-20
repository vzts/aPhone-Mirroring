import XCTest
import ScrcpyClient
@testable import MirrorEngine

final class MirrorPointerInputTests: XCTestCase {
  private let size = CGSize(width: 1080, height: 2400)
  private let center = CGPoint(x: 540, y: 1200)
  private let end = CGPoint(x: 540, y: 920)

  private func wheel(_ x: Double, _ y: Double, _ phase: MirrorPointerInput.Phase,
                     origin: CGPoint? = nil, precise: Bool = true, fine: Bool = false,
                     scale: CGFloat = 3) -> MirrorPointerInput.Event {
    .scroll(at: origin ?? center, delta: CGPoint(x: x, y: y), phase: phase,
            precise: precise, fine: fine, scale: scale)
  }

  func testInvalidSizeAndOutOfBoundsPoints() {
    for width in [CGFloat.nan, .infinity, -1, 65536] {
      var input = MirrorPointerInput(size: CGSize(width: width, height: 100))
      XCTAssertTrue(input.handle(.down(.zero), at: 1).isEmpty)
    }
    var input = MirrorPointerInput(size: size)
    let down = input.handle(.down(CGPoint(x: -10, y: CGFloat.infinity)), at: 1)
    XCTAssertEqual(down.first?.touchX, 0)
    XCTAssertEqual(down.first?.touchY, Int32(size.height) - 1)
    XCTAssertEqual(input.handle(.up(CGPoint(x: CGFloat.nan, y: 0)), at: 2).actions, [.up])
  }

  func testClickHasNoSyntheticMotionAndReleasesButtons() {
    var input = MirrorPointerInput(size: size)
    let down = input.handle(.down(center), at: 0)
    XCTAssertEqual(down.actions, [.down])
    XCTAssertEqual(down.first?.payload.last, 1)
    XCTAssertTrue(input.handle(.hover(end), at: 0.01).isEmpty)
    XCTAssertTrue(input.handle(wheel(0, -4, .began), at: 0.02).isEmpty)
    let up = input.handle(.up(center), at: 0.05)
    XCTAssertEqual(up.actions, [.up])
    XCTAssertEqual(up.first?.payload.last, 0)
    XCTAssertNil(input.nextDeadline)
  }

  func testHighRateDragSendsFirstAndLatestPointWithoutReplay() {
    var input = MirrorPointerInput(size: size)
    _ = input.handle(.down(center), at: 0)
    XCTAssertEqual(input.handle(.drag(end), at: 0.001).actions, [.move])
    for i in 1...4 {
      XCTAssertTrue(input.handle(.drag(CGPoint(x: 540, y: 920 - i)), at: 0.001 + Double(i) / 1000).isEmpty)
    }
    let next = input.handle(.timer, at: 0.020)
    XCTAssertEqual(next.actions, [.move])
    XCTAssertEqual(next.first?.touchY, 917)
    XCTAssertTrue(input.handle(.drag(end), at: 0.021).isEmpty)
    let finish = input.handle(.up(end), at: 0.022)
    XCTAssertEqual(finish.actions, [.move, .up])
    XCTAssertEqual(finish.map(\.touchY), [920, 920])
    XCTAssertNil(input.nextDeadline)
    XCTAssertTrue(input.handle(.timer, at: 1).isEmpty)
  }

  func testMissingScrollTimestampUsesTheMonotonicDeliveryClock() {
    var input = MirrorPointerInput(size: size)
    let event = wheel(-20, 0, .began)
    XCTAssertEqual(input.handle(event, at: 1.01, timestamp: 0).last?.integer(at: 23), 1010)
    let next = wheel(-2, 0, .changed)
    XCTAssertEqual(input.handle(next, at: 1.02, timestamp: 0).last?.integer(at: 23), 1020)
  }

  func testDelayedAppKitDeliveryPreservesOriginalDragTimesThroughCoalescing() {
    var input = MirrorPointerInput(size: size)
    let down = input.handle(.down(center), at: 5, timestamp: 4.900)
    XCTAssertEqual(down.first?.integer(at: 23), 4900)
    let move = input.handle(.drag(end), at: 5.001, timestamp: 4.925)
    XCTAssertEqual(move.first?.integer(at: 23), 4925)
    _ = input.handle(.drag(center), at: 5.002, timestamp: 4.955)
    let endPackets = input.handle(.up(center), at: 5.003, timestamp: 4.970)
    XCTAssertEqual(endPackets.map { $0.integer(at: 23) }, [4955, 4970])
  }

  func testFlickEndsAtTheCursorAndStationaryDragSettlesBeforeRelease() {
    for hold in [false, true] {
      var input = MirrorPointerInput(size: size)
      _ = input.handle(.down(center), at: 0)
      let drag = input.handle(.drag(end), at: 0.01)
      XCTAssertEqual(drag.first?.touchY, 921)
      if hold {
        XCTAssertTrue(input.handle(.timer, at: 0.04).isEmpty)
        let rest = input.handle(.timer, at: 0.09)
        XCTAssertEqual(rest.actions, [.move])
        XCTAssertEqual(rest.first?.touchY, 920)
        XCTAssertNil(input.nextDeadline)
      }
      let up = input.handle(.up(end), at: hold ? 0.2 : 0.013)
      XCTAssertEqual(up.actions, [.up])
      XCTAssertEqual(up.first?.touchY, 920)
      XCTAssertNil(input.nextDeadline)
    }
  }

  func testDesktopDragUsesExactCoordinates() {
    var input = MirrorPointerInput(size: size, desktop: true)
    _ = input.handle(.down(center), at: 0)
    XCTAssertEqual(input.handle(.drag(end), at: 0.01).first?.touchY, 920)
    XCTAssertNil(input.nextDeadline)
  }

  func testCancellationRetiresPointerAndSuppressesRemainingDrag() {
    var input = MirrorPointerInput(size: size)
    _ = input.handle(.down(center), at: 0)
    _ = input.handle(.drag(end), at: 0.01)
    _ = input.handle(.drag(center), at: 0.012)
    XCTAssertEqual(input.handle(.cancel, at: 0.013).actions, [.cancel, .up])
    XCTAssertNil(input.nextDeadline)
    XCTAssertTrue(input.handle(.drag(end), at: 0.07).isEmpty)
    XCTAssertTrue(input.handle(.up(end), at: 0.1).isEmpty)
    XCTAssertEqual(input.handle(.down(end), at: 0.11).actions, [.down])
  }

  func testHoverIsCoalescedAndNeverLeaksThroughADown() {
    var input = MirrorPointerInput(size: size)
    XCTAssertEqual(input.handle(.hover(center), at: 0).actions, [.hoverMove])
    XCTAssertTrue(input.handle(.hover(end), at: 0.002).isEmpty)
    XCTAssertEqual(input.handle(.timer, at: 0.02).first?.touchY, 920)
    XCTAssertTrue(input.handle(.hover(end), at: 0.04).isEmpty)
    _ = input.handle(.hover(center), at: 0.05)
    _ = input.handle(.hover(end), at: 0.052)
    XCTAssertEqual(input.handle(.down(center), at: 0.054).actions, [.down])
    XCTAssertNil(input.nextDeadline)
    XCTAssertTrue(input.handle(.timer, at: 0.08).isEmpty)
  }

  func testSlowTrackpadTravelAccumulatesAndOptionRemainsPrecise() {
    for fine in [false, true] {
      var input = MirrorPointerInput(size: size)
      var total = 0.0
      for i in 0..<128 {
        let event = wheel(0, -0.25, i == 0 ? .began : .changed, fine: fine)
        total += input.handle(event, at: Double(i) / 120).units
      }
      XCTAssertEqual(total, fine ? -0.2 : -0.5, accuracy: 1.0 / 128)
    }
  }

  func testVerticalMomentumKeepsAnchorAndDoesNotTurnIntoSwipe() {
    var input = MirrorPointerInput(size: size)
    XCTAssertEqual(input.handle(wheel(0, 16, .began), at: 0).units, 0.25)
    XCTAssertTrue(input.handle(wheel(0, 0, .ended), at: 0.05).isEmpty)
    let coast = input.handle(wheel(20, 8, .momentum, origin: end), at: 0.06)
    XCTAssertEqual(coast.units, 0.125)
    XCTAssertEqual(coast.first?.integer(at: 4), 1200)
    XCTAssertTrue(coast.actions.isEmpty)
    XCTAssertEqual(input.handle(wheel(0, 2, .momentumEnded), at: 0.09).units, 0.03125)
    XCTAssertNil(input.nextDeadline)
  }

  func testDesktopHoverMovesDuringMomentumWithoutStealingTheScrollAnchor() {
    var input = MirrorPointerInput(size: size, desktop: true)
    _ = input.handle(wheel(0, -8, .began), at: 0)
    _ = input.handle(wheel(0, 0, .ended), at: 0.035)
    XCTAssertEqual(input.handle(.hover(end), at: 0.04).actions, [.hoverMove])
    XCTAssertTrue(input.handle(.hover(center), at: 0.042).isEmpty)
    let tail = input.handle(wheel(0, -4, .momentum, origin: end), at: 0.05)
    XCTAssertEqual(tail.first?.integer(at: 4), 1200)
    XCTAssertEqual(input.handle(.timer, at: 0.06).first?.touchY, 1200)
  }

  func testChangingMouseWheelAxisStopsEasingAndReleasesTheFinger() {
    var input = MirrorPointerInput(size: size)
    _ = input.handle(wheel(0, -1, .unphased, precise: false), at: 0)
    let swipe = input.handle(wheel(1, 0, .unphased, precise: false), at: 0.01)
    XCTAssertEqual(swipe.actions, [.down, .move])
    XCTAssertTrue(input.handle(.hover(center), at: 0.015).isEmpty)
    let vertical = input.handle(wheel(0, 1, .unphased, precise: false), at: 0.02)
    XCTAssertEqual(vertical.actions, [.up])
    XCTAssertGreaterThan(vertical.units, 0)
  }

  func testClickStopsMomentumAndWheelAnimationImmediately() {
    for precise in [false, true] {
      var input = MirrorPointerInput(size: size)
      _ = input.handle(wheel(0, -4, .began, precise: precise), at: 0)
      _ = input.handle(.down(end), at: 0.002)
      _ = input.handle(.up(end), at: 0.004)
      XCTAssertTrue(input.handle(wheel(0, -2, .momentum), at: 0.01).isEmpty)
      XCTAssertTrue(input.handle(.timer, at: 0.02).isEmpty)
      XCTAssertNil(input.nextDeadline)
    }
  }

  func testDiscreteWheelEasesAndReversesWithoutOldTail() {
    var input = MirrorPointerInput(size: size)
    let first = input.handle(wheel(0, -1, .unphased, precise: false), at: 0)
    XCTAssertGreaterThan(first.units, -0.5)
    XCTAssertLessThan(first.units, 0)
    _ = input.handle(wheel(0, 1, .unphased, precise: false), at: 0.005)
    var total = 0.0
    for i in 1...16 {
      let tick = input.handle(.timer, at: Double(i) / 80)
      XCTAssertGreaterThanOrEqual(tick.units, 0)
      total += tick.units
    }
    XCTAssertEqual(total, 0.5, accuracy: 0.001)
    XCTAssertNil(input.nextDeadline)
  }

  func testHorizontalWobbleNeverStartsATouch() {
    var input = MirrorPointerInput(size: size)
    XCTAssertTrue(input.handle(wheel(2, 0, .began), at: 0).isEmpty)
    XCTAssertTrue(input.handle(wheel(0, 0, .ended), at: 0.01).isEmpty)
    XCTAssertNil(input.nextDeadline)
  }

  func testSwipeSurvivesPausesReversesAndReleasesOnZeroDelta() {
    var input = MirrorPointerInput(size: size)
    let start = input.handle(wheel(-20, 1, .began), at: 0)
    XCTAssertEqual(start.actions, [.down, .move])
    XCTAssertEqual(start.last?.touchX, 481)
    XCTAssertTrue(input.handle(.timer, at: 0.045).isEmpty)
    XCTAssertEqual(input.handle(wheel(10, 12, .changed), at: 0.05).last?.touchX, 509)
    let end = input.handle(wheel(0, 0, .ended), at: 0.06)
    XCTAssertEqual(end.actions, [.up])
    XCTAssertEqual(end.first?.touchX, 510)
    XCTAssertTrue(input.handle(wheel(15, 8, .momentum), at: 0.07).isEmpty)
    XCTAssertNil(input.nextDeadline)
  }

  func testSwipeBackToOriginCancelsInsteadOfClicking() {
    var input = MirrorPointerInput(size: size)
    _ = input.handle(wheel(-20, 0, .began), at: 0)
    _ = input.handle(wheel(20, 0, .changed), at: 0.03)
    XCTAssertEqual(input.handle(wheel(0, 0, .ended), at: 0.04).actions, [.cancel, .up])
    XCTAssertNil(input.nextDeadline)
  }

  func testEnlargedWindowAccumulatesSubpixelSwipeAndMissingEndTimesOut() {
    var input = MirrorPointerInput(size: size)
    var touches: [ControlMessage] = []
    for i in 0..<60 {
      touches += input.handle(wheel(1, 0, i == 0 ? .began : .changed, scale: 0.5), at: Double(i) / 100)
    }
    XCTAssertEqual(touches.actions.filter { $0 == .down }.count, 1)
    XCTAssertEqual(touches.last?.touchX, 570)
    XCTAssertEqual(input.handle(.timer, at: 1).actions, [.up])
    XCTAssertNil(input.nextDeadline)
  }
}

private extension Array where Element == ControlMessage {
  var actions: [TouchAction] {
    filter { $0.type == .injectTouchEvent }.compactMap { TouchAction(rawValue: $0.payload[0]) }
  }

  var units: Double {
    filter { $0.type == .injectScrollEvent }.reduce(0.0) { sum, event in
      let raw = event.payload.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 14, as: Int16.self) }
      return sum + Double(Int16(bigEndian: raw)) / 2048
    }
  }
}

private extension ControlMessage {
  var touchX: Int32 { integer(at: 9) }
  var touchY: Int32 { integer(at: 13) }
  func integer(at offset: Int) -> Int32 {
    payload.withUnsafeBytes { Int32(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: Int32.self)) }
  }
}
