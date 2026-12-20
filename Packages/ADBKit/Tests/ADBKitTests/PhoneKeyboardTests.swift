import XCTest
@testable import ADBKit

@MainActor
final class PhoneKeyboardTests: XCTestCase {
  @MainActor private final class Phone {
    let defaults = UserDefaults(suiteName: UUID().uuidString)!
    var value = "1"
    var writable = true
    var reads = 0
    var writes: [String] = []
    var serials: Set<String> = ["phone"]
    private(set) var keyboard: PhoneKeyboard!
    init() {
      keyboard = PhoneKeyboard(defaults: defaults) { [unowned self] in await self.run($0, $1) }
    }

    private func run(_ command: String, _ serial: String) async -> String {
      await Task.yield()
      XCTAssertTrue(serials.contains(serial))
      let key = "secure show_ime_with_hard_keyboard"
      if command == "settings get \(key)" { reads += 1; return value + "\n" }
      if !writable { return "Permission denied" }
      switch command {
      case "settings put \(key) 1 >/dev/null && settings get \(key)": value = "1"
      case "settings put \(key) 0 >/dev/null && settings get \(key)": value = "0"
      case "settings delete \(key) >/dev/null && settings get \(key)": value = "null"
      default: XCTFail("Unexpected operation")
      }
      writes.append(value)
      return value + "\n"
    }
  }

  func testTouchYieldsUntilMacInteractionAndPreservesOriginal() async {
    let phone = Phone()
    phone.value = "null"
    let keyboard = phone.keyboard!
    _ = await keyboard.prepareMirror(showKeyboard: false, serial: "phone")
    keyboard.phoneTouched(serial: "phone")
    keyboard.phoneTouched(serial: "phone")
    await keyboard.drain()
    XCTAssertEqual(phone.value, "1")
    XCTAssertEqual(phone.reads, 1, "Touch-down must not wait for another ADB query")
    XCTAssertEqual(phone.defaults.string(forKey: "mirror.originalShowIME.phone"), "null")
    _ = await keyboard.prepareMirror(showKeyboard: false, serial: "phone")
    XCTAssertEqual(phone.value, "1")
    keyboard.macInteraction(serial: "phone")
    keyboard.macInteraction(serial: "phone")
    await keyboard.drain()
    XCTAssertEqual(phone.value, "0")
    keyboard.phoneTouched(serial: "phone")
    keyboard.setVisible(nil, serial: "phone")
    await keyboard.drain()
    XCTAssertEqual(phone.writes, ["0", "1", "0", "1", "null"])
    XCTAssertNil(phone.defaults.string(forKey: "mirror.originalShowIME.phone"))
  }

  func testExplicitShowAndCloseIgnoreLateInput() async {
    let phone = Phone()
    phone.value = "0"
    let keyboard = phone.keyboard!
    keyboard.setVisible(false, serial: "phone")
    keyboard.phoneTouched(serial: "phone")
    keyboard.setVisible(true, serial: "phone")
    keyboard.macInteraction(serial: "phone")
    await keyboard.drain()
    XCTAssertEqual(phone.value, "1")
    keyboard.setVisible(false, serial: "phone")
    keyboard.setVisible(nil, serial: "phone")
    keyboard.phoneTouched(serial: "phone")
    keyboard.macInteraction(serial: "phone")
    await keyboard.drain()
    XCTAssertEqual(phone.value, "0")
    XCTAssertNil(phone.defaults.string(forKey: "mirror.originalShowIME.phone"))
  }

  func testTouchAndMacInputStayOnTheirOwnPhone() async {
    let phone = Phone()
    let keyboard = phone.keyboard!
    _ = await keyboard.setVisible(false, serial: "phone").value
    keyboard.phoneTouched(serial: "other")
    await keyboard.drain()
    XCTAssertEqual(phone.value, "0")
    keyboard.phoneTouched(serial: "phone")
    keyboard.macInteraction(serial: "other")
    await keyboard.drain()
    XCTAssertEqual(phone.value, "1")
  }

  func testToggleRestartAndCloseKeepTheFirstValue() async {
    let phone = Phone()
    for visibility in [false, false, true, false, nil] {
      phone.keyboard.setVisible(visibility, serial: "phone")
    }
    await phone.keyboard.drain()
    XCTAssertEqual(phone.writes, ["0", "1", "0", "1"])
    XCTAssertNil(phone.defaults.string(forKey: "mirror.originalShowIME.phone"))
    XCTAssertFalse(phone.keyboard.hasPendingChanges)
  }

  func testUnsetIsDeletedAndZeroNeedsNoWrite() async {
    for start in ["null", "0"] {
      let phone = Phone()
      phone.value = start
      phone.keyboard.setVisible(false, serial: "phone")
      phone.keyboard.setVisible(nil, serial: "phone")
      await phone.keyboard.drain()
      XCTAssertEqual(phone.writes, start == "null" ? ["0", "null"] : [])
    }
  }

