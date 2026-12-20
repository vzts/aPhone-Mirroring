import XCTest
@testable import ADBKit

final class ADBConnectionTests: XCTestCase {
  func test_frame_hostVersion() {
    let frame = ADBConnection.frame("host:version")
    XCTAssertEqual(String(data: frame, encoding: .ascii), "000chost:version")
  }

  func test_frame_emptyCommand() {
    XCTAssertEqual(String(data: ADBConnection.frame(""), encoding: .ascii), "0000")
  }

  func test_frame_longCommand() {
    let cmd = String(repeating: "a", count: 0x1234)
    let frame = ADBConnection.frame(cmd)
    XCTAssertEqual(String(data: frame.prefix(4), encoding: .ascii), "1234")
    XCTAssertEqual(frame.count, 4 + 0x1234)
  }

  func testLengthIsExactlyFourHexBytes() throws {
    XCTAssertEqual(try ADBConnection.parseLength(Data("aBCd".utf8)), 0xabcd)
    for invalid in ["", "000", "00000", "-001", "+123", "0g00"] {
      XCTAssertThrowsError(try ADBConnection.parseLength(Data(invalid.utf8)))
    }
    XCTAssertEqual(ADBConnection.frame("한").prefix(4), Data("0003".utf8))
  }

  func testBadPortAndOversizedCommandFailWithoutConnecting() async {
    for port in [-1, 0, 65536] {
      do {
        try await ADBConnection(port: port).open()
        XCTFail("invalid port accepted")
      } catch { XCTAssertTrue(error.localizedDescription.contains("port")) }
    }
    do {
      try await ADBConnection().sendCommand(String(repeating: "한", count: 22000))
      XCTFail("command length overflow")
    } catch { XCTAssertTrue(error.localizedDescription.contains("length")) }
  }

  func testFinalBytesAreDeliveredOnceAndEOFPersists() async throws {
    let bytes = Data("last output\r\n".utf8)
    let server = try FakeService { fd in
      do { try TestTransport(socket: fd).write(bytes) }
      catch { XCTFail("Could not deliver final bytes: \(error)") }
    }
    defer { server.stop() }
    let connection = ADBConnection(port: server.port)
    try await connection.open()
    let read = try await connection.readToEOF()
    XCTAssertEqual(read, bytes)
    let eof = try await connection.readAvailable()
    XCTAssertTrue(eof.isEmpty)
    do {
      _ = try await connection.readExact(1)
      XCTFail("A fixed-length read cannot succeed past EOF")
    } catch { XCTAssertTrue(error.localizedDescription.contains("eof")) }
    connection.close()
    connection.close()
    do {
      try await connection.open()
      XCTFail("A closed connection cannot be reopened")
    } catch {}
  }

  func testImmediateCancellationWhileConnectingDoesNotHang() async throws {
    let server = try FakeService { _ in }
    defer { server.stop() }
    for _ in 0..<40 {
      let connection = ADBConnection(port: server.port)
      let task = Task { try await connection.open() }
      await Task.yield()
      task.cancel()
      _ = await task.result
      connection.close()
    }
  }
}
