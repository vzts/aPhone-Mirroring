import XCTest
import CoreVideo
import Metal
import os
@testable import MirrorEngine

final class MetalFrameRendererTests: XCTestCase {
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
