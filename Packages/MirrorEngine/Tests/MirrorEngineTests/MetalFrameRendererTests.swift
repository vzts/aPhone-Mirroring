import XCTest
import CoreVideo
import Metal
import os
@testable import MirrorEngine

final class MetalFrameRendererTests: XCTestCase {
  func testWirelessPacingBoundsEarlyFramesAndSkipsWaitingAfterStalls() {
    var pacer = WirelessFramePacer()
    XCTAssertEqual(pacer.delay(pts: 100, now: 1), 0)
    XCTAssertEqual(pacer.delay(pts: 100.017, now: 1.002), 0.008, accuracy: 0.00001)
    XCTAssertEqual(pacer.delay(pts: 100.034, now: 1.120), 0)
    XCTAssertEqual(pacer.delay(pts: 100.051, now: 1.121), 0.00425, accuracy: 0.00001)
    XCTAssertEqual(pacer.delay(pts: 101, now: 1.13), 0)
    XCTAssertEqual(pacer.delay(pts: 0, now: 1.14), 0)
    XCTAssertEqual(pacer.delay(pts: .nan, now: 1.15), 0)
    XCTAssertEqual(pacer.delay(pts: 0.2, now: 1.16), 0)
    XCTAssertEqual(pacer.delay(pts: 0.208, now: 1.161), 0.004, accuracy: 0.00001)
  }

  func testBurstKeepsLatestFrameAndDeliversEveryRecorderCallback() throws {
    guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Requires a Metal device") }
    let renderer = try MetalFrameRenderer()
    let count = OSAllocatedUnfairLock(initialState: 0)
    renderer.onFrame = { _, _ in count.withLock { $0 += 1 } }

    func frame(width: Int, height: Int) throws -> CVPixelBuffer {
      var frame: CVPixelBuffer?
      let attrs: [CFString: Any] = [kCVPixelBufferMetalCompatibilityKey: true,
                                    kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
      let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                       attrs as CFDictionary, &frame)
      XCTAssertEqual(status, kCVReturnSuccess)
      return try XCTUnwrap(frame)
    }

    let portrait = try frame(width: 64, height: 128)
    let landscape = try frame(width: 128, height: 64)
    for _ in 0..<120 { renderer.render(pixelBuffer: portrait) }
    renderer.render(pixelBuffer: landscape)
    XCTAssertEqual(count.withLock { $0 }, 121)
    XCTAssertTrue(renderer.lastPixelBuffer === landscape)
    XCTAssertEqual(renderer.lastDimensions, CGSize(width: 128, height: 64))
  }
}

extension MetalFrameRendererTests {
  func testSteadyCadenceDoesNotAccumulateDelay() {
    for fps in [30.0, 60.0, 90.0, 120.0] {
      var pacer = WirelessFramePacer()
      for i in 0..<600 {
        let t = Double(i) / fps
        XCTAssertEqual(pacer.delay(pts: 3600 + t, now: 900 + t), 0, accuracy: 0.000001)
      }
    }
  }

  func testInteractionBudgetExpiresAndStableDeliveryRecovers() {
    var pacer = WirelessFramePacer()
    pacer.interaction(at: 1)
    _ = pacer.delay(pts: 10, now: 1)
    XCTAssertEqual(pacer.delay(pts: 10.017, now: 1.001), 0.002, accuracy: 0.00001)
    _ = pacer.delay(pts: 11, now: 2)
    XCTAssertGreaterThan(pacer.delay(pts: 11.017, now: 2.001), 0.002)
    var last = 0.0
    for index in 2...120 {
      let t = Double(index) * 0.017
      last = pacer.delay(pts: 11 + t, now: 2 + t)
      XCTAssertLessThanOrEqual(last, 0.008001)
    }
    XCTAssertEqual(last, 0, accuracy: 0.00001)
  }

  func testMetricsBoundedWindowAndInvalidSamples() {
    var samples = FrameSamples()
    XCTAssertNil(samples.add(-1))
    XCTAssertNil(samples.add(.nan))
    for _ in 1..<120 { XCTAssertNil(samples.add(0.002)) }
    XCTAssertNotNil(samples.add(0.2))
    XCTAssertNil(samples.add(0.2))
  }
}