  func testFailedRestoreIsRetriedAfterReconnect() async {
    let phone = Phone()
    _ = await phone.keyboard.setVisible(false, serial: "phone").value
    phone.writable = false
    let success = await phone.keyboard.setVisible(nil, serial: "phone").value
    XCTAssertFalse(success)
    phone.writable = true
    phone.keyboard.setVisible(false, serial: "phone")
    phone.keyboard.setVisible(nil, serial: "phone")
    await phone.keyboard.drain()
    XCTAssertEqual(phone.writes, ["0", "1"])
  }

  func testWirelessReconnectRestoresTheOriginalNotOurOwnValue() async {
    let phone = Phone()
    phone.serials = ["192.0.2.4:40001", "192.0.2.4:40002"]
    phone.keyboard.phoneID = { _ in "phone-id" }
    _ = await phone.keyboard.setVisible(false, serial: "192.0.2.4:40001").value
    // Wi-Fi dropped before the mirror could restore; the phone returns on a new port.
    phone.keyboard.setVisible(false, serial: "192.0.2.4:40002")
    phone.keyboard.setVisible(nil, serial: "192.0.2.4:40002")
    await phone.keyboard.drain()
    XCTAssertEqual(phone.writes, ["0", "1"])
    XCTAssertNil(phone.defaults.string(forKey: "mirror.originalShowIME.phone-id"))
  }

  func testValueSavedUnderTheSerialIsStillRestored() async {
    let phone = Phone()
    phone.value = "0"
    phone.defaults.set("1", forKey: "mirror.originalShowIME.phone")
    phone.keyboard.phoneID = { _ in "phone-id" }
    _ = await phone.keyboard.setVisible(nil, serial: "phone").value
    XCTAssertEqual(phone.writes, ["1"])
    XCTAssertNil(phone.defaults.string(forKey: "mirror.originalShowIME.phone"))
  }

  func testCloseRetainsIdentityAfterMonitorRemovesTransport() async {
    let phone = Phone()
    phone.keyboard.phoneID = { _ in "stable-id" }
    _ = await phone.keyboard.setVisible(false, serial: "phone").value
    phone.keyboard.phoneID = { _ in nil }
    _ = await phone.keyboard.setVisible(nil, serial: "phone").value
    XCTAssertEqual(phone.writes, ["0", "1"])
    XCTAssertNil(phone.defaults.string(forKey: "mirror.originalShowIME.stable-id"))
  }

  func testAnAddressReusedByAnotherPhoneCannotReceiveTheOldSettings() async {
    let phone = Phone()
    let serial = "192.0.2.4:40001"
    phone.serials = [serial]
    phone.keyboard.phoneID = { _ in "first" }
    phone.defaults.set("0", forKey: "mirror.originalShowIME." + serial)
    XCTAssertFalse(phone.keyboard.hasSavedSettings(serial: serial))
    _ = await phone.keyboard.setVisible(false, serial: serial).value
    phone.keyboard.phoneID = { _ in "second" }
    let restored = await phone.keyboard.setVisible(nil, serial: serial).value
    XCTAssertFalse(restored)
    XCTAssertEqual(phone.writes, ["0"])
    XCTAssertFalse(phone.keyboard.hasSavedSettings(serial: serial))
    phone.keyboard.phoneID = { _ in "first" }
    XCTAssertTrue(phone.keyboard.hasSavedSettings(serial: serial))
    _ = await phone.keyboard.setVisible(nil, serial: serial).value
    XCTAssertEqual(phone.writes, ["0", "1"])
  }

  func testFailedHideRetriesOnceOnMacInputAndRestores() async {
    let phone = Phone()
    let keyboard = phone.keyboard!
    phone.writable = false
    let applied = await keyboard.prepareMirror(showKeyboard: false, serial: "phone")
    XCTAssertFalse(applied)
    XCTAssertEqual(phone.value, "1")
    phone.writable = true
    XCTAssertNotNil(keyboard.macInteraction(serial: "phone"))
    XCTAssertNotNil(keyboard.macInteraction(serial: "phone"))
    await keyboard.drain()
    XCTAssertNil(keyboard.macInteraction(serial: "phone"))
    XCTAssertEqual(phone.reads, 2)
    XCTAssertEqual(phone.writes, ["0"])
    _ = await keyboard.setVisible(nil, serial: "phone").value
    XCTAssertEqual(phone.writes, ["0", "1"])
    XCTAssertNil(keyboard.macInteraction(serial: "phone"))
  }

  func testFailedHideDoesNotOverrideExplicitShow() async {
    let phone = Phone()
    let keyboard = phone.keyboard!
    phone.writable = false
    _ = await keyboard.prepareMirror(showKeyboard: false, serial: "phone")
    phone.writable = true
    _ = await keyboard.setVisible(true, serial: "phone").value
    XCTAssertNil(keyboard.macInteraction(serial: "phone"))
    XCTAssertEqual(phone.value, "1")
    XCTAssertTrue(phone.writes.isEmpty)
  }

  func testInvalidReadDoesNotChangeSettings() async {
    let phone = Phone()
    phone.value = "unknown"
    let success = await phone.keyboard.setVisible(false, serial: "phone").value
    XCTAssertFalse(success)
    XCTAssertTrue(phone.writes.isEmpty)
  }
}
