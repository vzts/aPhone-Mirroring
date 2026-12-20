import XCTest
@testable import ScrcpyClient

final class ScrcpyOptionsTests: XCTestCase {
  func test_serverArgs_default() {
    let args = ScrcpyOptions().serverArgs(scid: "abc12345")
    XCTAssertTrue(args.contains("scid=abc12345"))
    XCTAssertTrue(args.contains("video_bit_rate=4000000"))
    XCTAssertTrue(args.contains("max_fps=60"))
    XCTAssertFalse(args.contains(where: { $0.hasPrefix("video_lanes=") }))
    XCTAssertTrue(args.contains("video_codec=h265"))
    XCTAssertTrue(args.contains("audio=true"))
    XCTAssertTrue(args.contains("control=true"))
    XCTAssertTrue(args.contains("phone_cursor=true"))
    XCTAssertFalse(ScrcpyOptions(controlEnabled: false).serverArgs(scid: "abc12345").contains("phone_cursor=true"))
    XCTAssertFalse(args.contains(where: { $0.hasPrefix("max_size=") }))
    XCTAssertFalse(args.contains(where: { $0.hasPrefix("new_display=") }))
    XCTAssertFalse(args.contains(where: { $0.hasPrefix("video_encoder=") }))
  }

  func testWirelessLanesFollowEffectiveFrameRate() {
    var options = ScrcpyOptions()
    options.wirelessVideo = true
    for fps in [0, 30, 60, 90, 120] {
      options.maxFps = fps
      XCTAssertTrue(options.serverArgs(scid: "12345678").contains("video_lanes=4"))
    }
    options.applyLowDataMode()
    XCTAssertFalse(options.serverArgs(scid: "12345678").contains(where: { $0.hasPrefix("video_lanes=") }))
  }

  func test_serverArgs_softwareEncoder() {
    let args = ScrcpyOptions(videoCodec: "h264", videoEncoder: "c2.android.avc.encoder").serverArgs(scid: "abc12345")
    XCTAssertTrue(args.contains("video_codec=h264"))
    XCTAssertTrue(args.contains("video_encoder=c2.android.avc.encoder"))
  }

  func test_serverArgs_fusionFreeform() {
    let opts = ScrcpyOptions(audioEnabled: false, maxSize: 1080, newDisplay: "1920x1080/180")
    let args = opts.serverArgs(scid: "deadbeef")
    XCTAssertTrue(args.contains("audio=false"))
    XCTAssertTrue(args.contains("max_size=1080"))
    XCTAssertTrue(args.contains("new_display=1920x1080/180"))
    XCTAssertFalse(args.contains("phone_cursor=true"))
  }
}

extension ScrcpyOptionsTests {
  func testLowDataModeLimitsPhoneEncoderAndKeepsControl() {
    var options = ScrcpyOptions(displayId: 1)
    options.applyLowDataMode()
    let args = options.serverArgs(scid: "12345678")
    for arg in ["video_bit_rate=96000", "max_fps=10", "max_size=1280", "audio=false",
                "control=true", "display_id=1", "video_codec=h265"] {
      XCTAssertTrue(args.contains(arg), arg)
    }
  }

  func testLowDataModeLimitsUncappedFPS() {
    var options = ScrcpyOptions(maxFps: 0)
    options.applyLowDataMode()
    XCTAssertEqual(options.maxFps, 10)
  }

  func testLowDataModeRespectsLowerLimitsAndCodecFallback() {
    var options = ScrcpyOptions(videoBitRate: 64_000, maxFps: 1, videoCodec: "h264", maxSize: 800)
    options.applyLowDataMode()
    XCTAssertEqual(options.videoBitRate, 64_000)
    XCTAssertEqual(options.maxFps, 1)
    XCTAssertEqual(options.maxSize, 800)
    XCTAssertEqual(options.videoCodec, "h264")
  }

  func test_serverArgs_flexDesktop() {
    let opts = ScrcpyOptions(videoCodec: "h265", audioEnabled: false, newDisplay: "2880x1800/300",
                             flexDisplay: true, displayImePolicy: "local")
    let args = opts.serverArgs(scid: "1")
    XCTAssertTrue(args.contains("new_display=2880x1800/300"))
    XCTAssertTrue(args.contains("flex_display=true"))
    XCTAssertTrue(args.contains("display_ime_policy=local"))
  }

  func test_serverArgs_noFlexByDefault() {
    let args = ScrcpyOptions().serverArgs(scid: "1")
    XCTAssertFalse(args.contains { $0.hasPrefix("flex_display") || $0.hasPrefix("display_ime_policy") })
  }
}
