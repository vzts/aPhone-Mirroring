import Foundation
import Network
import os
import ADBKit
import SharedModels

/// scrcpy-server protocol version this client targets.
/// Must match the bundled `scrcpy-server-v<X>.jar` in App/Resources/.
public enum ScrcpyServerVersion {
  public static let current = "5.0.1"
}

public struct ScrcpyOptions: Sendable {
  public static let defaultMbps = 4
  public static let defaultFPS = 60
  public static let frameStats = ProcessInfo.processInfo.environment["APHONE_FRAME_STATS"] == "1"

  /// Pipeline pictures across independent ADB streams on a wireless connection.
  /// The standard server ignores this extension and returns a normal session header.
  public var wirelessVideo = false
  var videoLanes: Int { wirelessVideo && (maxFps == 0 || maxFps >= 30) ? 4 : 1 }

  public var videoBitRate: Int        // bps
  public var maxFps: Int
  public var videoCodec: String       // "h264" | "h265"
  public var videoEncoder: String?    // nil = the phone's default for the codec
  public var audioCodec: String       // "aac" | "opus" | "flac" | "raw"
  public var audioEnabled: Bool
  public var controlEnabled: Bool
  public var maxSize: Int             // 0 = native
  public var displayId: Int           // 0 = default; foldables: pick the active panel
  public var newDisplay: String?      // "1920x1080/180" for Fusion freeform
  /// The new display follows RESIZE_DISPLAY requests (window resizes).
  public var flexDisplay: Bool
  /// Where the keyboard of a new display shows: "local", "fallback", "hide".
  public var displayImePolicy: String?
  /// Device `screen_off_timeout` (ms) while the server runs; -1 = leave alone.
  /// scrcpy's CleanUp process restores the original value when the server dies.
  public var screenOffTimeoutMs: Int

  public init(
    videoBitRate: Int = ScrcpyOptions.defaultMbps * 1_000_000,
    maxFps: Int = ScrcpyOptions.defaultFPS,
    videoCodec: String = "h265",
    videoEncoder: String? = nil,
    audioCodec: String = "opus",
    audioEnabled: Bool = true,
    controlEnabled: Bool = true,
    maxSize: Int = 0,
    displayId: Int = 0,
    newDisplay: String? = nil,
    flexDisplay: Bool = false,
    displayImePolicy: String? = nil,
    screenOffTimeoutMs: Int = -1
  ) {
    self.videoBitRate = videoBitRate
    self.maxFps = maxFps
    self.videoCodec = videoCodec
    self.videoEncoder = videoEncoder
    self.audioCodec = audioCodec
    self.audioEnabled = audioEnabled
    self.controlEnabled = controlEnabled
    self.maxSize = maxSize
    self.displayId = displayId
    self.newDisplay = newDisplay
    self.flexDisplay = flexDisplay
    self.displayImePolicy = displayImePolicy
    self.screenOffTimeoutMs = screenOffTimeoutMs
  }

  public static let lowDataFPS = 10

  /// Limit the encoder on the phone so discarded frames never cross the network.
  /// Preserve the screen aspect ratio and enough detail to read static labels.
  public mutating func applyLowDataMode() {
    videoBitRate = min(videoBitRate, 96_000)
    maxFps = maxFps > 0 ? min(maxFps, Self.lowDataFPS) : Self.lowDataFPS
    maxSize = maxSize > 0 ? min(maxSize, 1280) : 1280
    audioEnabled = false
  }

  func serverArgs(scid: String) -> [String] {
    var args: [String] = [
      "scid=\(scid)",
      "log_level=info",
      "video_codec=\(videoCodec)",
      "video_bit_rate=\(videoBitRate)",
      "max_fps=\(maxFps)",
      "audio=\(audioEnabled ? "true" : "false")",
      "audio_codec=\(audioCodec)",
      "control=\(controlEnabled ? "true" : "false")",
      "display_id=\(displayId)",
      "tunnel_forward=false",
      "cleanup=true",
      "raw_stream=false",
    ]
    if controlEnabled, newDisplay == nil, displayId >= 0 { args.append("phone_cursor=true") }
    if videoLanes > 1 { args += ["video_lanes=\(videoLanes)", "adaptive_video=true"] }
    if Self.frameStats { args.append("video_stats=true") }
    if let encoder = videoEncoder { args.append("video_encoder=\(encoder)") }
    if maxSize > 0 { args.append("max_size=\(maxSize)") }
    if let nd = newDisplay { args.append("new_display=\(nd)") }
    if flexDisplay { args.append("flex_display=true") }
    if let policy = displayImePolicy { args.append("display_ime_policy=\(policy)") }
    if screenOffTimeoutMs >= 0 { args.append("screen_off_timeout=\(screenOffTimeoutMs)") }
    return args
  }
}

