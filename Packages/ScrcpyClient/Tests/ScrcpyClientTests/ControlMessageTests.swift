import XCTest
@testable import ScrcpyClient

final class ControlMessageTests: XCTestCase {
  func test_serialize_prefixesTypeByte() {
    let msg = ControlMessage(type: .backOrScreenOn, payload: Data())
    XCTAssertEqual(msg.serialize().first, ControlMessageType.backOrScreenOn.rawValue)
  }

  /// scrcpy 5.0.1 ControlMessage.java: TYPE_RESET_VIDEO = 17, no payload.
  func test_resetVideo_isTypeSeventeenWithoutPayload() {
    XCTAssertEqual(ControlMessage.resetVideo().serialize(), Data([17]))
  }

  /// scrcpy 5.0.1: TYPE_RESIZE_DISPLAY = 21, u16 width, u16 height.
  func test_resizeDisplay_layout() {
    XCTAssertEqual(ControlMessage.resizeDisplay(width: 2880, height: 1800).serialize(),
                   Data([21, 0x0B, 0x40, 0x07, 0x08]))
  }

  /// scrcpy 5.0.1: TYPE_SCAN_FILE = 22, u32 length, UTF-8 path.
  func test_scanFile_layout() {
    XCTAssertEqual(ControlMessage.scanFile(path: "/sdcard/Download").serialize(),
                   Data([22, 0, 0, 0, 16]) + Data("/sdcard/Download".utf8))
  }

  func testStringLimitsDoNotSplitUTF8() {
    let text = String(repeating: "a", count: 299)
    XCTAssertEqual(ControlMessage.text(text + "한").payload, Data([0, 0, 1, 43]) + Data(text.utf8))
    let large = String(repeating: "한", count: 90_000)
    let payload = ControlMessage.setClipboard(text: large, sequence: 1, paste: true).payload
    let length: UInt32 = payload.bigEndian(at: 9)
    XCTAssertEqual(length, 262_128)
    XCTAssertEqual(payload.count, 13 + Int(length))
    XCTAssertNotNil(String(data: payload.dropFirst(13), encoding: .utf8))
    let path = "/sdcard/" + String(repeating: "한", count: 100)
    XCTAssertEqual(String(data: ControlMessage.scanFile(path: path).payload.dropFirst(4), encoding: .utf8), path)
  }

  func testSignedCoordinatesAndKeycode() {
    let msg = ControlMessage.scroll(x: -1, y: -2, screenWidth: 0x0102, screenHeight: 5, hscroll: 1, vscroll: -1)
    XCTAssertEqual(msg.serialize(), Data([3, 255, 255, 255, 255, 255, 255, 255, 254, 1, 2, 0, 5, 8, 0, 248, 0, 0, 0, 0, 0]))
    XCTAssertEqual(ControlMessage.keycode(-1, action: .up).serialize(),
                   Data([0, 1, 255, 255, 255, 255, 0, 0, 0, 0, 0, 0, 0, 0]))
  }
}
