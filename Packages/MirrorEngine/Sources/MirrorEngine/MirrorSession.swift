import Foundation
import CoreMedia
import CoreVideo
import os
import ScrcpyClient
import SharedModels

private let log = Logger(subsystem: "io.github.vzts.aphonemirroring", category: "mirror")

/// One mirror session = one scrcpy server + one VideoStream + one VTDecoder + one renderer host.
/// Owns the receive loop; the caller binds a `FrameSink` to draw frames into a window.
@MainActor
public final class MirrorSession {
  public enum State: Sendable, Equatable {
    case idle
    case starting
    case streaming
    case stopping
    case stopped
    case failed(String)
  }

  public typealias FrameSink = @Sendable (CVPixelBuffer, CMTime) -> Void

  // The main actor owns the public session and transitions. Detached loops
  // use only the streams and decoders belonging to their launch.
  public private(set) var state: State = .idle
  /// Reconfiguration signaled by the encoder (rotation or resizing).
  public var onVideoSession: (@Sendable () -> Void)?
  public var onUnexpectedEnd: (@Sendable (String) -> Void)?
  private var stopTask: Task<Void, Never>?
  private var audioPaused = false

  public private(set) var deviceName: String = ""
  public private(set) var dimensions: (width: UInt32, height: UInt32) = (0, 0)
  public private(set) var control: ControlSocketWriter?
  public private(set) var deviceMessageReader: DeviceMessageReader?
  public private(set) var audioEnabled: Bool = false

  /// Pause audio playback on the Mac side.  scrcpy still streams audio packets;
  /// they are silently dropped until `resumeAudio()` is called.
  public func pauseAudio() {
    audioPaused = true
    audioRenderer?.pause()
  }

  /// Resume audio playback on the Mac side after `pauseAudio()`.
  public func resumeAudio() {
    audioPaused = false
    audioRenderer?.resume()
  }

  private let frameSink: FrameSink
  private var launcher: ScrcpyServerLauncher?
  private var stream: VideoStream?
  private var decoder: VTDecoder?
  private var receiveTask: Task<Void, Never>?
  private var audioStream: AudioStream?
  private var audioRenderer: AudioRenderer?
  private var audioTask: Task<Void, Never>?

  public nonisolated init(frameSink: @escaping FrameSink) {
    self.frameSink = frameSink
  }

  public func start(launcher: ScrcpyServerLauncher, options: ScrcpyOptions) async throws {
    await stopTask?.value
    try Task.checkCancellation()
    guard self.launcher == nil else { throw DroidMirroringError.scrcpyProtocol("session already active") }
    guard ["h264", "h265"].contains(options.videoCodec) else {
      throw DroidMirroringError.decoder("unsupported video codec: \(options.videoCodec)")
    }
    state = .starting
    self.launcher = launcher
    let sockets: ScrcpyServerLauncher.Sockets
    do {
      sockets = try await launcher.launch(options)
      try Task.checkCancellation()
      guard self.launcher === launcher else { throw CancellationError() }
    } catch {
      await launcher.stop()
      if self.launcher === launcher {
        self.launcher = nil
        state = .failed(error.localizedDescription)
      }
      throw error
    }
    deviceName = sockets.deviceName
    dimensions = (sockets.videoWidth, sockets.videoHeight)
    if let connection = sockets.control {
      control = sockets.makeControlWriter()
      deviceMessageReader = DeviceMessageReader(connection: connection)
    }

    let codec: VTDecoder.Codec = options.videoCodec == "h264" ? .h264 : .h265
    let stats = ScrcpyOptions.frameStats ? DecodeStatistics() : nil
    let decoder = VTDecoder(codec: codec) { [frameSink] buffer, pts in
      stats?.decoded(pts)
      frameSink(buffer, pts)
    }
    let stream = sockets.makeVideoStream { [weak self, weak launcher] in
      Task { @MainActor in
        guard let self, let launcher, self.launcher === launcher else { return }
        self.onVideoSession?()
      }
    }
    self.decoder = decoder
    self.stream = stream
    state = .streaming
    receiveTask = Task.detached(priority: .userInitiated) { [weak self, control] in
      let reason = await Self.runReceiveLoop(stream: stream, decoder: decoder, control: control, stats: stats)
      if let reason, !Task.isCancelled { await self?.endUnexpectedly(reason, stream: stream) }
    }

    if let connection = sockets.audio {
      let stream = AudioStream(connection: connection)
      audioStream = stream
      audioEnabled = true
      audioTask = Task.detached { [weak self] in
        do {
          let codec = try await stream.readCodecHeader()
          let renderer = try AudioRenderer(codec: codec)
          guard await self?.attach(renderer, stream: stream) == true else { return }
          defer { renderer.stop() }
          renderer.start()
          while !Task.isCancelled {
            let frame = try await stream.nextFrame()
            let pts = CMTime(value: CMTimeValue(frame.pts), timescale: 1_000_000)
            try renderer.feed(packet: frame.payload, isConfig: frame.isConfig, pts: pts)
          }
        } catch {
          await self?.audioEnded(stream, error: error)
        }
      }
    }
  }

