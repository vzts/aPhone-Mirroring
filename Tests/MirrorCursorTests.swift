import ADBKit
import AppKit
import Network
import ScrcpyClient
import XCTest

final class MirrorCursorTests: XCTestCase {
  private let bounds = CGRect(x: 0, y: 0, width: 360, height: 800)
  private let stream = CGSize(width: 576, height: 1280)

  private func panel(_ id: Int = 0) -> MirrorPanel {
    MirrorPanel(DisplayInfo(id: id, width: 1080, height: 2400, state: .on, isInternal: true))
  }

  func testDownscaledSwipeAndRotatedTap() throws {
    let swipe = try XCTUnwrap(AgentGesture(geometry: "1 1 1078 2398 340", panel: panel(),
                                           stream: stream, bounds: bounds))
    XCTAssertEqual(swipe.start, CGPoint(x: 0.5, y: 799.5))
    XCTAssertEqual(swipe.end, CGPoint(x: 359.5, y: 0.5))
    XCTAssertEqual(swipe.duration, 0.34)
    let tap = try XCTUnwrap(AgentGesture(geometry: "2398 1078", panel: panel(),
                                         stream: CGSize(width: 1280, height: 576),
                                         bounds: CGRect(x: 8, y: 4, width: 800, height: 360)))
    XCTAssertEqual(tap.start, CGPoint(x: 807.5, y: 4.5))
    XCTAssertEqual(tap.end, tap.start)
    XCTAssertEqual(tap.duration, 0)
  }

  func testInvalidHintsAndSeparateDisplaysIgnored() {
    for bad in ["", "0", "0 1 2", "0 1 2 3 4 5", "0 1 2 3 -1", "2 -1", "1080 0",
                "0 0 2 2400 300", "1 NaN 2", "99999999 0", "0 0 1 2 999999999"] {
      XCTAssertNil(AgentGesture(geometry: bad, panel: panel(), stream: stream, bounds: bounds), bad)
    }
    XCTAssertNil(AgentGesture(geometry: "0 0", panel: panel(1), stream: stream, bounds: bounds))
    XCTAssertNil(AgentGesture(geometry: "0 0", panel: panel(), stream: .zero, bounds: bounds))
    XCTAssertNil(AgentGesture(geometry: "0 0", panel: panel(), stream: stream, bounds: .zero))
    XCTAssertNotNil(AgentGesture(geometry: "4 6", panel: nil, stream: stream, bounds: bounds))
  }

