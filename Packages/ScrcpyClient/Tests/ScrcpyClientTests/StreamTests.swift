import Darwin
import Network
import XCTest
@testable import ScrcpyClient

/// A blocking loopback connect completes the handshake before the next
/// client connects, making arrival order deterministic.
private func connect(to port: UInt16, sending bytes: Data = Data()) throws -> Int32 {
  let fd = socket(AF_INET, SOCK_STREAM, 0)
  var address = sockaddr_in()
  address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
  address.sin_family = sa_family_t(AF_INET)
  address.sin_addr.s_addr = inet_addr("127.0.0.1")
  address.sin_port = port.bigEndian
  let result = withUnsafePointer(to: &address) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
      Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
    }
  }
  guard result == 0 else { close(fd); throw POSIXError(.ECONNREFUSED) }
  if !bytes.isEmpty {
    let sent = bytes.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
    XCTAssertEqual(sent, bytes.count)
    shutdown(fd, SHUT_WR)
  }
  return fd
}

final class StreamTests: XCTestCase {
  func testPhoneCursorRequiresNegotiationAndPreservesVideoFraming() async throws {
    let header = Data("Phone".utf8) + Data(count: 59) + Data("h265".utf8)
    let cases: [([UInt8], Bool, Int, Bool)] = [
      ([0x80, 0, 0, 0], false, 1, false),
      ([0x81, 0, 0, 0], false, 1, false),
      ([0x81, 0x41, 0x50, 2], true, 1, false),
      ([0x81, 0x41, 0x51, 9], true, 4, true),
      ([0x80, 0x41, 0x51, 8], false, 4, true)
    ]
    for (flags, cursor, lanes, adaptive) in cases {
      let listener = try SocketAcceptor(expected: 1)
      let port = try await listener.start()
      let peer = try connect(to: port, sending: header + Data(flags + [0, 0, 4, 56, 0, 0, 7, 128]))
      defer { close(peer) }
      let connection = try await listener.next()
      let info = try await ScrcpyServerLauncher.readVideoMetadata(connection, expectedCodec: "h265")
      connection.cancel()
      await listener.stop()
      XCTAssertEqual(info.phoneCursor, cursor)
      XCTAssertEqual(info.lanes, lanes)
      XCTAssertEqual(info.adaptive, adaptive)
    }
  }

  func testWirelessVideoKeepsConfigAndRotationInEncoderOrder() async throws {
    let listener = try SocketAcceptor(expected: 3)
    let port = try await listener.start()
    let header = Data("Phone".utf8) + Data(count: 59) + Data("h265".utf8)
    let session = Data([0x80, 0x41, 0x50, 6, 0, 0, 4, 56, 0, 0, 7, 128])
    let rotate = Data([0x80, 0x41, 0x50, 7, 0, 0, 7, 128, 0, 0, 4, 56])
    func packet(_ flags: UInt8, _ index: UInt8) -> Data {
      Data([flags, 0, 0, 0, 0, 0, 0, index, 0, 0, 0, 1, index])
    }
    let first = try connect(to: port, sending: header + session + packet(0x40, 1) + rotate + packet(0x40, 4))
    defer { close(first) }
    let second = try connect(to: port, sending: packet(0x20, 2) + packet(0x20, 5))
    defer { close(second) }
    let third = try connect(to: port, sending: packet(0, 3) + packet(0, 6))
    defer { close(third) }
    let video = try await listener.next()
    let info = try await ScrcpyServerLauncher.readVideoMetadata(video, expectedCodec: "h265")
    XCTAssertEqual(info.lanes, 3)
    let stream = try await VideoStream(connection: video, additional: [listener.next(), listener.next()])
    for index in UInt8(1)...6 {
      let frame = try await stream.nextFrame()
      XCTAssertEqual(frame.payload, Data([index]))
      XCTAssertEqual(frame.isConfig, index == 1 || index == 4)
      XCTAssertEqual(frame.isKeyframe, index == 2 || index == 5)
    }
    do {
      _ = try await stream.nextFrame()
      XCTFail("Expected end of video")
    } catch {}
    await listener.stop()
  }

