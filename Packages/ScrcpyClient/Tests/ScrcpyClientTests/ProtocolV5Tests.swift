import XCTest
@testable import ScrcpyClient

/// scrcpy 4.0+ wire-format details the client depends on.
final class ProtocolV5Tests: XCTestCase {
  func test_mediaPacketFlags_sitBelowTheSessionBit() {
    XCTAssertEqual(VideoFrame.sessionFlag, 1 << 63)
    XCTAssertEqual(VideoFrame.configFlag, 1 << 62)
    XCTAssertEqual(VideoFrame.keyFrameFlag, 1 << 61)
    XCTAssertEqual(VideoFrame.ptsMask & VideoFrame.keyFrameFlag, 0)
    XCTAssertEqual(AudioFrame.configFlag, VideoFrame.configFlag)
    XCTAssertEqual(AudioFrame.keyFrameFlag, VideoFrame.keyFrameFlag)
    XCTAssertEqual(AudioFrame.ptsMask, VideoFrame.ptsMask)
  }

  func test_scroll_isEncodedOverPlusMinus16() {
    // The server multiplies the decoded [-1, 1] value by 16.
    XCTAssertEqual(ControlMessage.scrollFixedPoint(16), Int16.max)
    XCTAssertEqual(ControlMessage.scrollFixedPoint(-16), Int16.min)
    XCTAssertEqual(ControlMessage.scrollFixedPoint(1), 2048)
    XCTAssertEqual(ControlMessage.scrollFixedPoint(100), Int16.max)
  }

  func test_fineWheelAndKeyboardTeardown() {
    XCTAssertEqual(ControlMessage.scrollFixedPoint(-1.0 / 64), -32)
    XCTAssertEqual(ControlMessage.scrollFixedPoint(0.0003), 1)
    XCTAssertEqual(ControlMessage.uhidDestroy(id: 0x012a).serialize(), Data([14, 1, 42]))
  }

  func testFingerClockFitsTheOriginalTouchPacketAndWrapsAt32Bits() {
    let event = ControlMessage.finger(action: .move, x: 5, y: 6, screenWidth: 10, screenHeight: 20,
                                      timestamp: (Double(UInt32.max) + 10) / 1000)
    XCTAssertEqual(event.serialize(), Data([
      2, 2, 255, 255, 255, 255, 255, 255, 255, 252, // touch, MOVE, timed finger -4
      0, 0, 0, 5, 0, 0, 0, 6, 0, 10, 0, 20, 255, 255,
      0, 0, 0, 9, 0, 0, 0, 1,
    ]))
  }

  func test_serverVersion_matchesBundledJar() {
    XCTAssertEqual(ScrcpyServerVersion.current, "5.0.1")
  }
}