  private func attach(_ renderer: AudioRenderer, stream: AudioStream) -> Bool {
    guard audioStream === stream, state == .streaming else { return false }
    if audioPaused { renderer.pause() }
    audioRenderer = renderer
    return true
  }

  private func audioEnded(_ stream: AudioStream, error: Error) {
    guard audioStream === stream else { return }
    log.error("audio loop ended: \(error)")
    audioRenderer = nil
    audioEnabled = false
  }

  public func stop() async {
    if let stopTask { return await stopTask.value }
    guard state != .stopped else { return }
    state = .stopping
    // Detach ownership before the first suspension. Concurrent stops join
    // this teardown, and late callbacks cannot mutate the next session.
    let task = Task.detached { [weak self, receiveTask, audioTask, decoder, launcher] in
      // Closing the launcher's sockets wakes all blocked reads, including
      // both halves of the shared control connection. Join the loops before
      // resetting the decoder or starting another stream.
      await launcher?.stop()
      await receiveTask?.value
      await audioTask?.value
      decoder?.reset()
      await self?.finishStop()
    }
    stopTask = task
    onVideoSession = nil
    receiveTask = nil
    audioTask = nil
    stream = nil
    audioStream = nil
    audioRenderer = nil
    audioEnabled = false
    control = nil
    deviceMessageReader = nil
    decoder = nil
    launcher = nil
    await task.value
  }

  private func finishStop() {
    state = .stopped
    stopTask = nil
  }

  private nonisolated static func runReceiveLoop(stream: VideoStream, decoder: VTDecoder,
                                                control: ControlSocketWriter?, stats: DecodeStatistics?) async -> String? {
    var recovery = KeyframeRecovery()
    var decodedAtRequest: UInt64 = 0
    while !Task.isCancelled {
      let frame: VideoFrame
      do {
        frame = try await stream.nextFrame()
      } catch {
        return "video stream ended: \(error)"
      }
      let pts = CMTime(value: CMTimeValue(frame.pts), timescale: 1_000_000)
      stats?.received(frame, pts: pts)
      let result = (try? decoder.feed(
        packet: frame.payload, pts: pts, isConfig: frame.isConfig, isKeyframe: frame.isKeyframe
      )) ?? .needsKeyframe

      guard result == .needsKeyframe || decoder.isAwaitingKeyframe else {
        if recovery.isRecovering, decoder.decodedFrameCount > decodedAtRequest {
          log.notice("picture recovered")
          recovery.recovered()
        }
        continue
      }
      switch recovery.stalled(now: ProcessInfo.processInfo.systemUptime) {
      case .wait:
        break
      case .requestKeyframe:
        decodedAtRequest = decoder.decodedFrameCount
        if let control {
          log.notice("asking the phone for a key frame")
          control.enqueue(.resetVideo())
        }
      case .restartSession:
        return "the picture didn't recover after key-frame requests"
      }
    }
    return nil
  }

  #if DEBUG
  /// Debug builds only: what sleep/wake or a GPU change does to the decoder.
  public func simulateDecoderInvalidation() {
    decoder?.invalidateSessionForTesting()
  }
  #endif

  private func endUnexpectedly(_ reason: String, stream: VideoStream) {
    guard self.stream === stream, state == .streaming else { return }
    state = .failed(reason)
    log.error("session ended unexpectedly: \(reason, privacy: .private)")
    onUnexpectedEnd?(reason)
  }
}
