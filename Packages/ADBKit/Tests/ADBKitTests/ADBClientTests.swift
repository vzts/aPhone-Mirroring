import XCTest
@testable import ADBKit
import SharedModels

final class ADBClientTests: XCTestCase {
  func test_parseDeviceLine_usb_online() {
    let line: Substring = "TESTDEVICE       device usb:0-1.2 product:demo model:Test_Phone device:demo transport_id:3"[...]
    let dev = ADBClient.parseDeviceLine(line)
    XCTAssertEqual(dev?.id, "TESTDEVICE")
    XCTAssertEqual(dev?.state, .online)
    XCTAssertEqual(dev?.transport, .usb)
    XCTAssertEqual(dev?.model, "Test Phone")
  }

  func test_parseDeviceLine_wifi() {
    let line: Substring = "192.0.2.42:5555 device product:pixel_8 model:Pixel_8 device:husky transport_id:1"[...]
    let dev = ADBClient.parseDeviceLine(line)
    XCTAssertEqual(dev?.id, "192.0.2.42:5555")
    XCTAssertEqual(dev?.transport, .wifi)
    XCTAssertEqual(dev?.state, .online)
  }

  func test_parseDeviceLine_unauthorized() {
    let line: Substring = "abcd1234 unauthorized usb:0-1"[...]
    XCTAssertEqual(ADBClient.parseDeviceLine(line)?.state, .unauthorized)
  }

  func test_parseDeviceLine_garbage_returnsNil() {
    XCTAssertNil(ADBClient.parseDeviceLine(""[...]))
    XCTAssertNil(ADBClient.parseDeviceLine("singletoken"[...]))
  }

  func testSelectsOnlyOneMatchingOnlineDevice() throws {
    let a = Device(id: "one", state: .online)
    let b = Device(id: "two", state: .online)
    let c = Device(id: "third", state: .unauthorized)
    XCTAssertEqual(try ADBClient.selectDevice([a, c], serial: nil), a)
    XCTAssertEqual(try ADBClient.selectDevice([a, b, c], serial: "two"), b)
    XCTAssertThrowsError(try ADBClient.selectDevice([a, b], serial: nil))
    XCTAssertThrowsError(try ADBClient.selectDevice([a, c], serial: "third"))
    XCTAssertThrowsError(try ADBClient.selectDevice([a], serial: "gone"))
    XCTAssertThrowsError(try ADBClient.selectDevice([], serial: nil))
  }
}
