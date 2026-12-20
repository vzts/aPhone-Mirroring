import XCTest
@testable import ADBKit

final class MacInputTests: XCTestCase {
  @MainActor func testUnicodeFrameAndEditingOrder() async throws {
    let value = "한글かな🐳"
    let packet = try XCTUnwrap(MacInputSession.frame(.mark, value))
    XCTAssertEqual(packet.prefix(3), Data([2, 0, UInt8(value.utf8.count)]))
    XCTAssertEqual(packet.dropFirst(3), Data(value.utf8))
    let edits: [MacInputSession.Edit] = [.finish, .selectAll, .delete]
    XCTAssertEqual(edits.compactMap { MacInputSession.frame($0, "")?.first }, [4,5,6])
    XCTAssertEqual(MacInputSession.frame(.commit, String(repeating: "a", count: 256))?.prefix(3), Data([3,1,0]))
    XCTAssertNil(MacInputSession.frame(.commit, String(repeating: "한", count: 6000)))
  }

  @MainActor func testRestoreAcceptsOnlyAnotherIMEComponent() async {
    XCTAssertTrue(MacInputSession.validIME("com.example.keyboard/.Service"))
    XCTAssertTrue(MacInputSession.validIME("org.example/org.example.Keyboard$Service"))
    for invalid in ["", "null", "component; reboot", "ime/.Keyboard\n", "pkg/a'b", MacInputSession.component] {
      XCTAssertFalse(MacInputSession.validIME(invalid))
    }
  }
}
