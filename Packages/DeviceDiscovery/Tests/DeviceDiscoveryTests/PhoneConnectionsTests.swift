import XCTest
import SharedModels
@testable import DeviceDiscovery

final class PhoneConnectionsTests: XCTestCase {
  // One phone seen three ways, plus an unrelated phone.
  let mdns = Device(id: "adb-TESTDEVICE-demo._adb-tls-connect._tcp", transport: .wifi, state: .online)
  let ip = Device(id: "192.0.2.10:5555", transport: .wifi, state: .online)
  let usb = Device(id: "TESTDEVICE", transport: .usb, state: .online)
  let other = Device(id: "emulator-5554", transport: .usb, state: .online)
  private var keys: [String: String] {
    [mdns.id: "phone", ip.id: "phone", usb.id: "phone", other.id: "emulator"]
  }

  private func collapse(_ devices: [Device], current: [String: String] = [:], preferred: Set<String> = []) -> [String] {
    PhoneConnections.collapse(devices, phoneKey: { self.keys[$0] }, current: current,
                              preferred: { preferred.contains($0) }).devices.map(\.id)
  }

  func test_onePhoneTwoConnections_listedOnce() {
    XCTAssertEqual(collapse([mdns, ip, other]), [mdns.id, other.id])
  }

  func test_keepsTheMirroredConnectionWhenACableIsPluggedIn() {
    // A mirrored serial is trusted; the new cable may be too.
    XCTAssertEqual(collapse([mdns, usb], current: ["phone": mdns.id], preferred: [mdns.id]), [mdns.id])
    XCTAssertEqual(collapse([mdns, usb], current: ["phone": mdns.id], preferred: [mdns.id, usb.id]), [mdns.id])
  }

  func test_untrustedCableYieldsToTrustedWiFi() {
    // Listed over USB (never mirrored that way), then wireless debugging returns.
    XCTAssertEqual(collapse([usb, mdns], current: ["phone": usb.id], preferred: [mdns.id]), [mdns.id])
  }

  func test_newPhonePrefersTrustedThenUSB() {
    XCTAssertEqual(collapse([mdns, usb]), [usb.id])
    XCTAssertEqual(collapse([mdns, usb], preferred: [mdns.id]), [mdns.id])
  }

  func test_fallsBackWhenThePublishedConnectionGoesAway() {
    var gone = mdns; gone.state = .offline
    XCTAssertEqual(collapse([gone, usb], current: ["phone": mdns.id]), [usb.id])
  }

  func test_unknownPhoneIsLeftAlone() {
    XCTAssertEqual(
      PhoneConnections.collapse([mdns, ip], phoneKey: { _ in nil }, current: [:], preferred: { _ in false }).devices.map(\.id),
      [mdns.id, ip.id])
  }

  func testLocalRouteForDisablingTCPPrefersSamePhoneOnUSB() {
    func local(_ devices: [Device]) -> String? {
      PhoneConnections.localSerial(devices, excluding: ip.id, androidID: "phone", phoneKey: { self.keys[$0] })
    }
    XCTAssertEqual(local([other, ip, mdns, usb]), usb.id)
    var offline = usb
    offline.state = .offline
    XCTAssertEqual(local([other, ip, mdns, offline]), mdns.id)
    XCTAssertNil(local([other, ip, offline]))
  }

  func testOnlyVerifiedMobileRouteReplacesWifi() {
    let mobile = Device(id: "100.64.0.10:61234", transport: .wifi, state: .online)
    func select(_ verified: Bool, key: String = "phone", online: Bool = true) -> [String] {
      PhoneConnections.mobileCandidates(
        online ? [mdns, mobile, other] : [mdns, other],
        serial: mobile.id, androidID: "phone", verified: verified,
        phoneKey: { $0 == mobile.id ? key : self.keys[$0] }).map(\.id)
    }
    XCTAssertEqual(select(false), [mdns.id, other.id])
    XCTAssertEqual(select(true, key: "different"), [mdns.id, other.id])
    XCTAssertEqual(select(true), [mobile.id, other.id])
    XCTAssertEqual(select(true, online: false), [mdns.id, other.id])
  }
}
