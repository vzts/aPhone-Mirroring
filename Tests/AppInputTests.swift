import AppKit
import Carbon.HIToolbox
import ScrcpyClient
import XCTest

final class AppInputTests: XCTestCase {
  private func key(_ code: Int, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
    try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
      timestamp: 1, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
      isARepeat: false, keyCode: UInt16(code)))
  }

  @MainActor
  func testHIDRepeatAndDisconnectReleaseEachKeyOnce() throws {
    var messages: [ControlMessage] = []
    let keyboard = UHIDKeyboardManager { messages.append($0) }
    let first = try key(kVK_ANSI_A, flags: [.shift, .command])
    XCTAssertFalse(keyboard.handleKeyDown(with: first))
    keyboard.create()
    keyboard.create()
    XCTAssertTrue(keyboard.handleKeyDown(with: first))
    XCTAssertTrue(keyboard.handleKeyDown(with: first))
    keyboard.destroy()
    keyboard.destroy()
    XCTAssertFalse(keyboard.handleKeyUp(with: first))
    XCTAssertEqual(messages.map(\.type), [.uhidCreate, .uhidInput, .uhidInput, .uhidDestroy])
    XCTAssertEqual(messages[1].payload.suffix(8), Data([2, 0, 4, 0, 0, 0, 0, 0]))
    XCTAssertEqual(messages[2].payload.suffix(8), Data(count: 8))
  }

  func testNavigationAndPrintableKeys() throws {
    let event = try key(kVK_RightArrow, flags: [.shift, .control, .option])
    XCTAssertEqual(MirrorKeyMap.androidKeycode(for: event), 22)
    XCTAssertEqual(MirrorKeyMap.metaState(for: event), 0x1003)
    XCTAssertNil(MirrorKeyMap.androidKeycode(for: try key(kVK_ANSI_A)))
  }

  func testMixedDropSeparatesPackagesWithoutReorderingFiles() {
    let files = ["a.txt", "b.APK", "c.jpg", "d.xApk"].map { URL(fileURLWithPath: "/tmp/" + $0) }
    let drop = MirrorDrop(urls: files)
    XCTAssertEqual(drop.apps, [files[1], files[3]])
    XCTAssertEqual(drop.files, [files[0], files[2]])
  }
}
