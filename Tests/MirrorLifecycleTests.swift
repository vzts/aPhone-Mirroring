import ADBKit
import Darwin
import FusionEngine
import MirrorEngine
import ScrcpyClient
import SharedModels
import XCTest
import os

/// Model only the services used during launch. The loopback listener receives
/// the real adb requests and connects back to the port chosen by the launcher.
private final class TestPhone: Sendable {
  enum Response { case stream, wireless, silent, failure, smallerVideo }
  struct State {
    var jar = ""
    var sessionID = ""
    var port: UInt16 = 0
    var shellStarted = false
    var removedTunnels = 0
    var removedFiles = 0
    var codecs: [String] = []
  }
  private let state = OSAllocatedUnfairLock(initialState: State())
  var snapshot: State { state.withLock { $0 } }
  let response: Response

  init(_ response: Response) { self.response = response }

  func respond(to command: String, on client: TestTransport) throws {
    if command == "sync:" {
      let target = String(decoding: try client.packet("SEND"), as: UTF8.self)
      XCTAssertTrue(target.hasPrefix("/data/local/tmp/scrcpy-server-"))
      XCTAssertTrue(target.hasSuffix(".jar,292"))
      let path = String(target.dropLast(4))
      let id = String(path.dropLast(4).suffix(8))
      XCTAssertEqual(try client.packet("DATA"), Data("test jar".utf8))
      XCTAssertEqual(try client.read(4), Data("DONE".utf8))
      _ = try client.read(4)
      state.withLock { $0.jar = path; $0.sessionID = id }
      try client.write(Data("OKAY".utf8) + Data(count: 4))
      XCTAssertEqual(try client.read(8), Data("QUIT".utf8) + Data(count: 4))
    } else if command.hasPrefix("reverse:forward:") {
      let port = try XCTUnwrap(command.split(separator: ":").last.flatMap { UInt16($0) })
      XCTAssertEqual(command, "reverse:forward:localabstract:scrcpy_\(snapshot.sessionID);tcp:\(port)")
      state.withLock { $0.port = port }
      try client.write(Data("OKAY".utf8))
    } else if command.hasPrefix("shell:CLASSPATH=") {
      let setup = snapshot
      XCTAssertTrue(command.hasPrefix("shell:CLASSPATH=\(setup.jar) app_process / com.genymobile.scrcpy.Server "))
      XCTAssertTrue(command.contains("'scid=\(setup.sessionID)'"))
      XCTAssertTrue(command.contains("'new_display=1920x1080/180'"))
      let h264 = command.contains("'video_codec=h264'")
      state.withLock { $0.codecs.append(h264 ? "h264" : "h265") }
      if response == .failure || response == .smallerVideo && h264 {
        try client.write(Data("[server] ERROR: video encoder failed\r\n".utf8))
        return
      }
      let video = try connectVideo(port: setup.port)
      defer { close(video.socket) }
      var extra = [TestTransport]()
      defer { for lane in extra { close(lane.socket) } }
      if response == .wireless {
        XCTAssertTrue(command.contains("'video_lanes=4'"))
        for _ in 0..<3 { extra.append(try connectVideo(port: setup.port)) }
      }
      if response == .stream || response == .smallerVideo || response == .wireless {
        try client.write(Data("[server] INFO: New display: 1920x1080/180 (id=17)\r\n".utf8))
        try video.write(Data("Phone".utf8) + Data(count: 59) + Data("h265".utf8))
        let size: [UInt8] = response == .smallerVideo ? [0, 0, 5, 0, 0, 0, 2, 208] : [0, 0, 7, 128, 0, 0, 4, 56]
        let flags: [UInt8] = response == .wireless ? [0x80, 0x41, 0x50, 8] : [0x80, 0, 0, 0]
        try video.write(Data(flags + size))
        if command.contains("'video_lanes=4'") {
          for (index, lane) in ([video] + extra).enumerated() {
            try lane.write(Data(count: 11) + Data([1, UInt8(index)]))
          }
        }
      }
      state.withLock { $0.shellStarted = true }
      var fd = pollfd(fd: client.socket, events: Int16(POLLIN), revents: 0)
      XCTAssertEqual(poll(&fd, 1, 5000), 1, "shell was not closed by stop()")
    } else if command.hasPrefix("reverse:killforward:") {
      XCTAssertEqual(command, "reverse:killforward:localabstract:scrcpy_\(snapshot.sessionID)")
      state.withLock { $0.removedTunnels += 1 }
      try client.write(Data("OKAY".utf8))
    } else if command.hasPrefix("shell:rm -f ") {
      XCTAssertEqual(command, "shell:rm -f \(snapshot.jar)")
      state.withLock { $0.removedFiles += 1 }
    } else {
      XCTFail("Unexpected service: \(command)")
    }
  }

