import XCTest
import SharedModels
@testable import DeviceDiscovery

final class GalaxyUSBTests: XCTestCase {
  private let galaxy = Device(id: "phone:40101", manufacturer: "samsung", androidSDK: 36,
                              transport: .wifi, state: .online)
  private let mtp = """
    1
    mtp,conn_gadget
        handler={
          current_functions_applied=true
          screen_unlocked_functions=[
            MTP
            0x400000
          ]
          screen_locked=false
          connected=false
          host_connected=false
        }
    """

  func testOnlyOffersForWirelessFileOrPhotoTransfer() {
    XCTAssertTrue(GalaxyUSB.canOffer(galaxy, status: mtp))
    XCTAssertTrue(GalaxyUSB.canOffer(galaxy, status: mtp.replacingOccurrences(of: "mtp", with: "ptp")
      .replacingOccurrences(of: "MTP", with: "PTP")))
    for (from, to) in [("1\n", "0\n"), ("mtp,conn_gadget", "sec_charging"),
                       ("mtp", "rndis"), ("0x400000", "MIDI"), ("MTP", "PTP"),
                       ("connected=false", "connected=true"), ("host_connected=false", "host_connected=true"),
                       ("screen_locked=false", "screen_locked=true"), ("applied=true", "applied=false"),
                       ("]", ""), ("screen_unlocked_functions", "current_functions")] {
      XCTAssertFalse(GalaxyUSB.canOffer(galaxy, status: mtp.replacingOccurrences(of: from, with: to)), from)
    }
    XCTAssertFalse(GalaxyUSB.canOffer(galaxy, status: ""))
  }

  func testCompleteUnambiguousStatusRequired() {
    XCTAssertTrue(GalaxyUSB.canOffer(galaxy, status: mtp.replacingOccurrences(of: "\n", with: "\r\n")))
    XCTAssertFalse(GalaxyUSB.canOffer(galaxy, status: String(mtp.dropLast())))
    XCTAssertFalse(GalaxyUSB.canOffer(galaxy, status: mtp.replacingOccurrences(of: "}", with: "connected=true\n}")))
  }

  func testOtherDevicesAreLeftAlone() {
    var d = galaxy
    d.manufacturer = "Google"
    XCTAssertFalse(GalaxyUSB.canOffer(d, status: mtp))
    d = galaxy
    d.transport = .usb
    XCTAssertFalse(GalaxyUSB.canOffer(d, status: mtp))
    d = galaxy
    d.state = .offline
    XCTAssertFalse(GalaxyUSB.canOffer(d, status: mtp))
  }
}
