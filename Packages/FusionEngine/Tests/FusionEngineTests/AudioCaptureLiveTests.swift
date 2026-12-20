import ADBKit
import ScrcpyClient
import SharedModels
import XCTest
@testable import MirrorEngine

/// Explicitly opt in on a test phone playing a steady, capturable tone.
/// No media app is started or stopped. Never change an unknown or muted level.
final class AudioCaptureLiveTests: XCTestCase {
  func testCaptureLevelWithMediaVolumeMuted() async throws {
    let env = ProcessInfo.processInfo.environment
    guard let serial = env["APM_LIVE_DEVICE"], !serial.isEmpty,
          let jar = env["APM_SCRCPY_JAR"], !jar.isEmpty else {
      throw XCTSkip("set APM_LIVE_DEVICE and APM_SCRCPY_JAR to run against a test phone")
    }
    let adb = ADBClient()
    _ = try ADBClient.selectDevice(await adb.listDevices(), serial: serial)
    let shell: MediaVolume.Shell = { try await adb.shell($0, serial: serial) }
    let status = try await shell("cmd audio is-stream-mute 3").split(whereSeparator: \.isWhitespace).last
    guard status == "false", let original = await MediaVolume.get(shell), original > 0 else {
      throw XCTSkip("requires a known, unmuted media stream")
    }

    let launcher = ScrcpyServerLauncher(adb: adb, serial: serial,
                                        resources: .init(serverJar: URL(fileURLWithPath: jar)))
    let sockets = try await launcher.launch(ScrcpyOptions(
      videoBitRate: 1_000_000, maxFps: 5, videoCodec: "h264", audioCodec: "opus",
      audioEnabled: true, controlEnabled: false, maxSize: 480))
    let video = VideoStream(connection: sockets.video)
    let drain = Task {
      while !Task.isCancelled { _ = try await video.nextFrame() }
    }
    addTeardownBlock {
      drain.cancel()
      await launcher.stop()
      _ = await drain.result
    }
    let stream = AudioStream(connection: try XCTUnwrap(sockets.audio))
    let renderer = try await AudioRenderer(codec: stream.readCodecHeader())
    let audible = try await Self.rms(stream, renderer)
    guard audible > 0.0001 else { throw XCTSkip("play a continuous test tone on the phone") }

    // Register restoration before each write. A lost acknowledgement does
    // not mean the phone was unchanged. XCTest runs these blocks on failure too.
    addTeardownBlock {
      let restored = await Task { await MediaVolume.unmute(.level(original), shell) }.value
      XCTAssertTrue(restored, "Failed to restore the original media level")
    }
    guard await MediaVolume.set(0, shell) else { return XCTFail("Failed to set volume to zero") }
    let zero = try await Self.rms(stream, renderer)
    XCTAssertLessThan(zero, audible / 3)
    guard await MediaVolume.set(original, shell) else { return XCTFail("Failed to restore media level") }

    addTeardownBlock {
      let restored = await Task { await MediaVolume.unmute(.stream, shell) }.value
      XCTAssertTrue(restored, "Failed to restore the stream mute state")
    }
    guard await MediaVolume.mute(shell) == .stream else { throw XCTSkip("stream mute unavailable") }
    let muted = try await Self.rms(stream, renderer)
    XCTAssertLessThan(muted, audible / 3)
  }

  private static func rms(_ stream: AudioStream, _ renderer: AudioRenderer) async throws -> Float {
    try await withTimeout(.seconds(6)) {
      var sum: Double = 0
      var count = 0
      let start = ContinuousClock.now
      while start.duration(to: .now) < .seconds(3) {
        let frame = try await stream.nextFrame()
        if frame.isConfig {
          try renderer.feed(packet: frame.payload, isConfig: true, pts: .zero)
          continue
        }
        guard let pcm = try renderer.decodePacket(frame.payload), let data = pcm.floatChannelData,
              start.duration(to: .now) >= .seconds(1) else { continue }
        for channel in 0..<Int(pcm.format.channelCount) {
          for index in 0..<Int(pcm.frameLength) {
            let sample = Double(data[channel][index])
            sum += sample * sample
            count += 1
          }
        }
      }
      guard count > 0 else { throw DroidMirroringError.audioUnavailable("no decoded samples") }
      return Float((sum / Double(count)).squareRoot())
    }
  }
}
