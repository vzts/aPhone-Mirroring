import Foundation
import XCTest
import SharedModels
@testable import ADBKit

final class TailscalePhoneTests: XCTestCase {
  func testCLIModeIsScopedToChildProcess() async throws {
    let key = "TAILSCALE_BE_CLI"
    let original = ProcessInfo.processInfo.environment[key]
    let result = try await CommandRunner.run(URL(fileURLWithPath: "/usr/bin/printenv"),
      [key], timeout: 3, environment: [key: "1"])
    XCTAssertEqual(result.status, 0)
    XCTAssertEqual(result.output.trimmingCharacters(in: .whitespacesAndNewlines), "1")
    XCTAssertEqual(ProcessInfo.processInfo.environment[key], original)
  }

  actor Fixture {
    var usb = true
    var secure = true
    var port = 0
    var id = "a7b8"
    var node = "node1"
    var commands: [[String]] = []
    var connected: String?
    var disconnected = false

    func change(usb: Bool = true, secure: Bool = true, port: Int = 0,
                id: String = "a7b8", node: String = "node1") {
      self.usb = usb
      self.secure = secure
      self.port = port
      self.id = id
      self.node = node
    }

    var services = ""
    func announce(_ text: String) { services = text }

    func run(_ args: [String]) throws -> String {
      if args == ["mdns", "services"] { return services }
      if args[2] == "shell" {
        return """
        \(id)
        \(secure ? 1 : 0)
        \(usb ? 1 : 0)
        \(port == 0 ? "" : String(port))

        12: wlan0 inet 192.0.2.4/24
        44: tun1 inet 100.64.0.10/32 scope global tun1
        """
      }
      commands.append(args)
      if args[2] == "tcpip" {
        port = Int(args[3])!
        return "restarting in TCP mode port: \(port)"
      }
      if args[2] == "usb" {
        port = 0
        return "restarting in USB mode"
      }
      throw TailscaleClient.Failure.unavailable
    }

    func connect(_ ip: String, _ port: Int) { connected = "\(ip):\(port)" }
    func disconnect() { disconnected = true; connected = nil }
    nonisolated func client() -> TailscaleClient {
      let connector = UnannouncedConnector(
        findPort: { _ in XCTFail("Must not scan a VPN address"); return nil },
        connect: { await self.connect($0, $1) },
        disconnect: { _, _ in await self.disconnect() },
        devices: { [Device(id: await self.connected ?? "", state: .online)] })
      return TailscaleClient(connector: connector, run: { try await self.run($0) }, status: { host in
        let peer = TailscaleClient.Status.Node(ID: await self.node, OS: "android", Online: true,
                                               TailscaleIPs: ["100.64.0.10"])
        return .init(BackendState: "Running", Peer: ["key": peer])
      })
    }
  }

  func testSetupReconnectAndStop() async throws {
    let fixture = Fixture()
    let client = fixture.client()
    let phone = try await client.prepare(serial: "usb", androidID: "a7b8", name: "Galaxy")
    XCTAssertEqual(phone.host, "100.64.0.10")
    XCTAssertTrue(TailscalePhone.ports.contains(phone.port))
    try await client.enable(phone, via: "usb")
    try await client.connect(phone)
    let saved = try JSONDecoder().decode(TailscalePhone.self, from: JSONEncoder().encode(phone))
    try await client.connect(saved)
    let address = await fixture.connected
    XCTAssertEqual(address, phone.serial)
    try await client.disable(saved, via: phone.serial)
    let calls = await fixture.commands
    XCTAssertEqual(calls, [["-s", "usb", "tcpip", String(phone.port)], ["-s", phone.serial, "usb"]])
    let disconnected = await fixture.disconnected
    XCTAssertTrue(disconnected)
  }