  func testWirelessControlPreservesOrderAcrossSynchronousAndAsyncWrites() async throws {
    let listener = try SocketAcceptor(expected: 3)
    let port = try await listener.start()
    let peers = try (0..<3).map { _ in try connect(to: port) }
    defer { for fd in peers { close(fd) } }
    let writer = try await ControlSocketWriter(connection: listener.next(), additional: [listener.next(), listener.next()])
    let messages = (0..<5).map { ControlMessage.keycode(Int32($0), action: .up) } + [.setScreenPowerMode(2)]
    writer.enqueue(messages[0])
    try await writer.send(messages[1])
    writer.enqueue(messages[2])
    try await writer.send(messages[3])
    writer.enqueue(messages[4])
    await writer.sendAndClose(messages[5])
    writer.enqueue(.resetVideo())
    for (index, fd) in peers.enumerated() {
      var timeout = timeval(tv_sec: 2, tv_usec: 0)
      setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
      let expected = messages[index].serialize() + messages[index + 3].serialize()
      var bytes = [UInt8](repeating: 0, count: expected.count + 1)
      let count = recv(fd, &bytes, bytes.count, MSG_WAITALL)
      XCTAssertEqual(count, expected.count)
      XCTAssertEqual(Data(bytes.prefix(max(0, count))), expected)
    }
    await listener.stop()
  }

