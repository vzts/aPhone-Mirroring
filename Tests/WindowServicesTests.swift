import ADBKit
import AppKit
import Network
import Metal
import MirrorEngine
import ScrcpyClient
import XCTest
import os

@MainActor
final class WindowServicesTests: XCTestCase {
  func testClipboardDoesNotPublishPrivateHistoryOrEchoPhoneWrites() async throws {
    let board = NSPasteboard(name: .init("MirroringTests-" + UUID().uuidString))
    defer { board.releaseGlobally() }
    func copy(_ text: String) {
      board.clearContents()
      XCTAssertTrue(board.setString(text, forType: .string))
    }
    let service = try FakeService { socket in
      let peer = TestTransport(socket: socket)
      do {
        let first = ControlMessage.setClipboard(text: "new").serialize()
        XCTAssertEqual(try peer.read(first.count), first)
        try peer.write(Data([0, 0, 0, 0, 5]) + Data("phone".utf8))
        let second = ControlMessage.setClipboard(text: "last").serialize()
        XCTAssertEqual(try peer.read(second.count), second)
        try peer.write(Data([0, 0, 0, 0, 4]) + Data("done".utf8))
        var byte: UInt8 = 0
        XCTAssertEqual(recv(socket, &byte, 1, 0), 0)
      } catch { XCTFail("Clipboard transport failed: \(error)") }
    }
    defer { service.stop() }
    let port = try XCTUnwrap(NWEndpoint.Port(rawValue: UInt16(service.port)))
    let conn = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
    conn.start(queue: .global())
    defer { conn.cancel() }
    let bridge = ClipboardBridge(writer: .init(connection: conn), reader: .init(connection: conn), pasteboard: board)
    defer { bridge.stop() }
    copy("private history")
    bridge.start()
    bridge.poll()
    bridge.enabled = false
    copy("disabled")
    bridge.poll()
    bridge.enabled = true
    bridge.poll()
    copy("new")
    bridge.poll()
    try await waitForClipboard("phone", on: board)
    bridge.poll()
    copy("last")
    bridge.poll()
    try await waitForClipboard("done", on: board)
    bridge.stop()
    copy("after shutdown")
    bridge.poll()
  }

  func testDesktopCopyIsNotRelayedToAnotherPhone() async throws {
    let board = NSPasteboard(name: .init("MirroringTests-" + UUID().uuidString))
    defer { board.releaseGlobally() }
    func connect(_ service: FakeService) throws -> NWConnection {
      let port = try XCTUnwrap(NWEndpoint.Port(rawValue: UInt16(service.port)))
      let connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
      connection.start(queue: .global())
      return connection
    }

    let mirror = try FakeService { socket in
      let peer = TestTransport(socket: socket)
      let local = ControlMessage.setClipboard(text: "local").serialize()
      do {
        XCTAssertEqual(try peer.read(local.count), local)
        try peer.write(Data([0, 0, 0, 0, 2]) + Data("ok".utf8))
      } catch { XCTFail("Mirror failed: \(error)") }
    }
    defer { mirror.stop() }
    let main = try connect(mirror)
    defer { main.cancel() }
    let first = ClipboardBridge(writer: .init(connection: main), reader: .init(connection: main), pasteboard: board)
    first.start()
    defer { first.stop() }

    let desktop = try FakeService { socket in
      let peer = TestTransport(socket: socket)
      do { try peer.write(Data([0, 0, 0, 0, 5]) + Data("other".utf8)) }
      catch { XCTFail("Desktop failed: \(error)") }
      var byte: UInt8 = 0
      XCTAssertEqual(recv(socket, &byte, 1, 0), 0, "Desktop must not send background copies")
    }
    defer { desktop.stop() }
    let secondary = try connect(desktop)
    defer { secondary.cancel() }
    let second = ClipboardBridge(reader: .init(connection: secondary), pasteboard: board)
    second.start()
    defer { second.stop() }
    try await waitForClipboard("other", on: board)
    first.poll()
    board.clearContents()
    XCTAssertTrue(board.setString("local", forType: .string))
    second.poll()
    first.poll()
    try await waitForClipboard("ok", on: board)
  }

  private func waitForClipboard(_ expected: String, on board: NSPasteboard) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while board.string(forType: .string) != expected, .now < deadline {
      try await Task.sleep(for: .milliseconds(5))
    }
    XCTAssertEqual(board.string(forType: .string), expected)
  }

  func testCurrentNetworkIsSharedButNeverReusedAcrossPhones() async {
    let probe = PhoneNetworkProbe()
    let calls = OSAllocatedUnfairLock(initialState: 0)
    let read: @Sendable () async throws -> PhoneNetwork? = {
      calls.withLock { $0 += 1 }
      try await Task.sleep(for: .milliseconds(25))
      return .cellular
    }
    async let first = probe.current(for: "one", read: read)
    async let second = probe.current(for: "one", read: read)
    let results = await [first, second]
    XCTAssertEqual(results, [.cellular, .cellular])
    let fast = await probe.current(for: "one", read: read)
    XCTAssertEqual(fast, .cellular)
    XCTAssertEqual(calls.withLock { $0 }, 1)
    let other = await probe.current(for: "two") { .wifi }
    XCTAssertEqual(other, .wifi)
    probe.reset()
    let unknown = await probe.current(for: "two") { nil }
    XCTAssertNil(unknown)
  }

  func testCaptureBeforeFirstPictureReportsAnError() throws {
    guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Requires a Metal device") }
    let capture = WindowCapture(renderer: try MetalFrameRenderer(), source: "test")
    var replied = false
    capture.takeScreenshot { error in
      replied = true
      XCTAssertEqual(error as? WindowCapture.Failure, .noPicture)
    }
    XCTAssertTrue(replied)
    XCTAssertThrowsError(try capture.toggleRecording { _ in XCTFail("No recording should have started") }) {
      XCTAssertEqual($0 as? WindowCapture.Failure, .noPicture)
    }
    XCTAssertFalse(capture.isRecording)
  }

  func testCaptureNamesStayInsideOnePathComponent() {
    for invalid in ["", "  ", "..", "."] { XCTAssertEqual(CaptureLocation.safeName(invalid), "Android") }
    let long = CaptureLocation.safeName("My/phone:\n" + String(repeating: "폰", count: 300))
    XCTAssertFalse(long.contains("/"))
    XCTAssertFalse(long.contains("\n"))
    XCTAssertFalse(long.contains(":"))
    XCTAssertLessThanOrEqual(long.utf8.count, 120)
    XCTAssertTrue(long.hasSuffix("폰"))
  }
}
