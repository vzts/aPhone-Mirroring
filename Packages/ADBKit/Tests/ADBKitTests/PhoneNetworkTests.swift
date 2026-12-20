import XCTest
@testable import ADBKit

final class PhoneNetworkTests: XCTestCase {
  func testGalaxyKeepsLTEAndIMSWhileUsingWiFi() {
    XCTAssertEqual(PhoneNetwork.parse("default 292\n101 CELLULAR\nvpn WIFI|VPN\n290 CELLULAR\n292 WIFI"), .wifi)
  }

  func testTailscaleUnderlyingTransportTakesPrecedence() {
    XCTAssertEqual(PhoneNetwork.parse("default 2\n2 WIFI\nvpn VPN|CELLULAR"), .cellular)
    XCTAssertEqual(PhoneNetwork.parse("default 3\nvpn WIFI|VPN\n3 CELLULAR"), .wifi)
  }

  func testHandoffUsesDefaultNetworkRatherThanFirstAvailable() {
    XCTAssertEqual(PhoneNetwork.parse("vpn WIFI|CELLULAR|VPN\n2 WIFI\n3 CELLULAR\ndefault 3"), .cellular)
    XCTAssertEqual(PhoneNetwork.parse("default 2\n3 CELLULAR\n2 WIFI"), .wifi)
    XCTAssertEqual(PhoneNetwork.parse("default 4\n4 ETHERNET"), .ethernet)
    XCTAssertNil(PhoneNetwork.parse("vpn VPN\n3 CELLULAR"))
    XCTAssertNil(PhoneNetwork.parse("permission denied"))
  }

  func testFallbackRoutesAndTransitions() {
    XCTAssertEqual(PhoneNetwork.parse("dev wlan0\r\n"), .wifi)
    XCTAssertEqual(PhoneNetwork.parse("dev rmnet_data9"), .cellular)
    XCTAssertEqual(PhoneNetwork.parse("dev ccmni0"), .cellular)
    XCTAssertNil(PhoneNetwork.parse("dev tun0"))
    XCTAssertNil(PhoneNetwork.parse(""))
  }
}