  private func connectVideo(port: UInt16) throws -> TestTransport {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    address.sin_port = port.bigEndian
    let result = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard result == 0 else { close(fd); throw POSIXError(.ECONNREFUSED) }
    var flag: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &flag, socklen_t(MemoryLayout<Int32>.size))
    return TestTransport(socket: fd)
  }
}

final class MirrorLifecycleTests: XCTestCase {
  func testPanelChecksStayFrequentAcrossFoldAndPreserveFallback() throws {
    let inner = DisplayInfo(id: 0, width: 1800, height: 2200, state: .doze, isInternal: true)
    let cover = DisplayInfo(id: 5, width: 900, height: 1800, state: .on, isInternal: true)
    XCTAssertNil(MirrorPanel(displays: []))
    XCTAssertFalse(try XCTUnwrap(MirrorPanel(displays: [inner])).needsFrequentChecks)
    var panel = try XCTUnwrap(MirrorPanel(displays: [inner, cover]))
    XCTAssertEqual(panel.displayID, 5)
    XCTAssertTrue(panel.needsFrequentChecks)
    XCTAssertTrue(panel.fallbackToDefault(missing: 5))
    XCTAssertEqual(MirrorPanel(displays: [cover], previous: panel)?.displayID, 0)
    XCTAssertEqual(MirrorPanel(displays: [cover], previous: panel, force: true)?.displayID, 5)
    let unfolded = try XCTUnwrap(MirrorPanel(displays: [inner], previous: panel))
    XCTAssertTrue(unfolded.needsFrequentChecks)
    XCTAssertEqual(unfolded.observed, inner)
  }

  func testMissingFoldableDisplayFallsBackOnceUntilLayoutChanges() {
    let cover = DisplayInfo(id: 5, width: 900, height: 1800, state: .on, isInternal: true)
    var panel = MirrorPanel(cover)
    XCTAssertEqual(panel.displayID, 5)
    XCTAssertFalse(panel.fallbackToDefault(missing: 2))
    XCTAssertTrue(panel.fallbackToDefault(missing: 5))
    XCTAssertEqual(panel.displayID, 0)
    XCTAssertFalse(panel.fallbackToDefault(missing: 0))
    XCTAssertFalse(panel.fallbackToDefault(missing: 5))
    XCTAssertTrue(panel.matches(cover))
    XCTAssertTrue(panel.matches(.init(id: 5, width: 900, height: 1800, state: .off, isInternal: true)))
    XCTAssertFalse(panel.matches(.init(id: 5, width: 900, height: 1800, state: .on, isInternal: true, rotation: 2)))
    XCTAssertFalse(panel.matches(.init(id: 0, width: 1800, height: 2200, state: .on, isInternal: true)))
    XCTAssertEqual(MirrorPanel(cover).displayID, 5)
  }

  func testRepeatedDisconnectsStopUntilRetryOrRecovery() {
    var recovery = StreamRecovery()
    let first = ContinuousClock.now
    for second in 0..<4 {
      XCTAssertTrue(recovery.shouldRetry(at: first.advanced(by: .seconds(second))))
    }
    XCTAssertFalse(recovery.shouldRetry(at: first.advanced(by: .seconds(59))))
    XCTAssertTrue(recovery.shouldRetry(at: first.advanced(by: .seconds(60))))
    XCTAssertFalse(recovery.shouldRetry(at: first.advanced(by: .seconds(60))))
    recovery = StreamRecovery()
    XCTAssertTrue(recovery.shouldRetry(at: first.advanced(by: .seconds(60))))
  }

  private let options = ScrcpyOptions(audioEnabled: false, controlEnabled: false, newDisplay: "1920x1080/180")

  private func connection(for phone: TestPhone) throws -> (ADBClient, ScrcpyServerLauncher.Resources) {
    let jar = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data("test jar".utf8).write(to: jar)
    addTeardownBlock { try? FileManager.default.removeItem(at: jar) }
    let service = try FakeService(serial: "test-phone", service: phone.respond)
    addTeardownBlock { service.stop() }
    let adb = ADBClient(config: .init(serverPort: service.port, serviceTimeout: .seconds(2)))
    return (adb, .init(serverJar: jar))
  }