public actor ScrcpyServerLauncher {
  public struct Sockets: Sendable {
    public let video: NWConnection
    private let extraVideo: [NWConnection]
    public var videoLaneCount: Int { 1 + extraVideo.count }
    public let adaptiveVideo: Bool
    public let supportsPhoneCursor: Bool
    public func makeVideoStream(onSession: (@Sendable () -> Void)? = nil) -> VideoStream {
      VideoStream(connection: video, additional: extraVideo, adaptive: adaptiveVideo, onSession: onSession)
    }
    public func makeControlWriter() -> ControlSocketWriter? {
      control.map { ControlSocketWriter(connection: $0, additional: extraVideo, supportsPhoneCursor: supportsPhoneCursor) }
    }
    public let audio: NWConnection?
    public let control: NWConnection?
    public let deviceName: String
    public let videoWidth: UInt32
    public let videoHeight: UInt32

    public init(
      video: NWConnection,
      extraVideo: [NWConnection] = [],
      adaptiveVideo: Bool = false,
      supportsPhoneCursor: Bool = false,
      audio: NWConnection?,
      control: NWConnection?,
      deviceName: String,
      videoWidth: UInt32,
      videoHeight: UInt32
    ) {
      self.video = video
      self.extraVideo = extraVideo
      self.adaptiveVideo = adaptiveVideo
      self.supportsPhoneCursor = supportsPhoneCursor
      self.audio = audio
      self.control = control
      self.deviceName = deviceName
      self.videoWidth = videoWidth
      self.videoHeight = videoHeight
    }
  }

  public struct Resources: Sendable {
    public let serverJar: URL

    public init(serverJar: URL) {
      self.serverJar = serverJar.resolvingSymlinksInPath()
    }
  }

  private let adb: ADBClient
  private let serial: String
  private let resources: Resources
  private let sessionId: String
  private var launchTask: Task<Sockets, Error>?
  private var stopTask: Task<Void, Never>?
  private var started = false
  private var reverseRequested = false
  private var serverMayNeedRemoval = false
  private var sockets: [NWConnection] = []
  private var acceptor: SocketAcceptor?
  private var shellConnection: ADBConnection?
  /// The server's console. When a launch fails, the phone has only closed a
  /// socket; what the server printed is the one place that says why.
  private var serverLines: [String] = []
  private var serverPartialLine = ""
  private var serverEnded = false
  private var reportedDisplayID: Int?
  private var localAbstractName: String { "scrcpy_\(sessionId)" }
  private var remoteJarPath: String { "/data/local/tmp/scrcpy-server-\(sessionId).jar" }

  public init(adb: ADBClient, serial: String, resources: Resources) {
    self.adb = adb
    self.serial = serial
    self.resources = resources
    // scid is parsed by scrcpy-server with Java `Integer.parseInt(s, 16)`,
    // so the high bit must stay clear (max value 0x7fffffff).
    self.sessionId = String(format: "%08x", UInt32.random(in: 0..<0x7FFF_FFFF))
  }

  public func launch(_ options: ScrcpyOptions) async throws -> Sockets {
    guard !started, stopTask == nil else { throw CancellationError() }
    started = true
    let task = Task { try await start(options) }
    launchTask = task
    defer { launchTask = nil }
    do {
      let result = try await withTaskCancellationHandler {
        try await task.value
      } onCancel: {
        task.cancel()
      }
      try Task.checkCancellation()
      guard stopTask == nil else { throw CancellationError() }
      return result
    } catch {
      await stop()
      throw error
    }
  }

  private func start(_ options: ScrcpyOptions) async throws -> Sockets {
    try Task.checkCancellation()
    serverMayNeedRemoval = true
    try await adb.push(localPath: resources.serverJar, remotePath: remoteJarPath, serial: serial, mode: 0o444)
    let count = options.videoLanes + (options.audioEnabled ? 1 : 0) + (options.controlEnabled ? 1 : 0)
    let acceptor = try SocketAcceptor(expected: count)
    self.acceptor = acceptor
    let port = try await acceptor.start()
    reverseRequested = true
    try await adb.reverse(remoteUnixSocket: localAbstractName, localPort: Int(port), serial: serial)
    let conn = try await adb.openShell(buildAppProcessCommand(options: options), serial: serial)
    shellConnection = conn
    drainShellOutput(conn)

    do {
      let video = try await acceptor.next()
      let metadata = try await Self.readVideoMetadata(video, expectedCodec: options.videoCodec)
      sockets.append(video)

      guard metadata.lanes == 1 || metadata.lanes == options.videoLanes else {
        throw DroidMirroringError.scrcpyProtocol("unexpected video lane count")
      }
      var audio: NWConnection?
      if options.audioEnabled {
        do {
          let socket = try await acceptor.next()
          sockets.append(socket)
          audio = socket
        } catch {
          try Task.checkCancellation()
          throw DroidMirroringError.audioUnavailable("Audio socket failed: \(error.localizedDescription)")
        }
      }
      var control: NWConnection?
      if options.controlEnabled {
        let socket = try await acceptor.next()
        sockets.append(socket)
        control = socket
      }
      // Extra connections come after the standard video/audio/control set.
      // Only a session header with our marker opts into round-robin delivery.
      var extraVideo = [NWConnection]()
      for _ in 1..<metadata.lanes {
        let socket = try await acceptor.next()
        sockets.append(socket)
        extraVideo.append(socket)
      }
      // Stock servers do not open any extra sockets. Retire the listener now.
      await acceptor.stop()
      try Task.checkCancellation()
      // The server's CleanUp process unlinks its own jar after startup.
      serverMayNeedRemoval = false
      return Sockets(video: video, extraVideo: extraVideo, adaptiveVideo: metadata.adaptive,
                     supportsPhoneCursor: metadata.phoneCursor && options.newDisplay == nil,
                     audio: audio, control: control, deviceName: metadata.deviceName,
                     videoWidth: metadata.width, videoHeight: metadata.height)
    } catch {
      try Task.checkCancellation()
      throw await withServerReason(error)
    }
  }

  /// Adds the server's own reason to a failed launch, so the alert says what
  /// went wrong on the phone rather than only "short read on video socket".
  private func withServerReason(_ error: Error) async -> Error {
    // The console comes over its own adb stream and can trail the socket
    // that just closed; the server exiting ends it.
    var waited = 0
    while !Task.isCancelled && !serverEnded && waited < 30 {  // up to 1.5 s
      try? await Task.sleep(nanoseconds: 50_000_000)
      waited += 1
    }
    guard let reason = Self.serverError(in: serverLines) else { return error }
    switch error as? DroidMirroringError {
    case .scrcpyProtocol(let message): return DroidMirroringError.scrcpyProtocol("\(message) — phone: \(reason)")
    case .audioUnavailable(let message): return DroidMirroringError.audioUnavailable("\(message) — phone: \(reason)")
    default: return error
    }
  }

  /// The first `ERROR:` line the server printed, with the exception under it
  /// when there is one.
  static func serverError(in lines: [String]) -> String? {
    guard let index = lines.firstIndex(where: { $0.contains("ERROR: ") }),
          let marker = lines[index].range(of: "ERROR: ") else { return nil }
    var reason = lines[index][marker.upperBound...].trimmingCharacters(in: .whitespaces)
    if reason == "null" { reason = "" }
    if let next = lines.dropFirst(index + 1).first, !next.contains("ERROR: "),
       !next.hasPrefix("\t"), next.contains("Exception") || next.contains("Error") {
      reason = reason.isEmpty ? next : "\(reason) (\(next))"
    }
    return reason.isEmpty ? nil : String(reason.prefix(300))
  }

  public func stop() async {
    if let stopTask { return await stopTask.value }
    let pending = launchTask
    pending?.cancel()
    // Cleanup survives cancellation of the caller. Wait for launch to stop
    // acquiring resources before taking down the tunnel.
    let cleanup = Task {
      _ = await pending?.result
      // A final control write can close its socket before stop().
      for socket in sockets where socket.state != .cancelled { socket.cancel() }
      sockets.removeAll()
      shellConnection?.close()
      shellConnection = nil
      await acceptor?.stop()
      acceptor = nil
      if reverseRequested {
        try? await adb.removeReverse(remoteUnixSocket: localAbstractName, serial: serial)
      }
      if serverMayNeedRemoval {
        _ = try? await adb.shell("rm -f \(remoteJarPath)", serial: serial)
      }
    }
    stopTask = cleanup
    await cleanup.value
  }

  // MARK: app_process

  private func buildAppProcessCommand(options: ScrcpyOptions) -> String {
    let args = options.serverArgs(scid: sessionId).map(ADBClient.shellArgument).joined(separator: " ")
    return "CLASSPATH=\(remoteJarPath) app_process / com.genymobile.scrcpy.Server \(ScrcpyServerVersion.current) \(args)"
  }

  private func drainShellOutput(_ conn: ADBConnection) {
    Task.detached { [weak self] in
      while !Task.isCancelled {
        let chunk = (try? await conn.readAvailable(maxLength: 4096)) ?? Data()
        if chunk.isEmpty { break }
        await self?.recordServerOutput(chunk)
      }
      await self?.markServerEnded()
    }
  }

  private func recordServerOutput(_ chunk: Data) {
    var lines = (serverPartialLine + String(decoding: chunk, as: UTF8.self)).components(separatedBy: "\n")
    serverPartialLine = String(lines.removeLast().suffix(4096))
    lines.forEach(recordServerLine)
  }

  private func markServerEnded() async {
    recordServerLine(serverPartialLine)
    serverPartialLine = ""
    serverEnded = true
    // A server that exits before connecting never will: fail the launch now
    // rather than after the socket timeout, once per fallback step.
    await acceptor?.abort("scrcpy-server exited before connecting")
  }

  private func recordServerLine(_ raw: String) {
    let line = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
    guard !line.isEmpty else { return }
    if line.contains("New display:") { reportedDisplayID = Self.displayID(in: [line]) ?? reportedDisplayID }
    if ScrcpyOptions.frameStats, let fields = line.firstMatch(of: #/APM_VIDEO age_us=([0-9]{1,9}) write_us=([0-9]{1,9})$/#) {
      let age = String(fields.1), write = String(fields.2)
      Logger(subsystem: "io.github.vzts.aphonemirroring", category: "frames")
        .info("Android mean capture-to-encoder-output us=\(age, privacy: .public) write us=\(write, privacy: .public)")
      return
    }
    // Keep diagnostics in memory for launch failure handling.
    serverLines.append(String(line.prefix(4096)))
    if serverLines.count > 60 { serverLines.removeFirst() }
  }

  /// The server emits "New display: 1920x1080/180 (id=7)" at INFO
  /// level. Only this session's shell knows which display belongs to it.
  public func virtualDisplayID() async throws -> Int? {
    // The ADB log and video handshakes use different connections. Usually
    // the line is already available when the first video packet arrives.
    for _ in 0..<30 {
      try Task.checkCancellation()
      if let reportedDisplayID { return reportedDisplayID }
      if serverEnded { break }
      try await Task.sleep(for: .milliseconds(50))
    }
    return reportedDisplayID
  }

  static func displayID(in lines: [String]) -> Int? {
    for line in lines.reversed() {
      if let match = line.firstMatch(of: #/New display: [0-9]+x[0-9]+/[0-9]+ \(id=([0-9]+)\)/#),
         let id = Int(match.1), id > 0 { return id }
    }
    return nil
  }

  struct VideoMetadata: Sendable {
    let deviceName: String
    let width: UInt32
    let height: UInt32
    let lanes: Int
    let adaptive: Bool
    let phoneCursor: Bool
  }

  /// A connected server can stall before producing its first session packet.
  /// Bound the handshake separately from the listener's accept timeout.
  static func readVideoMetadata(_ connection: NWConnection, expectedCodec: String,
                                timeout: Duration = .seconds(10)) async throws -> VideoMetadata {
    // Until the first session packet is verified, the handshake owns the
    // socket. Cancellation can race an invalid reply or deadline.
    let pending = OSAllocatedUnfairLock<NWConnection?>(initialState: connection)
    let abandon: @Sendable () -> Void = {
      pending.withLock { socket in
        socket?.cancel()
        socket = nil
      }
    }
    do {
      let failure = DroidMirroringError.scrcpyProtocol("timeout waiting for video metadata")
      return try await withTimeout(timeout, error: failure) {
        try await withTaskCancellationHandler {
          try await readHeader(connection, expectedCodec: expectedCodec)
        } onCancel: { abandon() }
      }
    } catch {
      abandon()
      throw error
    }
  }

  private static func readHeader(_ connection: NWConnection, expectedCodec: String) async throws -> VideoMetadata {
    let header = try await connection.readExactly(68)
    let name = String(decoding: header.prefix(64).prefix(while: { $0 != 0 }), as: UTF8.self)
    let codec = String(decoding: header.suffix(4).drop(while: { $0 == 0 }), as: UTF8.self)
    guard codec == expectedCodec else {
      throw DroidMirroringError.scrcpyProtocol("unexpected video codec for \(expectedCodec)")
    }
    let session = try await connection.readExactly(12)
    let flags: UInt32 = session.bigEndian()
    let width: UInt32 = session.bigEndian(at: 4)
    let height: UInt32 = session.bigEndian(at: 8)
    guard flags & 0x8000_0000 != 0, width > 0, height > 0,
          width <= UInt16.max, height <= UInt16.max else {
      throw DroidMirroringError.scrcpyProtocol("invalid video session packet")
    }
    // Only the two aPhone markers can opt in. Unknown stock flags must
    // never cause an unsupported message to reach the control channel.
    let marker = flags & 0xfeff_ff00
    let adaptive = marker == 0x8041_5100
    let lanes = adaptive || marker == 0x8041_5000 ? Int((flags & 0xfe) >> 1) : 1
    guard (1...4).contains(lanes), !adaptive || lanes == 4 else {
      throw DroidMirroringError.scrcpyProtocol("invalid video lane count")
    }
    let cursor = (adaptive || marker == 0x8041_5000) && flags & 0x0100_0000 != 0
    return VideoMetadata(deviceName: name, width: width, height: height, lanes: lanes,
                         adaptive: adaptive, phoneCursor: cursor)
  }
}
