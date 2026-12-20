import XCTest
import ScrcpyClient
@testable import MirrorEngine

final class KeyboardLanguageRelayTests: XCTestCase {
  private let toggle = [ControlMessage.keycode(204, action: .down).serialize(),
                        ControlMessage.keycode(204, action: .up).serialize()]

  func testTwoSetKoreanThenEnglishAndRepeatedNotifications() {
    var relay = KeyboardLanguageRelay(language: "en")
    XCTAssertTrue(relay.update(language: "en-US").isEmpty)
    XCTAssertEqual(relay.update(language: "ko").map { $0.serialize() }, toggle)
    XCTAssertTrue(relay.update(language: "ko_KR").isEmpty)
    XCTAssertEqual(relay.update(language: "en").map { $0.serialize() }, toggle)
  }

  func testFirstKeyBeforeNotificationGetsOneLanguageKeyFirst() {
    var relay = KeyboardLanguageRelay(language: "en")
    let letter = ControlMessage.uhidInput(id: 42, data: Data([0, 0, 10, 0, 0, 0, 0, 0]))
    let stream = relay.update(language: "ko") + [letter] + relay.update(language: "ko")
    XCTAssertEqual(stream.map { $0.serialize() }, toggle + [letter.serialize()])
  }

  func testUnknownSourceAndIndependentMirrors() {
    var a = KeyboardLanguageRelay(language: nil)
    var b = KeyboardLanguageRelay(language: "ja")
    XCTAssertTrue(a.update(language: "fr").isEmpty)
    XCTAssertTrue(a.update(language: nil).isEmpty)
    XCTAssertTrue(a.update(language: "und").isEmpty)
    XCTAssertTrue(a.update(language: "UND-Latn").isEmpty)
    XCTAssertTrue(a.update(language: "fr-CA").isEmpty)
    XCTAssertEqual(a.update(language: "ja").map { $0.serialize() }, toggle)
    XCTAssertTrue(b.update(language: "ja").isEmpty)
  }
}