  @MainActor
  func testPhysicalCursorUsesOneHintOnEntryAndOneOnExit() async throws {
    _ = NSApplication.shared
    for (desktop, supported) in [(false, true), (false, false), (true, true)] {
      let listener = try SocketAcceptor(expected: 1)
      let port = try await listener.start()
      let peer = NWConnection(host: "127.0.0.1", port: try XCTUnwrap(NWEndpoint.Port(rawValue: port)), using: .tcp)
      peer.start(queue: .global())
      defer { peer.cancel() }
      let writer = ControlSocketWriter(connection: try await listener.next(), supportsPhoneCursor: supported)
      let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
      let view = MirrorEventView(layer: CAMetalLayer(), desktop: desktop)
      window.contentView = view
      view.deviceDimensions = stream
      view.useCustomCursor = true
      view.bindControl(writer)
      let event = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: CGPoint(x: 90, y: 600),
                                                 modifierFlags: [], timestamp: 1, windowNumber: window.windowNumber,
                                                 context: nil, eventNumber: 1, clickCount: 0, pressure: 0))
      view.mouseEntered(with: event)
      view.mouseEntered(with: event)
      view.mouseExited(with: event)
      view.mouseExited(with: event)
      view.bindControl(nil)
      await writer.sendAndClose(.resetVideo())
      var messages = Data()
      if !desktop && supported {
        messages += ControlMessage.phoneCursor(.follow, at: CGPoint(x: 0.25, y: 0.25),
                                                reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion).serialize()
        messages += ControlMessage.phoneCursor(.hide).serialize()
      }
      messages += ControlMessage.resetVideo().serialize()
      let expected = messages
      let received = expectation(description: "Ordered cursor hints")
      peer.receive(minimumIncompleteLength: expected.count, maximumLength: expected.count) { data, _, _, _ in
        XCTAssertEqual(data, expected)
        received.fulfill()
      }
      await fulfillment(of: [received], timeout: 2)
      await listener.stop()
    }
  }

  @MainActor
  func testMouseAndTrackpadCursorInPhoneAndDesktopWindows() throws {
    _ = NSApplication.shared
    for desktop in [false, true] {
      let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
      let layer = CAMetalLayer()
      let view = MirrorEventView(layer: layer, desktop: desktop)
      window.contentView = view
      view.deviceDimensions = stream
      view.useCustomCursor = true
      // No live connection and no events posted to the user's desktop.
      let connection = NWConnection(host: "127.0.0.1", port: 1, using: .tcp)
      defer { connection.cancel() }
      view.bindControl(ControlSocketWriter(connection: connection))
      func mouse(_ kind: NSEvent.EventType, x: CGFloat, y: CGFloat) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: CGPoint(x: x, y: y), modifierFlags: [],
                                        timestamp: 1, windowNumber: window.windowNumber, context: nil,
                                        eventNumber: 1, clickCount: 1, pressure: 1))
      }
      let move = try mouse(.mouseMoved, x: 125, y: 260)
      view.mouseMoved(with: move)
      window.resetCursorRects()
      let overlay = try XCTUnwrap(layer.sublayers?.last)
      let tip = try XCTUnwrap(overlay.sublayers?.last)
      XCTAssertEqual(tip.position, CGPoint(x: 125, y: 260))
      XCTAssertEqual(tip.opacity, 1)
      XCTAssertNil(tip.animation(forKey: "opacity"))
      view.mouseDown(with: try mouse(.leftMouseDown, x: 140, y: 250))
      view.mouseDragged(with: try mouse(.leftMouseDragged, x: 220, y: 300))
      XCTAssertEqual(tip.position, CGPoint(x: 220, y: 300))
      XCTAssertNil(tip.animation(forKey: "position"))
      view.mouseUp(with: try mouse(.leftMouseUp, x: 220, y: 300))
      view.mouseExited(with: move)
      window.resetCursorRects()
      XCTAssertNil(overlay.superlayer)
      // A wheel event addressed to the old position must not bring the
      // overlay back while the window is inactive or momentum is running.
      let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                       wheel1: 8, wheel2: 0, wheel3: 0))
      wheel.location = CGPoint(x: 125, y: CGDisplayBounds(CGMainDisplayID()).height - 260)
      XCTAssertFalse(window.isKeyWindow)
      for phase: Int64 in [0, 1] {
        wheel.setIntegerValueField(.scrollWheelEventMomentumPhase, value: phase)
        let event = try XCTUnwrap(NSEvent(cgEvent: wheel))
        XCTAssertTrue(view.bounds.contains(view.convert(event.locationInWindow, from: nil)))
        view.scrollWheel(with: event)
        XCTAssertNil(overlay.superlayer)
      }
      view.mouseEntered(with: move)
      XCTAssertNotNil(overlay.superlayer)
      view.useCustomCursor = false
      view.mouseMoved(with: move)
      XCTAssertNil(overlay.superlayer)
      view.useCustomCursor = true
      view.mouseMoved(with: move)
      XCTAssertNotNil(overlay.superlayer)
      NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
      XCTAssertNil(overlay.superlayer)
      view.mouseMoved(with: move)
      view.setFrameSize(CGSize(width: 400, height: 700))
      XCTAssertNil(overlay.superlayer)
      view.mouseMoved(with: move)
      XCTAssertNotNil(overlay.superlayer)
      view.bindControl(nil)
      view.mouseMoved(with: move)
      XCTAssertNil(overlay.superlayer)
    }
  }

  @MainActor
  func testLiveDragAndGestureHandoff() throws {
    let layer = CALayer()
    layer.frame = bounds
    let cursor = MirrorCursor()
    let down = CGPoint(x: 11, y: 50)
    let drag = CGPoint(x: 22, y: 82)
    cursor.follow(on: layer, at: down, press: true, drag: false, reducedMotion: false)
    cursor.follow(on: layer, at: drag, press: false, drag: true, reducedMotion: false)
    XCTAssertTrue(cursor.isFollowing)
    let overlay = try XCTUnwrap(layer.sublayers?.last)
    XCTAssertNotNil(overlay.sublayers?.first?.animation(forKey: "strokeStart"))
    let tip = try XCTUnwrap(overlay.sublayers?.last)
    XCTAssertNotNil(tip.animation(forKey: "transform.scale"))
    cursor.follow(on: layer, at: drag, press: false, drag: true, reducedMotion: true)
    XCTAssertNil(tip.animationKeys())
    XCTAssertNil(overlay.sublayers?.first?.animationKeys())
    XCTAssertNil(overlay.sublayers?[1].animationKeys())
    XCTAssertEqual(tip.opacity, 1)
    cursor.show(on: layer, at: down, reducedMotion: false)
    XCTAssertFalse(cursor.isFollowing)
    XCTAssertNotNil(tip.animation(forKey: "opacity"))
    cursor.follow(on: layer, at: drag, press: true, drag: false, reducedMotion: true)
    XCTAssertTrue(cursor.isFollowing)
    XCTAssertNil(tip.animationKeys())
    XCTAssertEqual(tip.position, drag)
    XCTAssertEqual(tip.opacity, 1)
  }

  @MainActor
  func testHotspotAndReducedMotion() throws {
    let layer = CALayer()
    layer.frame = bounds
    let cursor = MirrorCursor()
    let point = CGPoint(x: 355, y: 4)
    cursor.show(on: layer, at: point, reducedMotion: false)
    let overlay = try XCTUnwrap(layer.sublayers?.last)
    let tip = try XCTUnwrap(overlay.sublayers?.last)
    XCTAssertEqual(tip.position, point)
    let face = try XCTUnwrap(tip.sublayers?.first)
    XCTAssertLessThan(face.affineTransform().a, 0)
    XCTAssertLessThan(face.affineTransform().d, 0)
    XCTAssertNotNil(tip.animation(forKey: "transform.scale"))
    let end = CGPoint(x: 12, y: 760)
    cursor.show(on: layer, at: point, to: end, duration: 0.3, reducedMotion: false)
    XCTAssertEqual(tip.position, end)
    XCTAssertNotNil(tip.animation(forKey: "position"))
    cursor.show(on: layer, at: end, to: point, duration: 0.6, reducedMotion: true)
    XCTAssertEqual(tip.position, point)
    XCTAssertEqual(tip.animationKeys(), ["opacity"])
    XCTAssertEqual(layer.sublayers?.count, 1)
    cursor.hide()
    XCTAssertNil(overlay.superlayer)
    XCTAssertNil(tip.animationKeys())
  }

  /// Exercise the real shell-to-app path with a fake adb and a unique
  /// transport. No mirror window or connection to a phone is required.
  @MainActor
  func testSkillDeliversOnlyToMatchingTransport() async throws {
    let serial = UUID().uuidString
    let arrived = expectation(description: "Visual hint")
    let selected = AgentGestureObserver(serial: serial) { geometry in
      XCTAssertEqual(geometry, "32 64 320 640 290")
      arrived.fulfill()
    }
    let other = AgentGestureObserver(serial: UUID().uuidString) { _ in XCTFail("Wrong device") }
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent(serial)
    let skill = dir.appendingPathComponent("fake skill")
    try fm.createDirectory(at: skill, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    let script = skill.appendingPathComponent("gesture.sh")
    try fm.copyItem(at: source.appendingPathComponent("Agent/aphone-mirroring/gesture.sh"), to: script)
    let adb = dir.appendingPathComponent("adb")
    try "#!/bin/bash\necho \"$*\"\nexit 17\n".write(to: adb, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: adb.path)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/bash")
    process.arguments = [script.path, serial, "swipe", "32", "64", "320", "640", "290"]
    let output = Pipe()
    process.standardOutput = output
    try process.run()
    await fulfillment(of: [arrived], timeout: 4)
    withExtendedLifetime((selected, other)) {}
    process.waitUntilExit()
    XCTAssertEqual(process.terminationStatus, 17)
    XCTAssertEqual(String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                   "-s \(serial) shell input swipe 32 64 320 640 290\n")
  }
}
