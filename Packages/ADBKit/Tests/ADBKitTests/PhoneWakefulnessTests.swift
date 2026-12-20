import XCTest
@testable import ADBKit

final class PhoneWakefulnessTests: XCTestCase {
  func testSleepingIncludesGalaxyAlwaysOnDisplay() {
    for state in ["Asleep", "Dozing", "Doze", "DozeSuspend"] {
      XCTAssertEqual(PhoneWakefulness(powerOutput: "  mWakefulness=\(state)\r\nmWakefulness=3"), .sleeping)
    }
  }

  func testInteractiveEvenWithPanelBlanked() {
    XCTAssertEqual(PhoneWakefulness(powerOutput: "mWakefulness=Awake\nDisplay Power: state=OFF"), .interactive)
    XCTAssertEqual(PhoneWakefulness(powerOutput: "mWakefulness=Dreaming"), .interactive)
  }

  func testUnreadableOutputDoesNotImplySleep() {
    for output in ["", "permission denied", "mWakefulness=3", "mWakefulness=Unknown"] {
      XCTAssertNil(PhoneWakefulness(powerOutput: output))
    }
  }
}
