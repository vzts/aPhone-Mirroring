import XCTest
import FileProvider
@testable import SharedModels

final class FileProviderConfigTests: XCTestCase {
  func testOnlyChildrenOfUserStorageCanBeModified() {
    for path in ["/sdcard", "/storage", "/storage/0123-4567"] {
      XCTAssertTrue(DeviceRoot.allows(path))
      XCTAssertFalse(DeviceRoot.allows(path, mutation: true))
    }
    for path in ["/sdcard/Pictures/꽃.jpg", "/sdcard/That's it", "/storage/023b-CDEF/DCIM/a.mp4"] {
      XCTAssertTrue(DeviceRoot.allows(path, mutation: true))
    }
  }

  func testRejectsTraversalAndNonStoragePaths() {
    for path in ["", "/", "/sdcard2", "sdcard/x", "/sdcard//a", "/sdcard/", "/sdcard/../system",
                 "/sdcard/./x", "/sdcard/a\0b", "/storage/self/primary", "/storage/emulated/0",
                 "/sdcard/.DS_Store", "/storage/0123-abcd/._test", "/system/bin"] {
      XCTAssertFalse(DeviceRoot.allows(path), path)
    }
  }

  func testDomainIdentifiersMustCarryASerial() {
    let valid = FileProviderConfig.domainIdentifier(forSerial: "10.0.0.1:39400")
    XCTAssertEqual(FileProviderConfig.serial(fromDomain: valid), "10.0.0.1:39400")
    XCTAssertNil(FileProviderConfig.serial(fromDomain: .init(rawValue: "other.device")))
    XCTAssertNil(FileProviderConfig.serial(fromDomain: .init(rawValue: FileProviderConfig.domainPrefix)))
  }
}