  func testChecksBeforeOpeningOrChangingPort() async throws {
    let fixture = Fixture()
    let client = fixture.client()
    let phone = try await client.prepare(serial: "usb", androidID: "a7b8", name: "Galaxy")
    await fixture.change(usb: false)
    do { try await client.enable(phone, via: "usb"); XCTFail() } catch TailscaleClient.Failure.usbDebugging {}
    await fixture.change(secure: false)
    do { try await client.enable(phone, via: "usb"); XCTFail() } catch TailscaleClient.Failure.unsafeDevice {}
    await fixture.change(port: 5555)
    do { try await client.enable(phone, via: "usb"); XCTFail() } catch TailscaleClient.Failure.unsafeDevice {}
    try await client.disable(phone, via: "usb")
    await fixture.change(id: "ff")
    do { try await client.enable(phone, via: "usb"); XCTFail() } catch TailscaleClient.Failure.wrongPhone {}
    let calls = await fixture.commands
    XCTAssertTrue(calls.isEmpty)
  }

  func testRejectsChangedNodeAndMismatchedPhone() async throws {
    let fixture = Fixture()
    let client = fixture.client()
    let phone = try await client.prepare(serial: "original", androidID: "a7b8", name: "Galaxy")
    await fixture.change(node: "another")
    do { try await client.connect(phone); XCTFail() } catch TailscaleClient.Failure.wrongPhone {}
    let address = await fixture.connected
    XCTAssertNil(address)
    await fixture.change(port: phone.port, id: "ff")
    do { try await client.connect(phone); XCTFail() } catch TailscaleClient.Failure.wrongPhone {}
    let disconnected = await fixture.disconnected
    XCTAssertTrue(disconnected)
  }

  func testSetupSharesAPortAnotherMacOpened() async throws {
    let fixture = Fixture()
    let client = fixture.client()
    await fixture.change(port: 62512)
    let setup = try await client.prepareSetup(serial: "usb", androidID: "a7b8", name: "Galaxy")
    XCTAssertTrue(setup.shared)
    XCTAssertEqual(setup.phone.port, 62512)
    let opened = try await client.enable(setup.phone, via: "usb")
    XCTAssertFalse(opened)
    try await client.connect(setup.phone)
    let calls = await fixture.commands
    XCTAssertTrue(calls.isEmpty)
    await fixture.change(port: 5555)
    do { _ = try await client.prepareSetup(serial: "usb", androidID: "a7b8", name: "Galaxy"); XCTFail() }
    catch TailscaleClient.Failure.unsafeDevice {}
  }

  func testRestoreReopensOnlyAClosedPort() async throws {
    let fixture = Fixture()
    let client = fixture.client()
    let phone = try await client.prepare(serial: "usb", androidID: "a7b8", name: "Galaxy")
    let reopened = try await client.restore(phone, via: "usb")
    XCTAssertTrue(reopened)
    let again = try await client.restore(phone, via: "usb")
    XCTAssertFalse(again)
    await fixture.change(port: 5555)
    let other = try await client.restore(phone, via: "usb")
    XCTAssertFalse(other)
    await fixture.change(usb: false)
    do { _ = try await client.restore(phone, via: "usb"); XCTFail() } catch TailscaleClient.Failure.usbDebugging {}
    await fixture.change(secure: false)
    do { _ = try await client.restore(phone, via: "usb"); XCTFail() } catch TailscaleClient.Failure.unsafeDevice {}
    await fixture.change(id: "ff")
    do { _ = try await client.restore(phone, via: "usb"); XCTFail() } catch TailscaleClient.Failure.wrongPhone {}
    let calls = await fixture.commands
    XCTAssertEqual(calls, [["-s", "usb", "tcpip", String(phone.port)]])
  }

