import XCTest
@testable import DeviceDiscovery

final class PhonePropertiesTests: XCTestCase {
  func testCRLFAndEmptyProperties() throws {
    let props = try XCTUnwrap(PhoneProperties("36\r\n\r\nmodel\r\nnull\r\nABCDEF0123456789\r\n"))
    XCTAssertEqual(props.sdk, 36)
    XCTAssertEqual(props.manufacturer, "")
    XCTAssertEqual(props.model, "model")
    XCTAssertEqual(props.name, "")
    XCTAssertEqual(props.phoneID, "abcdef0123456789")
  }

  func testMultilineNameCannotReplacePhoneID() throws {
    let props = try XCTUnwrap(PhoneProperties("35\nBrand\nModel\nFirst\nFACE\n123abcd\n"))
    XCTAssertEqual(props.name, "First FACE")
    XCTAssertEqual(props.phoneID, "123abcd")
  }

  func testMissingOrInvalidIdentity() {
    XCTAssertNil(PhoneProperties("35\nBrand\nModel\nabcdef\n"))
    XCTAssertNil(PhoneProperties("error\nBrand\nModel\nName\nabcdef\n"))
    for id in ["", "null", "12345678901234567", "not-hex", "１２"] {
      XCTAssertEqual(PhoneProperties("35\nB\nM\nN\n\(id)\n")?.phoneID, "")
    }
  }
}
