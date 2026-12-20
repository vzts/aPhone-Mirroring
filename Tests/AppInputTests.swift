import AppKit
import Carbon.HIToolbox
import Network
import ScrcpyClient
import XCTest

final class AppInputTests: XCTestCase {
  @MainActor
  func testKeyboardHandoffKeepsTapAndTextInOrder() async {
    let delivered = expectation(description: "Tap and text delivered")
    var sent: [Data] = []
    let queue = MirrorControlQueue {
      sent.append($0.serialize())
      if sent.count == 3 { delivered.fulfill() }
    }
    let change = Task { true }
    queue.waitForKeyboard(change)
    let messages: [ControlMessage] = [
      .touch(action: .down, x: 5, y: 3, screenWidth: 20, screenHeight: 20),
      .touch(action: .up, x: 5, y: 3, screenWidth: 20, screenHeight: 20),
      .setClipboard(text: "쿠팡이츠", paste: true)
    ]
    messages.forEach(queue.enqueue)
    XCTAssertTrue(sent.isEmpty)
    await fulfillment(of: [delivered], timeout: 1)
    XCTAssertEqual(sent, messages.map { $0.serialize() })
    queue.enqueue(.keycode(66, action: .down))
    XCTAssertEqual(sent.count, 4)
  }

  @MainActor
  func testDisconnectedMirrorDropsPendingTap() async {
    var sent = false
    var queue: MirrorControlQueue? = MirrorControlQueue { _ in sent = true }
    let released = { [weak queue] in queue == nil }
    let change = Task { false }
    queue?.waitForKeyboard(change)
    queue?.enqueue(.touch(action: .down, x: 5, y: 3, screenWidth: 20, screenHeight: 20))
    queue = nil
    _ = await change.value
    XCTAssertTrue(released())
    XCTAssertFalse(sent)
  }

  // These events stay in-process. Never post to the user's active window.
  private func textEvent(_ text: String, code: Int = kVK_ANSI_A, down: Bool = true,
                         flags: CGEventFlags = [], pid: Int64 = 123) throws -> NSEvent {
    let cg = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: UInt16(code), keyDown: down))
    cg.flags = flags
    cg.setIntegerValueField(.eventSourceUnixProcessID, value: pid)
    cg.keyboardSetUnicodeString(stringLength: text.utf16.count, unicodeString: Array(text.utf16))
    return try XCTUnwrap(NSEvent(cgEvent: cg))
  }

  func testInjectedTextPreservesUnicodeAndExcludesHardwareAndShortcuts() throws {
    let text = "쿠팡이츠 🛵"
    XCTAssertEqual(MirrorKeyMap.injectedText(for: try textEvent(text)), text)
    XCTAssertEqual(MirrorKeyMap.injectedText(for: try textEvent(" ", code: kVK_Space)), " ")
    XCTAssertNil(MirrorKeyMap.injectedText(for: try textEvent("a", pid: 0)))
    XCTAssertNil(MirrorKeyMap.injectedText(for: try textEvent("ㅁ", pid: 0)))
    XCTAssertNil(MirrorKeyMap.injectedText(for: try textEvent("a", flags: .maskCommand)))
    XCTAssertNil(MirrorKeyMap.injectedText(for: try textEvent("a", flags: .maskControl)))
    XCTAssertNil(MirrorKeyMap.injectedText(for: try textEvent("\r", code: kVK_Return)))
    XCTAssertNil(MirrorKeyMap.injectedText(for: try textEvent("\u{f704}", code: kVK_F1)))
    XCTAssertNil(MirrorKeyMap.injectedText(for: try textEvent("쿠", down: false)))
  }

  private func optionEvent(down: Bool) throws -> NSEvent {
    let cg = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: UInt16(kVK_Option), keyDown: down))
    cg.type = .flagsChanged
    cg.flags = down ? .maskAlternate : []
    cg.setIntegerValueField(.eventSourceUnixProcessID, value: 123)
    return try XCTUnwrap(NSEvent(cgEvent: cg))
  }

  @MainActor
  func testLiteralTextBypassesHardwareKeyboard() async throws {
    let ready = expectation(description: "Hardware keyboard created")
    let pasted = expectation(description: "Korean burst pasted")
    let done = expectation(description: "Latin burst pasted before Return")
    let service = try FakeService { socket in
      let peer = TestTransport(socket: socket)
      func expect(_ message: ControlMessage) throws {
        let bytes = message.serialize()
        XCTAssertEqual(try peer.read(bytes.count), bytes)
      }
      do {
        try expect(.uhidCreate(id: 42, descriptor: HIDKeyboard.descriptor))
        ready.fulfill()
        try expect(.setClipboard(text: "쿠팡이츠", paste: true))
        pasted.fulfill()
        try expect(.setClipboard(text: "znvkd", paste: true))
        try expect(.uhidInput(id: 42, data: HIDKeyboard.makeReport(modifiers: 0, keycodes: [0x28])))
        done.fulfill()
      } catch { XCTFail("Input transport failed: \(error)") }
    }
    defer { service.stop() }
    let port = try XCTUnwrap(NWEndpoint.Port(rawValue: UInt16(service.port)))
    let connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
    connection.start(queue: .global())
    defer { connection.cancel() }
    let view = MirrorEventView(layer: CALayer())
    view.bindControl(ControlSocketWriter(connection: connection))
    defer { view.bindControl(nil) }
    await fulfillment(of: [ready], timeout: 2)
    for ch in "쿠팡이츠" {
      view.keyDown(with: try textEvent(String(ch)))
      view.keyUp(with: try textEvent(String(ch), down: false))
    }
    await fulfillment(of: [pasted], timeout: 2)
    for (ch, code) in zip("znvkd", [kVK_ANSI_Z, kVK_ANSI_N, kVK_ANSI_V, kVK_ANSI_K, kVK_ANSI_D]) {
      view.flagsChanged(with: try optionEvent(down: true))
      view.keyDown(with: try textEvent(String(ch), code: code, flags: .maskAlternate))
      view.keyUp(with: try textEvent(String(ch), code: code, down: false, flags: .maskAlternate))
      view.flagsChanged(with: try optionEvent(down: false))
    }
    view.keyDown(with: try key(kVK_Return))
    await fulfillment(of: [done], timeout: 2)
  }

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