  func testSameWiFiUsesOnlyTheAnnouncedSavedPort() async throws {
    let fixture = Fixture()
    let client = fixture.client()
    let phone = try await client.prepare(serial: "usb", androidID: "a7b8", name: "Galaxy")
    await fixture.change(port: phone.port)
    await fixture.announce("""
    adb-R3C-abc\t_adb._tcp\t100.64.0.10:\(phone.port)
    adb-R3C-abc\t_adb._tcp\t192.168.0.9:5555
    adb-R3C-abc\t_adb-tls-connect._tcp\t192.168.0.8:\(phone.port)
    adb-R3C-abc\t_adb._tcp\t192.168.0.4:\(phone.port)
    """)
    let serial = try await client.connectLocal(phone)
    XCTAssertEqual(serial, "192.168.0.4:\(phone.port)")
    let address = await fixture.connected
    XCTAssertEqual(address, serial)
    await fixture.change(port: phone.port, id: "ff")
    do { _ = try await client.connectLocal(phone); XCTFail() } catch TailscaleClient.Failure.network {}
    let disconnected = await fixture.disconnected
    XCTAssertTrue(disconnected)
    await fixture.announce("")
    do { _ = try await client.connectLocal(phone); XCTFail() } catch TailscaleClient.Failure.network {}
  }

  func testLocalHostsAcceptOnlyPrivateAddressesOnTheSavedPort() {
    let services = """
    a\t_adb._tcp\t10.0.0.2:62000
    b\t_adb._tcp\t172.20.1.2:62000
    c\t_adb._tcp\t192.168.1.3:62000
    d\t_adb._tcp\t100.64.0.1:62000
    e\t_adb._tcp\t8.8.8.8:62000
    f\t_adb._tcp\t192.168.1.4:62001
    g\t_adb._tcp\t192.168.1.5:62000x
    h\t_adb-tls-connect._tcp\t192.168.1.6:62000
    """
    XCTAssertEqual(TailscaleClient.localHosts(port: 62000, in: services), ["10.0.0.2", "172.20.1.2", "192.168.1.3"])
  }

  func testWindowsNewlinesAndMissingPropertiesPreserveFieldPositions() throws {
    let raw = "A7B8\r\n1\r\n1\r\n\r\n-1\r\n44: tun1 inet 100.64.0.10/32 scope global tun1\r\n"
    let state = try TailscaleClient.PhoneState(raw)
    XCTAssertEqual(state.androidID, "a7b8")
    XCTAssertTrue(state.secure)
    XCTAssertTrue(state.usb)
    XCTAssertEqual(state.port, 0)
    XCTAssertEqual(state.persistentPort, -1)
    XCTAssertEqual(state.addresses, ["100.64.0.10"])
    for port in ["65536", "-100", "1x"] {
      XCTAssertThrowsError(try TailscaleClient.PhoneState("a7b8\n1\n1\n\(port)\n0\n"))
    }
  }

  func testAmbiguousPeerIsNotSelected() throws {
    let peer = TailscaleClient.Status.Node(ID: "first", OS: "android", Online: true, TailscaleIPs: ["100.64.0.1"])
    let status = TailscaleClient.Status(BackendState: "Running", Peer: ["one": peer, "two": peer])
    XCTAssertThrowsError(try status.android(at: "100.64.0.1"))
  }

  func testStatusAndAddressFiltering() throws {
    let json = #"{"BackendState":"Running","Peer":{"key":{"OS":"android","Online":true,"ID":"node","TailscaleIPs":["100.64.0.1","fd7a::1"]}}}"#
    let status = try JSONDecoder().decode(TailscaleClient.Status.self, from: Data(json.utf8))
    XCTAssertEqual(try status.android(at: "100.64.0.1").ID, "node")
    XCTAssertThrowsError(try status.android(at: "100.64.0.2"))
    XCTAssertTrue(TailscalePhone.isTailnetIP("100.127.255.254"))
    for host in ["100.63.255.255", "100.128.0.1", "192.0.2.4", "not-an-address", "fd7a::1"] {
      XCTAssertFalse(TailscalePhone.isTailnetIP(host))
    }
    XCTAssertThrowsError(try TailscaleClient.PhoneState("permission denied"))
  }
}
