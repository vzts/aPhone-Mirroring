import XCTest
import SharedModels
@testable import ADBKit

final class UnannouncedConnectorTests: XCTestCase {
  /// Records what the connector asked adb to do.
  actor Calls {
    var connected: [String] = []
    var disconnected: [String] = []
    var polls = 0
    func connect(_ s: String) { connected.append(s) }
    func disconnect(_ s: String) { disconnected.append(s) }
    func poll() -> Int { polls += 1; return polls }
  }

  private func connector(
    match: ADBPortFinder.Match?,
    findError: Error? = nil,
    devices: @escaping @Sendable (Int) -> [Device],
    calls: Calls
  ) -> UnannouncedConnector {
    UnannouncedConnector(
      findPort: { _ in
        if let findError { throw findError }
        return match
      },
      connect: { host, port in await calls.connect("\(host):\(port)") },
      disconnect: { host, port in await calls.disconnect("\(host):\(port)") },
      devices: { devices(await calls.poll()) },
      onlineTimeout: .milliseconds(300),
      pollInterval: .milliseconds(20)
    )
  }

  func test_connectsAndWaitsUntilOnline() async throws {
    let calls = Calls()
    let serial = "192.0.2.4:40131"
    let c = connector(match: .init(port: 40131, service: .tls), devices: { poll in
      poll < 3 ? [Device(id: serial, state: .offline)] : [Device(id: serial, state: .online)]
    }, calls: calls)
    let result = try await c.connect(host: "192.0.2.4")
    XCTAssertEqual(result, serial)
    let connected = await calls.connected
    let disconnected = await calls.disconnected
    let polls = await calls.polls
    XCTAssertEqual(connected, [serial])
    XCTAssertEqual(disconnected, [])
    XCTAssertEqual(polls, 3)
  }

  func test_nothingListening() async {
    let calls = Calls()
    let c = connector(match: nil, devices: { _ in [] }, calls: calls)
    await assertThrows(.notListening) { _ = try await c.connect(host: "192.0.2.4") }
    let connected = await calls.connected
    XCTAssertEqual(connected, [])
  }

  func test_unreachableHost() async {
    let c = connector(match: nil, findError: ADBPortFinder.FindError.unreachable, devices: { _ in [] }, calls: Calls())
    await assertThrows(.unreachable) { _ = try await c.connect(host: "192.0.2.4") }
  }

  func test_neverOnline_disconnects() async {
    let calls = Calls()
    let c = connector(match: .init(port: 40131, service: .tls), devices: { _ in
      [Device(id: "192.0.2.4:40131", state: .offline)]
    }, calls: calls)
    await assertThrows(.notListening) { _ = try await c.connect(host: "192.0.2.4") }
    let disconnected = await calls.disconnected
    XCTAssertEqual(disconnected, ["192.0.2.4:40131"])
  }

  func test_unauthorized() async {
    let calls = Calls()
    let c = connector(match: .init(port: 5555, service: .plain), devices: { _ in
      [Device(id: "192.0.2.4:5555", state: .unauthorized)]
    }, calls: calls)
    await assertThrows(.connectUnverified) { _ = try await c.connect(host: "192.0.2.4") }
    let disconnected = await calls.disconnected
    XCTAssertEqual(disconnected, ["192.0.2.4:5555"])
  }

  private func assertThrows(
    _ expected: ADBWirelessClient.WirelessError,
    _ body: () async throws -> Void,
    file: StaticString = #filePath, line: UInt = #line
  ) async {
    do {
      try await body()
      XCTFail("expected \(expected)", file: file, line: line)
    } catch {
      XCTAssertEqual(error as? ADBWirelessClient.WirelessError, expected, file: file, line: line)
    }
  }
}

extension UnannouncedConnectorTests {
  func testAnnouncedAliasCanWinRaceWithDirectConnect() async throws {
    let alias = "mine._adb-tls-connect._tcp"
    let c = connector(match: nil, devices: { poll in
      [Device(id: "other", state: .online), Device(id: alias, state: poll > 1 ? .online : .offline)]
    }, calls: Calls())
    let serial = try await c.connectOnline(host: "phone", port: 1234, announcedSerial: alias)
    XCTAssertEqual(serial, alias)
  }

  func testOtherOnlinePhoneIsNotSuccess() async {
    var c = connector(match: nil, devices: { _ in [Device(id: "other", state: .online)] }, calls: Calls())
    c.onlineTimeout = .zero
    await assertThrows(.notListening) { _ = try await c.connectOnline(host: "phone", port: 1234) }
  }

  func testCancellationDoesNotDisconnectNewConnection() async {
    let calls = Calls()
    let c = connector(match: nil, devices: { _ in [] }, calls: calls)
    let task = Task { try await c.connectOnline(host: "phone", port: 1234) }
    task.cancel()
    do { _ = try await task.value; XCTFail() } catch { XCTAssertTrue(error is CancellationError) }
    let disconnected = await calls.disconnected
    XCTAssertTrue(disconnected.isEmpty)
  }
}

extension UnannouncedConnectorTests {
  func testOnlyCacheExactConnectionService() {
    let services = """
      List of discovered mdns services
      mine   _adb-tls-pairing._tcp   192.0.2.4:37000
      other  _adb-tls-connect._tcp   192.0.2.5:37001
      mine   _adb-tls-connect._tcp   192.0.2.4:99000
      mine   _adb-tls-connect._tcp   192.0.2.4::41000
      mine   _adb-tls-connect._tcp   192.0.2.4:+30000
      mine   _adb-tls-connect._tcp   192.0.2.4:37002
      """
    let found = ADBWirelessClient.address(for: "mine._adb-tls-connect._tcp", in: services)
    XCTAssertEqual(found?.host, "192.0.2.4")
    XCTAssertEqual(found?.port, 37002)
    XCTAssertNil(ADBWirelessClient.address(for: "missing._adb-tls-connect._tcp", in: services))
  }
}