  private func launcher(for phone: TestPhone) throws -> ScrcpyServerLauncher {
    let (adb, resources) = try connection(for: phone)
    return ScrcpyServerLauncher(adb: adb, serial: "test-phone", resources: resources)
  }

  @MainActor
  func testDesktopRestoresSmallerStreamIfAlternateEncoderFails() async throws {
    for limited in [false, true] {
      let phone = TestPhone(.smallerVideo)
      let (adb, resources) = try connection(for: phone)
      let launcher = FusionLauncher(adb: adb, scrcpyResources: resources)
      var first = options
      if limited { first.applyLowDataMode() }
      var second = first
      second.videoCodec = "h264"
      let session = try await launcher.openDesktop(serial: "test-phone", attempts: [first, second]) { _, _ in }
      XCTAssertEqual(session.virtualDisplayId, 17)
      XCTAssertEqual(session.mirrorSession.dimensions.width, 1280)
      await session.mirrorSession.stop()
      XCTAssertEqual(phone.snapshot.codecs, limited ? ["h265"] : ["h265", "h264", "h265"])
      XCTAssertEqual(phone.snapshot.removedTunnels, phone.snapshot.codecs.count)
    }
  }

  @MainActor
  func testWirelessLaunchWithPatchedAndStockServerHeaders() async throws {
    for response in [TestPhone.Response.wireless, .stream] {
      let phone = TestPhone(response)
      let launcher = try launcher(for: phone)
      var requested = options
      requested.wirelessVideo = true
      let sockets = try await launcher.launch(requested)
      let count = response == .wireless ? 4 : 1
      XCTAssertEqual(sockets.videoLaneCount, count)
      let stream = sockets.makeVideoStream()
      for index in 0..<count {
        let frame = try await stream.nextFrame()
        XCTAssertEqual(frame.payload, Data([UInt8(index)]))
      }
      await launcher.stop()
      XCTAssertEqual(phone.snapshot.removedTunnels, 1)
      XCTAssertEqual(phone.snapshot.removedFiles, 0)
    }
  }

  @MainActor
  func testMirrorLaunchAndConcurrentStops() async throws {
    let phone = TestPhone(.stream)
    let launcher = try launcher(for: phone)
    let mirror = MirrorSession { _, _ in }
    mirror.onUnexpectedEnd = { reason in XCTFail("Normal stop reported a disconnect: \(reason)") }
    try await mirror.start(launcher: launcher, options: options)
    XCTAssertEqual(mirror.state, .streaming)
    XCTAssertEqual(mirror.deviceName, "Phone")
    XCTAssertEqual(mirror.dimensions.width, 1920)
    XCTAssertEqual(mirror.dimensions.height, 1080)
    let displayID = try await launcher.virtualDisplayID()
    XCTAssertEqual(displayID, 17)
    async let stop: Void = mirror.stop()
    await mirror.stop()
    await stop
    XCTAssertEqual(mirror.state, .stopped)
    XCTAssertEqual(phone.snapshot.removedTunnels, 1)
    XCTAssertEqual(phone.snapshot.removedFiles, 0)
  }

  @MainActor
  func testStopDuringSilentVideoHandshakeCleansUpOnce() async throws {
    let phone = TestPhone(.silent)
    let launcher = try launcher(for: phone)
    let mirror = MirrorSession { _, _ in }
    let launch = Task { [options] in try await mirror.start(launcher: launcher, options: options) }
    try await withTimeout(.seconds(3)) {
      while !phone.snapshot.shellStarted { try await Task.sleep(for: .milliseconds(10)) }
    }
    let start = ContinuousClock.now
    await mirror.stop()
    do {
      try await launch.value
      XCTFail("Stopped launch returned a running mirror")
    } catch {}
    XCTAssertLessThan(start.duration(to: .now), .seconds(2))
    XCTAssertEqual(mirror.state, .stopped)
    XCTAssertEqual(phone.snapshot.removedTunnels, 1)
    XCTAssertEqual(phone.snapshot.removedFiles, 1)
  }

  func testServerFailureIncludesPhoneReasonAndRemovesJar() async throws {
    let phone = TestPhone(.failure)
    let launcher = try launcher(for: phone)
    do {
      _ = try await launcher.launch(options)
      XCTFail("Failed server launched")
    } catch {
      XCTAssertTrue(error.localizedDescription.contains("video encoder failed"), error.localizedDescription)
    }
    await launcher.stop()
    XCTAssertEqual(phone.snapshot.removedTunnels, 1)
    XCTAssertEqual(phone.snapshot.removedFiles, 1)
  }
}
