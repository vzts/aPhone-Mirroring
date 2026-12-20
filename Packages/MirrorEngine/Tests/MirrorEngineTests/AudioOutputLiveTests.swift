import XCTest
import CoreAudio
@testable import MirrorEngine

/// Changes this Mac's real audio output, so it only runs when asked:
///   APM_LIVE_AUDIO=1 swift test --filter AudioOutputLiveTests
/// It switches the default output to a temporary aggregate of the current
/// device and nudges the sample rate, then puts both back.
final class AudioOutputLiveTests: XCTestCase {
  override func setUpWithError() throws {
    guard ProcessInfo.processInfo.environment["APM_LIVE_AUDIO"] == "1" else {
      throw XCTSkip("set APM_LIVE_AUDIO=1 to change this Mac's audio output")
    }
  }

  func testFollowsANewDefaultOutputDevice() throws {
    let original = try XCTUnwrap(Output.defaultDevice())
    let renderer = try AudioRenderer(codec: .opus)
    renderer.start()
    defer { renderer.stop() }
    let aggregate = try Output.makeAggregate(of: original)
    defer {
      if Output.defaultDevice() == aggregate {
        XCTAssertEqual(Output.setDefault(original), noErr)
        XCTAssertTrue(waitUntil { Output.defaultDevice() == original }, "Default output was not restored")
      }
      XCTAssertEqual(Output.destroy(aggregate), noErr)
    }
    guard Output.setDefault(aggregate) == noErr else { return XCTFail("Could not change the default output") }

    XCTAssertTrue(waitUntil { renderer.outputDeviceForTesting == aggregate && renderer.isEngineRunning && renderer.isPlayerPlaying },
                  "renderer should play on the new default output")
  }

  func testRestartsAfterASampleRateChange() throws {
    let device = try XCTUnwrap(Output.defaultDevice())
    let originalRate = try XCTUnwrap(Output.sampleRate(of: device))
    let otherRate: Float64 = originalRate == 44_100 ? 48_000 : 44_100
    guard Output.supports(otherRate, device: device) else { throw XCTSkip("output can't switch to \(otherRate) Hz") }

    let renderer = try AudioRenderer(codec: .opus)
    renderer.start()
    defer { renderer.stop() }
    defer {
      if Output.sampleRate(of: device) == otherRate {
        XCTAssertEqual(Output.setSampleRate(originalRate, device: device), noErr)
        XCTAssertTrue(waitUntil { Output.sampleRate(of: device) == originalRate }, "Sample rate was not restored")
      }
    }
    guard Output.setSampleRate(otherRate, device: device) == noErr else { return XCTFail("Could not change sample rate") }

    XCTAssertTrue(waitUntil { Output.sampleRate(of: device) == otherRate })
    XCTAssertTrue(waitUntil { renderer.isEngineRunning && renderer.isPlayerPlaying }, "renderer should play again")
  }

  private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 4) -> Bool {
    let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
    // Give the change a moment to land before checking.
    RunLoop.current.run(until: Date().addingTimeInterval(0.6))
    while ContinuousClock.now < deadline {
      if condition() { return true }
      RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }
    return condition()
  }
}

private enum Output {
  static let system = AudioObjectID(kAudioObjectSystemObject)

  static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
  }

  static func defaultDevice() -> AudioDeviceID? {
    var a = address(kAudioHardwarePropertyDefaultOutputDevice)
    var id = AudioDeviceID(0)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    return AudioObjectGetPropertyData(system, &a, 0, nil, &size, &id) == noErr && id != kAudioObjectUnknown ? id : nil
  }

  static func setDefault(_ device: AudioDeviceID) -> OSStatus {
    var a = address(kAudioHardwarePropertyDefaultOutputDevice)
    var id = device
    return AudioObjectSetPropertyData(system, &a, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &id)
  }

  static func uid(of device: AudioDeviceID) throws -> String {
    var a = address(kAudioDevicePropertyDeviceUID)
    var uid: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    let status = AudioObjectGetPropertyData(device, &a, 0, nil, &size, &uid)
    guard status == noErr, let uid else { throw NSError(domain: "uid", code: Int(status)) }
    return uid.takeRetainedValue() as String
  }

  static func makeAggregate(of device: AudioDeviceID) throws -> AudioDeviceID {
    let sub = try uid(of: device)
    let description: [String: Any] = [
      kAudioAggregateDeviceNameKey: "aPhone Mirroring test output",
      kAudioAggregateDeviceUIDKey: "io.github.vzts.aphonemirroring.test-output.\(UUID().uuidString)",
      kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: sub]],
      kAudioAggregateDeviceMainSubDeviceKey: sub,
    ]
    var id = AudioDeviceID(0)
    let status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &id)
    guard status == noErr else { throw NSError(domain: "aggregate", code: Int(status)) }
    RunLoop.current.run(until: Date().addingTimeInterval(0.5))
    return id
  }

  static func destroy(_ device: AudioDeviceID) -> OSStatus {
    AudioHardwareDestroyAggregateDevice(device)
  }

  static func sampleRate(of device: AudioDeviceID) -> Float64? {
    var a = address(kAudioDevicePropertyNominalSampleRate)
    var rate: Float64 = 0
    var size = UInt32(MemoryLayout<Float64>.size)
    return AudioObjectGetPropertyData(device, &a, 0, nil, &size, &rate) == noErr && rate > 0 && rate.isFinite ? rate : nil
  }

  static func setSampleRate(_ rate: Float64, device: AudioDeviceID) -> OSStatus {
    var a = address(kAudioDevicePropertyNominalSampleRate)
    var r = rate
    return AudioObjectSetPropertyData(device, &a, 0, nil, UInt32(MemoryLayout<Float64>.size), &r)
  }

  static func supports(_ rate: Float64, device: AudioDeviceID) -> Bool {
    var a = address(kAudioDevicePropertyAvailableNominalSampleRates)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(device, &a, 0, nil, &size) == noErr else { return false }
    let stride = MemoryLayout<AudioValueRange>.stride
    guard size > 0, Int(size).isMultiple(of: stride) else { return false }
    var ranges = [AudioValueRange](repeating: AudioValueRange(), count: Int(size) / stride)
    guard AudioObjectGetPropertyData(device, &a, 0, nil, &size, &ranges) == noErr else { return false }
    return ranges.contains { $0.mMinimum <= rate && rate <= $0.mMaximum }
  }
}
