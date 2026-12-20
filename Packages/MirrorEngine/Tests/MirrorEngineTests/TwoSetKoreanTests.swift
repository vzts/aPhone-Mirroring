import XCTest
@testable import MirrorEngine

final class TwoSetKoreanTests: XCTestCase {
  private func type(_ keys: [UInt16]) -> String {
    var composer = TwoSetKorean()
    let done = keys.compactMap { composer.type(key: $0, shift: false) }.joined()
    return done + composer.marked
  }

  func testSyllablesAndFinalVowel() {
    XCTAssertEqual(type([5,40,1,15,46,3]), "한글")
    XCTAssertEqual(type([5,40,1,15,46,3,2,40,2,40,2,40,40]), "한글아아아ㅏ")
    XCTAssertEqual(type([15,40,1,40,2,40]), "가나아")
    XCTAssertEqual(type([15,4,40,1,13,32,45]), "관져ㅜ")
    XCTAssertEqual(type([15,40,12,17]), "값")
    XCTAssertEqual(type([15,40,12,17,40]), "갑사")
    XCTAssertEqual(type([2,45,38,1]), "원")
  }

  func testBackspaceAndReset() {
    var composer = TwoSetKorean()
    _ = composer.type(key: 15, shift: true)
    _ = composer.type(key: 40, shift: false)
    _ = composer.type(key: 1, shift: false)
    XCTAssertEqual(composer.marked, "깐")
    composer.backspace()
    XCTAssertEqual(composer.marked, "까")
    composer.backspace()
    XCTAssertEqual(composer.marked, "ㄲ")
    composer.reset()
    XCTAssertTrue(composer.isEmpty)
    XCTAssertNil(composer.type(key: 49, shift: false))
    XCTAssertEqual(composer.type(key: 5, shift: false), "")
    XCTAssertEqual(composer.marked, "ㅎ")
  }
}
