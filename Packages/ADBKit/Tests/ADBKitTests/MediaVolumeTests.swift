import XCTest
@testable import ADBKit

final class MediaVolumeTests: XCTestCase {
  /// A fake phone. Each tool may be missing, and `media_session` may run
  /// without changing anything, as on Android 16.
  private actor Phone {
    var level: Int
    var muted = false
    let audio: Bool, session: Bool, sessionSets: Bool, media: Bool
    init(level: Int, audio: Bool = false, session: Bool = false, sessionSets: Bool = true, media: Bool = false) {
      self.level = level; self.audio = audio; self.session = session; self.sessionSets = sessionSets; self.media = media
    }

    func run(_ command: String) -> String {
      command.components(separatedBy: "; ").map(one).joined(separator: "\n")
    }

    private func one(_ command: String) -> String {
      let command = command.replacingOccurrences(of: " >/dev/null 2>&1", with: "")
      if command.hasPrefix("cmd audio") {
        guard audio else { return "Unknown command: set-volume" }
        if command.contains("set-volume") { level = Int(command.split(separator: " ").last!)!; return "" }
        if command.contains("adj-mute") { muted = true; return "calling adjustStreamVolume" }
        if command.contains("adj-unmute") { muted = false; return "calling adjustStreamVolume" }
        if command.contains("is-stream-mute") { return muted ? "true" : "false" }
        return "AudioManager.getStreamVolume(3) -> \(level)"
      }
      let isSession = command.hasPrefix("cmd media_session")
      guard isSession ? session : media else { return "/system/bin/sh: media: inaccessible or not found" }
      if let set = command.range(of: #"--set \d+"#, options: .regularExpression) {
        if !isSession || sessionSets { level = Int(command[set].filter(\.isNumber))! }
        return "[V] will set volume"
      }
      return "[V] Connecting to AudioService\n[V] volume is \(level) in range [0..15]"
    }
  }

  /// Android 16: only `cmd audio` really changes the volume.
  func test_android16_setsThroughTheAudioService() async {
    let phone = Phone(level: 5, audio: true, session: true, sessionSets: false)
    let level = await MediaVolume.get { await phone.run($0) }
    XCTAssertEqual(level, 5)
    let set = await MediaVolume.set(0) { await phone.run($0) }
    XCTAssertTrue(set)
    let now = await phone.level
    XCTAssertEqual(now, 0)
  }

  /// A media_session that ignores the change doesn't count as done.
  func test_ignoredChange_isNotReportedAsDone() async {
    let phone = Phone(level: 5, session: true, sessionSets: false)
    let set = await MediaVolume.set(0) { await phone.run($0) }
    XCTAssertFalse(set)
  }

  func test_olderAndroid_fallsBackToMedia() async {
    let phone = Phone(level: 7, media: true)
    let level = await MediaVolume.get { await phone.run($0) }
    XCTAssertEqual(level, 7)
    let set = await MediaVolume.set(2) { await phone.run($0) }
    XCTAssertTrue(set)
  }

  /// What every mute did on Android 16 before: shell error text, no volume.
  func test_noTool_reportsFailureInsteadOfPretending() async {
    let phone = Phone(level: 7)
    let level = await MediaVolume.get { await phone.run($0) }
    XCTAssertNil(level)
    let set = await MediaVolume.set(0) { await phone.run($0) }
    XCTAssertFalse(set)
  }

  func test_parse() {
    let audio = MediaVolume.tools[0], session = MediaVolume.tools[1]
    XCTAssertEqual(MediaVolume.parse("AudioManager.getStreamVolume(3) -> 12", audio), 12)
    XCTAssertEqual(MediaVolume.parse("[V] volume is 4 in range [0..15]", session), 4)
    XCTAssertNil(MediaVolume.parse("/system/bin/sh: media: inaccessible or not found", session))
  }

  /// A stream mute leaves the level alone, so nothing has to be remembered.
  func test_mute_usesTheStreamMuteWhereThereIsOne() async {
    let phone = Phone(level: 6, audio: true)
    let mute = await MediaVolume.mute { await phone.run($0) }
    XCTAssertEqual(mute, .stream)
    let muted = await phone.muted, level = await phone.level
    XCTAssertTrue(muted)
    XCTAssertEqual(level, 6)
    let undone = await MediaVolume.unmute(.stream) { await phone.run($0) }
    XCTAssertTrue(undone)
    let after = await phone.muted
    XCTAssertFalse(after)
  }

  func test_mute_fallsBackToTheLevelOnOlderPhones() async {
    let phone = Phone(level: 9, media: true)
    let mute = await MediaVolume.mute { await phone.run($0) }
    XCTAssertEqual(mute, .level(9))
    let level = await phone.level
    XCTAssertEqual(level, 0)
    await MediaVolume.unmute(.level(9)) { await phone.run($0) }
    let after = await phone.level
    XCTAssertEqual(after, 9)
  }

  func test_mute_failsWhenNothingWorks() async {
    let phone = Phone(level: 9)
    let mute = await MediaVolume.mute { await phone.run($0) }
    XCTAssertNil(mute)
  }

  func testExistingMuteSurvivesMirror() async {
    let phone = Phone(level: 9, audio: true)
    _ = await phone.run("cmd audio adj-mute 3")
    let mute = await MediaVolume.mute { await phone.run($0) }
    XCTAssertEqual(mute, .unchanged)
    await MediaVolume.unmute(.unchanged) { _ in XCTFail("Must leave the user’s mute in place"); return "" }
    let muted = await phone.muted
    XCTAssertTrue(muted)
  }

  func testPreservesManualVolumeChangeAndSilentLevel() async {
    let phone = Phone(level: 0, media: true)
    let zero = await MediaVolume.mute { await phone.run($0) }
    XCTAssertEqual(zero, .unchanged)
    await MediaVolume.set(4) { await phone.run($0) }
    await MediaVolume.unmute(.level(9)) { await phone.run($0) }
    let level = await phone.level
    XCTAssertEqual(level, 4)
  }
}