  func testFinalControlWriteFollowsInputAndRejectsLateWrites() async throws {
    let listener = try SocketAcceptor(expected: 1)
    let port = try await listener.start()
    let fd = try connect(to: port)
    defer { close(fd) }
    var timeout = timeval(tv_sec: 2, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    let writer = ControlSocketWriter(connection: try await listener.next())
    let key = ControlMessage.keycode(3, action: .up)
    let restore = ControlMessage.setScreenPowerMode(2)
    // The stock server would close the control channel on an unknown type.
    writer.enqueue(.phoneCursor(.follow))
    writer.enqueue(key)
    async let repeatedClose: Void = writer.sendAndClose(restore)
    await writer.sendAndClose(restore)
    await repeatedClose
    writer.enqueue(key)
    do {
      try await writer.send(key)
      XCTFail("A closed control channel reported a successful write")
    } catch {
      XCTAssertEqual(error as? POSIXError, POSIXError(.EPIPE))
    }
    let expected = key.serialize() + restore.serialize()
    var bytes = [UInt8](repeating: 0, count: expected.count + 1)
    let count = recv(fd, &bytes, bytes.count, MSG_WAITALL)
    XCTAssertEqual(count, expected.count)
    XCTAssertEqual(Data(bytes.prefix(max(0, count))), expected)
    await listener.stop()
  }

  func testOrderAndSessionMetadata() async throws {
    let listener = try SocketAcceptor(expected: 3)
    let port = try await listener.start()
    XCTAssertNotEqual(port, 0)
    let video = try connect(to: port, sending: Data([
      0x80, 0, 0, 1, 0, 0, 4, 56, 0, 0, 7, 128,
      0x20, 0, 0, 0, 0, 0, 0, 42, 0, 0, 0, 3, 1, 2, 3,
    ]))
    defer { close(video) }
    let audio = try connect(to: port, sending: Data([
      0, 97, 97, 99,
      0x40, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2, 7, 8,
    ]))
    defer { close(audio) }
    let control = try connect(to: port, sending: Data([0, 0, 0, 0, 2, 104, 105]))
    defer { close(control) }
    let reader = VideoStream(connection: try await listener.next())
    let sound = AudioStream(connection: try await listener.next())
    let messages = DeviceMessageReader(connection: try await listener.next())
    let frame = try await reader.nextFrame()
    XCTAssertTrue(frame.isKeyframe)
    XCTAssertEqual(frame.pts, 42)
    XCTAssertEqual(frame.payload, Data([1, 2, 3]))
    let codec = try await sound.readCodecHeader()
    XCTAssertEqual(codec, .aac)
    let config = try await sound.nextFrame()
    XCTAssertTrue(config.isConfig)
    XCTAssertEqual(config.payload, Data([7, 8]))
    var iterator = messages.messages().makeAsyncIterator()
    guard case .clipboard(let text) = await iterator.next() else { return XCTFail("Missing clipboard") }
    XCTAssertEqual(text, "hi")
    await messages.close()
    await sound.close()
    await reader.close()
    await listener.stop()
  }

  func testCompletedWaitCannotTimeOutNextSocket() async throws {
    let listener = try SocketAcceptor(expected: 2)
    let port = try await listener.start()
    async let first = listener.next(timeout: 0.25)
    try await Task.sleep(for: .milliseconds(30))
    let fd = try connect(to: port)
    defer { close(fd) }
    let one = try await first
    defer { one.cancel() }
    async let second = listener.next(timeout: 2)
    try await Task.sleep(for: .milliseconds(350))
    let fd2 = try connect(to: port)
    defer { close(fd2) }
    let two = try await second
    two.cancel()
    await listener.stop()
  }

  func testCancellingOneWaitDoesNotCancelAnother() async throws {
    let listener = try SocketAcceptor(expected: 2)
    let port = try await listener.start()
    let first = Task { try await listener.next(timeout: 2) }
    let second = Task { try await listener.next(timeout: 2) }
    try await Task.sleep(for: .milliseconds(30))
    first.cancel()
    do {
      _ = try await first.value
      XCTFail("Expected cancellation")
    } catch is CancellationError {}
    let fd = try connect(to: port)
    defer { close(fd) }
    let connection = try await second.value
    connection.cancel()
    await listener.stop()
  }

  func testOversizedFrameRejectedBeforeBodyRead() async throws {
    let listener = try SocketAcceptor(expected: 1)
    let port = try await listener.start()
    let fd = try connect(to: port, sending: Data(count: 8) + Data(repeating: 255, count: 4))
    defer { close(fd) }
    let video = VideoStream(connection: try await listener.next())
    do {
      _ = try await video.nextFrame()
      XCTFail("Expected invalid length")
    } catch { XCTAssertTrue(error.localizedDescription.contains("oversized")) }
    await video.close()
    await listener.stop()
  }

  func testBindFailureFailsStartAndStoppedListenerCannotWait() async throws {
    let existing = try SocketAcceptor(expected: 1)
    let port = try await existing.start()
    let duplicate = try SocketAcceptor(port: port, expected: 1)
    do {
      _ = try await duplicate.start()
      XCTFail("Duplicate bind reported success")
    } catch {}
    await existing.stop()
    do {
      _ = try await existing.next(timeout: 0.5)
      XCTFail("Expected stopped acceptor")
    } catch { XCTAssertTrue(error.localizedDescription.contains("stopped")) }
    await duplicate.stop()
  }

  func testVideoHandshakeChecksCodecAndSession() async throws {
    let header = Data("Phone".utf8) + Data(count: 59) + Data("h265".utf8)
    let session = Data([0x80, 0, 0, 0, 0, 0, 4, 56, 0, 0, 7, 128])
    let invalidLanes = Data([0x80, 0x41, 0x50, 10]) + session.suffix(8)
    for (codec, packet, accepted) in [("h265", session, true), ("h264", session, false), ("h265", Data(count: 12), false),
                                      ("h265", invalidLanes, false)] {
      let listener = try SocketAcceptor(expected: 1)
      let port = try await listener.start()
      let fd = try connect(to: port, sending: header + packet)
      defer { close(fd) }
      let conn = try await listener.next()
      do {
        let info = try await ScrcpyServerLauncher.readVideoMetadata(conn, expectedCodec: codec)
        conn.cancel()
        XCTAssertTrue(accepted)
        XCTAssertEqual(info.lanes, 1)
        XCTAssertEqual(info.deviceName, "Phone")
        XCTAssertEqual(info.width, 1080)
        XCTAssertEqual(info.height, 1920)
      } catch { XCTAssertFalse(accepted, "\(error)") }
      await listener.stop()
    }
  }

  func testSilentHandshakeTimesOut() async throws {
    let listener = try SocketAcceptor(expected: 1)
    let port = try await listener.start()
    let fd = try connect(to: port)
    defer { close(fd) }
    let conn = try await listener.next()
    do {
      _ = try await ScrcpyServerLauncher.readVideoMetadata(conn, expectedCodec: "h264", timeout: .milliseconds(60))
      XCTFail("Unexpected handshake")
    } catch { XCTAssertTrue(error.localizedDescription.contains("timeout")) }
    await listener.stop()
  }

  func testVirtualDisplayUsesOwnServerLine() {
    XCTAssertEqual(ScrcpyServerLauncher.displayID(in: ["[server] INFO: New display: 1920x1080/180 (id=12)"]), 12)
    XCTAssertNil(ScrcpyServerLauncher.displayID(in: ["New display: 1920x1080/180 (id=0)", "unrelated (id=4)"]))
  }
}

extension StreamTests {
  func testAdaptiveLaneFeedbackWaitsForConfirmation() {
    var policy = VideoLanePolicy()
    func frame(_ index: Int, _ count: Int, noisy: Bool = false) -> Int? {
      let pts = UInt64(index) * 16_667
      let arrival = Double(pts) / 1e6 + (noisy && index % 2 == 1 ? 0.012 : 0)
      return policy.observe(pts: pts, arrival: arrival, active: count)
    }
    for i in 0..<180 { XCTAssertNil(frame(i, 3)) }
    XCTAssertEqual(frame(180, 3), 2)
    for i in 181...250 { XCTAssertNil(frame(i, 3, noisy: true)) }
    XCTAssertNil(frame(251, 2))
    for i in 252..<311 { XCTAssertNil(frame(i, 2, noisy: true)) }
    XCTAssertEqual(frame(311, 2, noisy: true), 3)
    XCTAssertNil(frame(312, 3))
    for i in 313..<372 { XCTAssertNil(frame(i, 3, noisy: true)) }
    XCTAssertEqual(frame(372, 3, noisy: true), 4)
    for i in 373...530 { XCTAssertNil(frame(i, 4, noisy: true)) }
  }

