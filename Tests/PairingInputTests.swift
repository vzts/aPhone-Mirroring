import ADBKit
@testable import DeviceDiscovery
import XCTest

final class PairingInputTests: XCTestCase {
  private func endpoint(_ name: String, port: Int = 50123) -> WirelessEndpoint {
    WirelessEndpoint(id: name, kind: .tlsPairing, serviceName: name, host: "192.0.2.1", port: port)
  }

  func testNeverSelectsAnArbitraryPhoneOrTransfersItsCode() {
    var input = PairingInput()
    let a = endpoint("A"), b = endpoint("B")
    input.update([a, b])
    XCTAssertNil(input.selected)
    input.select(a)
    input.code = "1234"
    input.update([b, a])
    XCTAssertEqual(input.code, "1234")
    input.update([b])
    XCTAssertEqual(input.selected, b)
    XCTAssertEqual(input.code, "")
    input.code = "654"
    input.update([endpoint("B", port: 50124)])
    XCTAssertEqual(input.code, "")
    input.update([])
    XCTAssertNil(input.selected)
  }

  func testDecimalDigitsAndHostValidation() {
    XCTAssertEqual(PairingInput.digits("１２3 ٤56"), "123456")
    XCTAssertEqual(PairingInput.digits("000-234"), "000234")
    XCTAssertEqual(PairingInput.digits("1234567"), "1234567")
    for host in ["", "   ", "-s", "1.2.3.4:123", "a..b", "192.0.2.999", "a b", "foo/bar"] {
      XCTAssertFalse(ADBWirelessClient.validHost(host), host)
    }
    for host in ["192.0.2.1", "my-phone.local.", "my-phone.local"] {
      XCTAssertTrue(ADBWirelessClient.validHost(host), host)
    }
  }
}
