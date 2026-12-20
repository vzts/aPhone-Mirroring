import XCTest
import AVFoundation
@testable import MirrorEngine

final class AudioRendererTests: XCTestCase {
  func testOpusKeepsDecodingAfterInitialSilence() throws {
    let renderer = try AudioRenderer(codec: .opus)
    let header = Data("OpusHead".utf8) + Data([1, 2, 56, 1, 128, 187, 0, 0, 0, 0, 0])
    try renderer.feed(packet: header, isConfig: true, pts: .zero)
    // Separate 20 ms packets, followed by a synthetic 440 Hz stereo tone.
    for _ in 0..<3 {
      let silence = try XCTUnwrap(renderer.decodePacket(Data([0xfc, 0xff, 0xfe])))
      XCTAssertGreaterThan(silence.frameLength, 0)
    }
    let tone = try XCTUnwrap(Data(base64Encoded: "fIf84I6jgdsDoNJ3eJxhDkL2XgKIaxyMMEuHoZAWZ5SufQx/mtV39nEkYLnsoZJcfvMVWHxgRgrWsV172qCF6pbiNZVBsH9zc2Pj3RvVJ7leDGciBGgTcoNMysgdo5h1J+qo83IvFtfA8w=="))
    let pcm = try XCTUnwrap(renderer.decodePacket(tone))
    XCTAssertEqual(pcm.frameLength, 960)
    let samples = try XCTUnwrap(pcm.floatChannelData)
    for channel in 0..<2 {
      let data = UnsafeBufferPointer(start: samples[channel], count: Int(pcm.frameLength))
      XCTAssertTrue(data.contains { abs($0) > 0.01 })
    }
  }

  func testRawStereoConsumesEveryFrame() throws {
    let renderer = try AudioRenderer(codec: .raw)
    let frames = 6400
    let samples = Array(repeating: [Int16(16384), Int16(-8192)], count: frames).flatMap { $0 }
    let buffer = try XCTUnwrap(renderer.decodePacket(samples.withUnsafeBytes { Data($0) }))
    XCTAssertEqual(Int(buffer.frameLength), frames)
    let channels = try XCTUnwrap(buffer.floatChannelData)
    for index in [0, frames / 2, frames - 1] {
      XCTAssertEqual(channels[0][index], 0.5, accuracy: 0.0001)
      XCTAssertEqual(channels[1][index], -0.25, accuracy: 0.0001)
    }
    XCTAssertThrowsError(try renderer.decodePacket(Data([1, 2, 3])))
  }

  // MARK: output changes

  private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 3) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if condition() { return true }
      RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }
    return condition()
  }

  private func startedRenderer() throws -> AudioRenderer {
    let renderer = try AudioRenderer(codec: .opus)
    renderer.start()
    guard renderer.isEngineRunning else { throw XCTSkip("no audio output on this Mac") }
    return renderer
  }

  /// AirPods connecting or a sample-rate change stops the engine. Playback
  /// used to stay silent until the mirror was reopened.
  func testPlaybackRestartsWhenTheOutputChanges() throws {
    let renderer = try startedRenderer()
    defer { renderer.stop() }
    renderer.simulateOutputChangeForTesting()
    XCTAssertFalse(renderer.isEngineRunning)
    XCTAssertTrue(waitUntil { renderer.isEngineRunning && renderer.isPlayerPlaying })
  }

  func testPausedPlaybackStaysPausedAcrossAnOutputChange() throws {
    let renderer = try startedRenderer()
    defer { renderer.stop() }
    renderer.pause()
    renderer.simulateOutputChangeForTesting()
    XCTAssertTrue(waitUntil { renderer.isEngineRunning })
    XCTAssertFalse(renderer.isPlayerPlaying)
    renderer.resume()
    XCTAssertTrue(renderer.isPlayerPlaying)
  }

  func testSilentBurstIsBoundedAndPausingDropsTheQueue() throws {
    let renderer = try AudioRenderer(codec: .raw)
    renderer.start()
    defer { renderer.stop() }
    guard renderer.isEngineRunning else { throw XCTSkip("no audio output on this Mac") }
    let silence = Data(count: 960 * 4)
    for tick in 0..<100 {
      try renderer.feed(packet: silence, isConfig: false, pts: CMTime(value: Int64(tick), timescale: 50))
      XCTAssertTrue((0...AudioRenderer.queueLimit).contains(renderer.scheduledFrameCount))
    }
    renderer.pause()
    XCTAssertEqual(renderer.scheduledFrameCount, 0)
    try renderer.feed(packet: silence, isConfig: false, pts: .zero)
    XCTAssertEqual(renderer.scheduledFrameCount, 0)
    renderer.resume()
    XCTAssertTrue(renderer.isPlayerPlaying)
  }

  func testStoppedRendererIgnoresOutputChanges() throws {
    let renderer = try startedRenderer()
    renderer.stop()
    renderer.simulateOutputChangeForTesting()
    XCTAssertFalse(waitUntil({ renderer.isEngineRunning }, timeout: 0.6))
  }
}
