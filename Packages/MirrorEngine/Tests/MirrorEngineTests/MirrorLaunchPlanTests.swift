import XCTest
import ScrcpyClient
import MirrorEngine

final class MirrorLaunchPlanTests: XCTestCase {
  private func remaining(_ plan: inout MirrorLaunchPlan) -> [String] {
    var steps = [String]()
    while let step = plan.next() {
      steps.append((step.videoEncoder ?? step.videoCodec) + (step.audioEnabled ? "+sound" : ""))
    }
    return steps
  }

  func testSilentLaunchDoesNotRetryIdenticalOptions() {
    var options = ScrcpyOptions()
    options.applyLowDataMode()
    var plan = MirrorLaunchPlan(requested: options)
    plan.encoderFailed(sdk: 35)
    plan.encoderFailed(sdk: 35)
    XCTAssertEqual(remaining(&plan), ["h265", "h264", "c2.android.avc.encoder"])
    var silent = MirrorLaunchPlan(requested: ScrcpyOptions(videoCodec: "h264", audioEnabled: false))
    XCTAssertEqual(remaining(&silent), ["h264"])
  }

  func testRememberedCodecIsFirstButFailureStillHasAnAlternative() {
    let old = MirrorLaunchPlan.Video(ScrcpyOptions(videoCodec: "h264"))
    var plan = MirrorLaunchPlan(requested: ScrcpyOptions(), remembered: old)
    XCTAssertEqual(remaining(&plan), ["h264+sound", "h264", "h265+sound", "h265"])
  }

  func testShrunkenStreamKeepsSoundAndCanBeRecovered() throws {
    var plan = MirrorLaunchPlan(requested: ScrcpyOptions())
    let first = try XCTUnwrap(plan.next())
    XCTAssertTrue(plan.retryShrunkenVideo(first))
    XCTAssertFalse(plan.retryShrunkenVideo(first))
    XCTAssertEqual(remaining(&plan), ["h264+sound", "h264", "h265+sound"])
    XCTAssertFalse(plan.retryShrunkenVideo(first))
  }
}