  func testAdaptiveCountCanChangeAcrossRotation() async throws {
    let listener = try SocketAcceptor(expected: 4)
    let port = try await listener.start()
    let header = Data("Phone".utf8) + Data(count: 59) + Data("h265".utf8)
    let session = Data([0x80, 0x41, 0x51, 8, 0, 0, 4, 56, 0, 0, 7, 128])
    func packet(_ count: UInt8, _ index: UInt8) -> Data {
      Data([0, 0, 0, 0, 0, 0, 0, index, (count - 1) << 6, 0, 0, 1, index])
    }
    // Actual sockets in order 0, 1, 2, 3, 0, 1, 0. The session marker
    // preceding packet 3 must not consume a lane or reset the cursor.
    let data = [header + session + packet(3, 0) + packet(2, 4) + packet(3, 6),
                packet(3, 1) + packet(2, 5), packet(4, 2), session + packet(4, 3)]
    let peers = try data.map { try connect(to: port, sending: $0) }
    defer { for fd in peers { close(fd) } }
    let video = try await listener.next()
    let info = try await ScrcpyServerLauncher.readVideoMetadata(video, expectedCodec: "h265")
    XCTAssertTrue(info.adaptive)
    XCTAssertEqual(info.lanes, 4)
    let changed = expectation(description: "encoder reconfigured")
    let extra = try await [listener.next(), listener.next(), listener.next()]
    let stream = VideoStream(connection: video, additional: extra, adaptive: true) { changed.fulfill() }
    for i in 0...6 {
      let f = try await stream.nextFrame()
      XCTAssertEqual(f.payload, Data([UInt8(i)]))
      XCTAssertEqual(f.activeLanes, [3,3,4,4,2,2,3][i])
    }
    await fulfillment(of: [changed], timeout: 1)
    await stream.close()
    await listener.stop()
  }
}
