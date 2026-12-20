import XCTest
import CoreGraphics
import SharedModels
@testable import FusionEngine

final class DesktopDisplayTests: XCTestCase {
  /// A 14" MacBook Pro window: screen pixels, and dp a little under a point.
  func test_retinaWindow_usesScreenPixelsAndMacTextSize() {
    let display = DesktopDisplay(points: CGSize(width: 1251, height: 782), backingScale: 2)
    XCTAssertEqual(display.width, 2496)
    XCTAssertEqual(display.height, 1560)
    XCTAssertEqual(display.dpi, 300)
    // 14 sp body text → 14 × 300/160 px → ÷2 → 13.1 pt, the Mac's 13 pt.
    let bodyTextPoints = 14 * CGFloat(display.dpi) / 160 / display.pixelsPerPoint
    XCTAssertEqual(bodyTextPoints, 13.1, accuracy: 0.1)
    XCTAssertEqual(display.newDisplayArgument, "2496x1560/300")
  }

  func test_standardDensityScreen() {
    let display = DesktopDisplay(points: CGSize(width: 1468, height: 918), backingScale: 1)
    XCTAssertEqual(display.width, 1464)
    XCTAssertEqual(display.height, 912)
    XCTAssertEqual(display.dpi, 150)
  }

  /// A 5K screen would ask for more than phone encoders take: fewer pixels,
  /// same interface size.
  func test_largeRetinaWindow_isCappedWithoutChangingInterfaceSize() {
    let display = DesktopDisplay(points: CGSize(width: 1958, height: 1224), backingScale: 2)
    XCTAssertEqual(display.width, 3840)
    XCTAssertEqual(display.height, 2400)
    XCTAssertEqual(display.dpi, 294)
    let dpWide = CGFloat(display.width) / (CGFloat(display.dpi) / 160)
    let uncapped = DesktopDisplay(points: CGSize(width: 1958, height: 1224), backingScale: 2, maxLongSide: 10_000)
    let dpWideUncapped = CGFloat(uncapped.width) / (CGFloat(uncapped.dpi) / 160)
    XCTAssertEqual(dpWide, dpWideUncapped, accuracy: dpWideUncapped * 0.01)
  }

  func test_resize_keepsDensityAndStaysWithinTheCap() {
    let display = DesktopDisplay(points: CGSize(width: 1200, height: 800), backingScale: 2)
    let wider = display.resized(to: CGSize(width: 1500, height: 800))
    XCTAssertEqual(wider.width, 3000)
    XCTAssertEqual(wider.height, 1600)
    let huge = display.resized(to: CGSize(width: 3000, height: 1500))
    XCTAssertEqual(huge.width, 3840)
    XCTAssertEqual(huge.height, 1920)
    XCTAssertEqual(display.resized(to: CGSize(width: 10, height: 10)).width, 320)
  }

  func test_sizesAreMultiplesOfEight() {
    let display = DesktopDisplay(points: CGSize(width: 1001.7, height: 603.3), backingScale: 2)
    XCTAssertEqual(display.width % 8, 0)
    XCTAssertEqual(display.height % 8, 0)
  }

  func test_onlyEncoderAndServerFailuresAreRetried() {
    XCTAssertTrue(FusionLauncher.worthAnotherTry(DroidMirroringError.scrcpyProtocol("encoder")))
    XCTAssertFalse(FusionLauncher.worthAnotherTry(DroidMirroringError.adbProtocol("gone")))
    XCTAssertFalse(FusionLauncher.worthAnotherTry(CancellationError()))
  }

  func test_shrunkStream_isDetected() {
    let requested = FusionLauncher.requestedSize("2472x1552/300")
    XCTAssertEqual(requested?.width, 2472)
    XCTAssertEqual(requested?.height, 1552)
    XCTAssertTrue(FusionLauncher.isShrunk((512, 512), requested: (2472, 1552)))
    XCTAssertFalse(FusionLauncher.isShrunk((2472, 1552), requested: (2472, 1552)))
    // Rotation or rounding is not shrinking.
    XCTAssertFalse(FusionLauncher.isShrunk((1552, 2464), requested: (2472, 1552)))
    XCTAssertNil(FusionLauncher.requestedSize(nil))
    XCTAssertFalse(FusionLauncher.isShrunk((1280, 808), requested: (2472, 1552), maxSize: 1280))
    XCTAssertTrue(FusionLauncher.isShrunk((512, 320), requested: (2472, 1552), maxSize: 1280))
  }

  func test_resize_respectsALowerEncoderLimit() {
    let display = DesktopDisplay(points: CGSize(width: 1344, height: 736), backingScale: 2)
    let fitted = display.resized(to: CGSize(width: 1344, height: 736), maxLongSide: 1952)
    XCTAssertEqual(fitted.width, 1952)
    XCTAssertEqual(fitted.height, 1064)
  }

  func testInvalidDisplaySettingsStayInRange() {
    let display = DesktopDisplay(points: CGSize(width: CGFloat.nan, height: CGFloat.infinity),
                                 backingScale: .infinity, maxLongSide: -1)
    XCTAssertEqual(display.width, 320)
    XCTAssertEqual(display.height, 320)
    XCTAssertGreaterThan(display.dpi, 0)
    for value in ["-1x300", "0x800", "1024xx600", "1024xjunkx600", "600x400/0", "600x400/150/1"] {
      XCTAssertNil(FusionLauncher.requestedSize(value))
    }
  }

  func testPackageAndActivityParsingRequiresAnExactTarget() {
    let output = "package:net.first\r\npackage:net.other\r\npackage:bad name\r\npackage:\r\n"
    XCTAssertEqual(AppCatalog.parse(output).map(\.packageName), ["net.first", "net.other"])
    let activity = "Unknown\r\nnet.first2/.Other\r\n net.first/.Outer$Nested\r\n"
    XCTAssertEqual(FusionLauncher.activity(in: activity, packageName: "net.first"), "net.first/.Outer$Nested")
    XCTAssertNil(FusionLauncher.activity(in: "net.first/.A; echo bad", packageName: "net.first"))
    XCTAssertFalse(FusionLauncher.started("Error type 3"))
    XCTAssertFalse(FusionLauncher.started(""))
    XCTAssertTrue(FusionLauncher.started("Starting: Intent\r\nStatus: ok\r\n"))
  }
}
