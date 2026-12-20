import XCTest
import CoreGraphics
import ScrcpyClient
@testable import MirrorEngine

final class PinchTests: XCTestCase {
  private struct Touch: Equatable { let action: UInt8; let pointer: UInt64; let x: Int32; let y: Int32 }

  private func touches(_ messages: [ControlMessage]) -> [Touch] {
    messages.compactMap { message in
      guard message.type == .injectTouchEvent else { return nil }
      let p = [UInt8](message.payload)
      func be<T: FixedWidthInteger>(_ at: Int, _: T.Type) -> T {
        p[at..<at + MemoryLayout<T>.size].reduce(T(0)) { $0 << 8 | T($1) }
      }
      return Touch(action: p[0], pointer: be(1, UInt64.self), x: Int32(bitPattern: be(9, UInt32.self)),
                   y: Int32(bitPattern: be(13, UInt32.self)))
    }
  }

  private let (a, b) = MirrorPointerInput.pinchPointers
  private let down: UInt8 = 0, up: UInt8 = 1, move: UInt8 = 2

  func test_pinch_putsTwoFingersDownAroundThePointer_spreadsThem_andLifts() {
    var input = MirrorPointerInput(size: CGSize(width: 1080, height: 2400))
    let center = CGPoint(x: 540, y: 1200)
    let began = touches(input.handle(.pinch(at: center, magnification: 0, phase: .began), at: 1))
    XCTAssertEqual(began.map(\.action), [down, down])
    XCTAssertEqual(began.map(\.pointer), [a, b])
    // Symmetric about the pointer.
    XCTAssertEqual(began[0].x + began[1].x, 1080)
    XCTAssertEqual(began[0].y + began[1].y, 2400)
    let startSpan = began[1].x - began[0].x

    let spread = touches(input.handle(.pinch(at: center, magnification: 0.5, phase: .changed), at: 1.1))
    XCTAssertEqual(spread.map(\.action), [move, move])
    XCTAssertGreaterThan(spread[1].x - spread[0].x, startSpan)

    let closed = touches(input.handle(.pinch(at: center, magnification: -0.6, phase: .changed), at: 1.2))
    XCTAssertLessThan(closed[1].x - closed[0].x, spread[1].x - spread[0].x)

    let ended = touches(input.handle(.pinch(at: center, magnification: 0, phase: .ended), at: 1.3))
    XCTAssertEqual(ended.map(\.action), [up, up])
    XCTAssertEqual(Set(ended.map(\.pointer)), [a, b])
  }

  func testFirstPinchDeltaHasAnEffectWithoutBegan() {
    var input = MirrorPointerInput(size: CGSize(width: 1080, height: 2400))
    let center = CGPoint(x: 540, y: 1200)
    let events = touches(input.handle(.pinch(at: center, magnification: 0.25, phase: .changed), at: 1))
    XCTAssertEqual(events.map(\.action), [down, down, move, move])
    XCTAssertLessThan(events[2].x, events[0].x)
  }

  func test_fingersStayOnTheScreenNearAnEdge() {
    var input = MirrorPointerInput(size: CGSize(width: 1080, height: 2400))
    _ = input.handle(.pinch(at: CGPoint(x: 2, y: 2), magnification: 0, phase: .began), at: 1)
    let spread = touches(input.handle(.pinch(at: CGPoint(x: 2, y: 2), magnification: 5, phase: .changed), at: 1.1))
    for touch in spread {
      XCTAssert((0..<1080).contains(touch.x) && (0..<2400).contains(touch.y))
    }
  }

  func test_aDragInProgressKeepsTheGesture() {
    var input = MirrorPointerInput(size: CGSize(width: 1080, height: 2400))
    _ = input.handle(.down(CGPoint(x: 100, y: 100)), at: 1)
    XCTAssertTrue(input.handle(.pinch(at: CGPoint(x: 500, y: 500), magnification: 0, phase: .began), at: 1.1).isEmpty)
  }

  func test_aClickDuringAPinchLiftsBothFingersFirst() {
    var input = MirrorPointerInput(size: CGSize(width: 1080, height: 2400))
    _ = input.handle(.pinch(at: CGPoint(x: 540, y: 1200), magnification: 0, phase: .began), at: 1)
    let click = touches(input.handle(.down(CGPoint(x: 10, y: 10)), at: 1.2))
    XCTAssertEqual(Array(click.prefix(2)).map(\.action), [up, up])
    XCTAssertEqual(Set(click.prefix(2).map(\.pointer)), [a, b])
    XCTAssertEqual(click.last?.action, down)
  }

  func test_hoverAndScrollWaitForThePinch() {
    var input = MirrorPointerInput(size: CGSize(width: 1080, height: 2400), desktop: true)
    _ = input.handle(.pinch(at: CGPoint(x: 540, y: 1200), magnification: 0, phase: .began), at: 1)
    XCTAssertTrue(input.handle(.hover(CGPoint(x: 10, y: 10)), at: 1.1).isEmpty)
    XCTAssertTrue(input.handle(.scroll(at: CGPoint(x: 10, y: 10), delta: CGPoint(x: 0, y: 5), phase: .began,
                                       precise: true, fine: false, scale: 1), at: 1.2).isEmpty)
  }
}
