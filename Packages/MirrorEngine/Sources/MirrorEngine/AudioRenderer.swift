import Foundation
import AudioToolbox
import AVFoundation
import CoreAudio
import CoreMedia
import os
import ScrcpyClient
import SharedModels

private let log = Logger(subsystem: "io.github.vzts.aphonemirroring", category: "audio")

/// Decodes compressed audio packets (Opus / AAC / FLAC / raw) from scrcpy-server
/// and plays them through `AVAudioEngine` as non-interleaved Float32 stereo at 48 kHz.
///
/// Thread model: `feed(packet:isConfig:pts:)` is called from the MirrorSession
/// receive task. Internally serialised via a single AudioConverterRef + a
/// dedicated AVAudioPlayerNode; AVAudioEngine handles its own playout thread.
public final class AudioRenderer: @unchecked Sendable {
  private let codec: ScrcpyClient.AudioCodec
  private let channels: UInt32 = 2

  private var converter: AudioConverterRef?
  private var inAsbd: AudioStreamBasicDescription
  private var outAsbd: AudioStreamBasicDescription
  private var magicCookie: Data?

  private let engine = AVAudioEngine()
  private let player = AVAudioPlayerNode()
  private let outputFormat: AVAudioFormat
  private var engineStarted = false
  private var retryAfter: ContinuousClock.Instant?
  // Keep the player close to live video after a network burst. Count PCM
  // consumed by the graph independently of Bluetooth output latency.
  private var queuedFrames = OSAllocatedUnfairLock(initialState: 0)
  static let queueLimit = 48_000 / 4  // 250 ms at the negotiated sample rate
  private static let needsMoreInput: OSStatus = 0x77616974 // 'wait'

  /// True while paused — `feed()` drops packets so the buffer queue doesn't
  /// grow and old audio doesn't burst out on resume.
  private var isPaused = false

  /// The lock serializes engine, converter and player state between the
  /// receiver, the window controls and the route change queue.
  private let engineLock = NSLock()
  private let routeQueue = DispatchQueue(label: "io.github.vzts.aphonemirroring.audio-route")
  private var routeObserver: NSObjectProtocol?
  private var defaultOutputListener: AudioObjectPropertyListenerBlock?
  /// Only touched on `routeQueue`.
  private var pendingRestart: DispatchWorkItem?

  // Per-call state for the AudioConverter input callback.
  private var pendingPacket: Data?
  private var pendingPacketConsumed = false
  private var scratch: UnsafeMutableRawBufferPointer?
  // The converter can read the description after the callback returns.
  private let packetDesc: UnsafeMutablePointer<AudioStreamPacketDescription>

  public init(codec: ScrcpyClient.AudioCodec) throws {
    self.codec = codec
    self.inAsbd = Self.makeInputASBD(codec: codec, sampleRate: 48000, channels: 2)
    self.outAsbd = Self.makeOutputASBD(sampleRate: 48000, channels: 2)
    // AVAudioEngine.mainMixerNode only accepts non-interleaved Float32 — its
    // bus rejects interleaved with error -10868. So we decode straight into
    // the player's preferred deinterleaved layout: one buffer per channel.
    guard let fmt = AVAudioFormat(
      commonFormat: .pcmFormatFloat32,
      sampleRate: 48000,
      channels: 2,
      interleaved: false
    ) else {
      throw DroidMirroringError.decoder("AVAudioFormat init failed")
    }
    self.outputFormat = fmt
    packetDesc = .allocate(capacity: 1)
    packetDesc.initialize(to: AudioStreamPacketDescription())
    engine.attach(player)
    engine.connect(player, to: engine.mainMixerNode, format: outputFormat)
  }

  deinit {
    stopObservingOutput()
    if let c = converter { AudioConverterDispose(c) }
    packetDesc.deinitialize(count: 1)
    packetDesc.deallocate()
    scratch?.deallocate()
  }

  public func start() {
    engineLock.lock(); defer { engineLock.unlock() }
    startEngine()
  }

  /// Call with `engineLock` held.
  private func startEngine() {
    guard !engineStarted, retryAfter.map({ $0 <= .now }) ?? true else { return }
    do {
      try engine.start()
      if !isPaused { player.play() }
      engineStarted = true
      retryAfter = nil
      observeOutput()
    } catch {
      // Do not retry at audio packet frequency while no route is available.
      retryAfter = .now.advanced(by: .seconds(1))
      log.error("engine start failed: \(error.localizedDescription, privacy: .public)")
    }
  }

  public func stop() {
    engineLock.lock(); defer { engineLock.unlock() }
    stopObservingOutput()
    retryAfter = nil
    if engineStarted {
      clearPlayback()
      engine.stop()
      engineStarted = false
    }
    if let c = converter {
      AudioConverterDispose(c)
      converter = nil
    }
    scratch?.deallocate()
    scratch = nil
    pendingPacket = nil
  }

  /// Pause playback without tearing down the engine.  Packets keep arriving
  /// from scrcpy but are silently discarded until `resume()` is called.
  public func pause() {
    engineLock.lock(); defer { engineLock.unlock() }
    isPaused = true
    if engineStarted { clearPlayback() }
  }

  private func clearPlayback() {
    player.stop()
    // Late completions from the old queue must not debit a new one.
    queuedFrames = OSAllocatedUnfairLock(initialState: 0)
  }

  public func resume() {
    engineLock.lock(); defer { engineLock.unlock() }
    isPaused = false
    if !engineStarted { startEngine() }
    else if engine.isRunning, !player.isPlaying { player.play() }
  }

  // MARK: output changes

  /// macOS stops the engine when the output's format changes (AirPods
  /// connecting, a new sample rate) and says so with a configuration change.
  /// Switching to a device with the same format may not say anything, so the
  /// default output device is watched as well. Either way playback restarts
  /// on the current default output; without this it stayed silent until the
  /// mirror was reopened.
  private func observeOutput() {
    guard routeObserver == nil else { return }
    routeObserver = NotificationCenter.default.addObserver(
      forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
    ) { [weak self] _ in
      self?.scheduleOutputRestart("configuration change")
    }
    var address = Self.defaultOutputAddress
    let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
      self?.scheduleOutputRestart("default output changed")
    }
    if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, routeQueue, listener) == noErr {
      defaultOutputListener = listener
    }
  }

  private func stopObservingOutput() {
    if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
    routeObserver = nil
    if let listener = defaultOutputListener {
      var address = Self.defaultOutputAddress
      AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, routeQueue, listener)
    }
    defaultOutputListener = nil
  }

  /// Both signals can fire for one change, and devices settle over a few
  /// hundred milliseconds; restart once, after they stop.
  private func scheduleOutputRestart(_ reason: String) {
    routeQueue.async { [weak self] in
      guard let self else { return }
      self.pendingRestart?.cancel()
      let work = DispatchWorkItem { [weak self] in self?.restartOnCurrentOutput(reason) }
      self.pendingRestart = work
      self.routeQueue.asyncAfter(deadline: .now() + 0.2, execute: work)
    }
  }

  private func restartOnCurrentOutput(_ reason: String) {
    engineLock.lock(); defer { engineLock.unlock() }
    guard engineStarted else { return }
    // Audio queued for the old output would only play late now.
    clearPlayback()
    engine.stop()
    if let device = Self.defaultOutputDevice() {
      try? engine.outputNode.auAudioUnit.setDeviceID(device)
    }
    do {
      try engine.start()
      if !isPaused { player.play() }
      log.notice("audio output changed (\(reason, privacy: .public)); playback restarted")
    } catch {
      // The next packet tries again.
      engineStarted = false
      log.error("restart after output change failed: \(error.localizedDescription, privacy: .public)")
    }
  }

  private static var defaultOutputAddress: AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDefaultOutputDevice,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
  }

  private static func defaultOutputDevice() -> AudioDeviceID? {
    var address = defaultOutputAddress
    var device = AudioDeviceID(0)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
    return status == noErr && device != 0 ? device : nil
  }

  // MARK: testing

  var scheduledFrameCount: Int { engineLock.withLock { queuedFrames.withLock { $0 } } }
  var isEngineRunning: Bool { engine.isRunning }
  var isPlayerPlaying: Bool { player.isPlaying }
  var outputDeviceForTesting: AudioDeviceID { engine.outputNode.auAudioUnit.deviceID }

  /// What macOS does on an output change: stop the engine, then announce it.
  func simulateOutputChangeForTesting() {
    engine.stop()
    NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
  }

  /// Feed one packet from scrcpy. Config packets carry codec extradata.
  public func feed(packet: Data, isConfig: Bool, pts: CMTime) throws {
    engineLock.lock(); defer { engineLock.unlock() }
    // Configuration packets can arrive during a pause. The next data
    // packet must use the new configuration when playback resumes.
    if isConfig {
      magicCookie = packet
      if let c = converter {
        AudioConverterDispose(c)
        converter = nil
      }
      return
    }
    guard !isPaused else { return }
    if !engineStarted { startEngine() }
    guard engineStarted, engine.isRunning, let pcm = try decode(packet) else { return }
    let frames = Int(pcm.frameLength)
    let interrupted = queuedFrames.withLock { $0 > 0 && $0 + frames > Self.queueLimit }
    if interrupted { queuedFrames = OSAllocatedUnfairLock(initialState: 0) }
    queuedFrames.withLock { $0 += frames }
    player.scheduleBuffer(pcm, at: nil, options: interrupted ? .interrupts : [],
                          completionCallbackType: .dataConsumed) { [queuedFrames] _ in
      queuedFrames.withLock { $0 -= frames }
    }
  }

  // MARK: converter

  private func makeConverter() throws {
    var conv: AudioConverterRef?
    let status = AudioConverterNew(&inAsbd, &outAsbd, &conv)
    guard status == noErr, let c = conv else {
      throw DroidMirroringError.decoder("AudioConverterNew status=\(status)")
    }
    if let cookie = magicCookie, !cookie.isEmpty {
      _ = cookie.withUnsafeBytes { buf -> OSStatus in
        AudioConverterSetProperty(
          c, kAudioConverterDecompressionMagicCookie,
          UInt32(cookie.count), buf.baseAddress!)
      }
    }
    converter = c
  }

  // MARK: decode

  func decodePacket(_ packet: Data) throws -> AVAudioPCMBuffer? {
    try engineLock.withLock { try decode(packet) }
  }

  private func decode(_ packet: Data) throws -> AVAudioPCMBuffer? {
    guard !packet.isEmpty else { return nil }
    if codec == .raw, packet.count % Int(inAsbd.mBytesPerFrame) != 0 {
      throw DroidMirroringError.decoder("incomplete PCM frame")
    }
    if converter == nil { try makeConverter() }
    guard let conv = converter else { return nil }
    pendingPacket = packet
    defer { pendingPacket = nil }
    pendingPacketConsumed = false

    // Opus @ 48 k can emit up to 120 ms = 5760 frames per packet.
    let maxFramesPerPacket: UInt32 = codec == .raw ? UInt32(packet.count) / inAsbd.mBytesPerFrame : 5760
    guard let pcm = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: maxFramesPerPacket) else {
      throw DroidMirroringError.decoder("AVAudioPCMBuffer alloc failed")
    }
    // AVAudioPCMBuffer already owns a properly sized two-channel buffer
    // list. No separate AudioBufferList allocation is needed per packet.
    pcm.frameLength = maxFramesPerPacket
    var ioOutputDataPackets: UInt32 = maxFramesPerPacket
    let ctx = Unmanaged.passUnretained(self).toOpaque()
    let status = AudioConverterFillComplexBuffer(
      conv, audioInputCallback, ctx,
      &ioOutputDataPackets,
      pcm.mutableAudioBufferList,
      nil
    )
    // A temporary input shortage still returns the PCM decoded so far.
    if status != noErr && status != Self.needsMoreInput {
      print("[audio] AudioConverterFillComplexBuffer status=\(status)")
      return nil
    }
    if ioOutputDataPackets == 0 { return nil }
    pcm.frameLength = ioOutputDataPackets

    return pcm
  }

  fileprivate func provideInputPacket(
    ioNumberDataPackets: UnsafeMutablePointer<UInt32>,
    ioData: UnsafeMutablePointer<AudioBufferList>,
    outDataPacketDescription: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?
  ) -> OSStatus {
    guard !pendingPacketConsumed, let packet = pendingPacket else {
      // Zero packets with noErr means permanent EOF. Each network packet
      // arrives in a separate feed() call, so keep the decoder open.
      ioNumberDataPackets.pointee = 0
      return Self.needsMoreInput
    }
    let count = packet.count

    // AudioConverter may retain the input until its next request. Reuse
    // storage between calls, growing it only for larger packets.
    if (scratch?.count ?? 0) < count {
      scratch?.deallocate()
      scratch = .allocate(byteCount: count, alignment: MemoryLayout<UInt32>.alignment)
    }
    guard let bytes = scratch?.baseAddress else { return kAudio_ParamError }
    packet.copyBytes(to: bytes.assumingMemoryBound(to: UInt8.self), count: count)

    // Safe access to ioData via the Swift wrapper — handles the alignment
    // padding between mNumberBuffers and mBuffers correctly on every arch.
    let abl = UnsafeMutableAudioBufferListPointer(ioData)
    abl.unsafeMutablePointer.pointee.mNumberBuffers = 1
    abl[0] = AudioBuffer(
      mNumberChannels: channels,
      mDataByteSize: UInt32(count),
      mData: bytes
    )
    // A compressed buffer is one packet. Interleaved PCM contains one
    // packet per stereo sample, with no variable-length packet descriptor.
    ioNumberDataPackets.pointee = codec == .raw ? UInt32(count) / inAsbd.mBytesPerPacket : 1

    if codec == .raw {
      outDataPacketDescription?.pointee = nil
    } else if let outDesc = outDataPacketDescription {
      packetDesc.pointee.mStartOffset = 0
      packetDesc.pointee.mVariableFramesInPacket = 0
      packetDesc.pointee.mDataByteSize = UInt32(count)
      outDesc.pointee = packetDesc
    }

    pendingPacketConsumed = true
    return noErr
  }

  // MARK: ASBD builders

  private static func makeInputASBD(codec: ScrcpyClient.AudioCodec, sampleRate: Double, channels: UInt32) -> AudioStreamBasicDescription {
    var asbd = AudioStreamBasicDescription()
    asbd.mSampleRate = sampleRate
    asbd.mChannelsPerFrame = channels
    asbd.mFramesPerPacket = 0
    asbd.mBytesPerPacket = 0
    asbd.mBytesPerFrame = 0
    asbd.mBitsPerChannel = 0
    asbd.mFormatFlags = 0
    switch codec {
    case .opus:
      asbd.mFormatID = kAudioFormatOpus
      asbd.mFramesPerPacket = 960
    case .aac:
      asbd.mFormatID = kAudioFormatMPEG4AAC
      asbd.mFramesPerPacket = 1024
    case .flac:
      asbd.mFormatID = kAudioFormatFLAC
    case .raw:
      asbd.mFormatID = kAudioFormatLinearPCM
      asbd.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked
      asbd.mFramesPerPacket = 1
      asbd.mBitsPerChannel = 16
      asbd.mBytesPerFrame = 2 * channels
      asbd.mBytesPerPacket = asbd.mBytesPerFrame
    }
    return asbd
  }

  /// Non-interleaved Float32, one buffer per channel — matches AVAudioEngine's
  /// preferred bus format. Per Apple's docs, the ASBD for non-interleaved
  /// describes a single channel: bytes-per-frame == 4, channels-per-frame keeps
  /// the channel count, and the kAudioFormatFlagIsNonInterleaved flag tells the
  /// converter how to lay out the AudioBufferList.
  private static func makeOutputASBD(sampleRate: Double, channels: UInt32) -> AudioStreamBasicDescription {
    var asbd = AudioStreamBasicDescription()
    asbd.mSampleRate = sampleRate
    asbd.mFormatID = kAudioFormatLinearPCM
    asbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved
    asbd.mFramesPerPacket = 1
    asbd.mChannelsPerFrame = channels
    asbd.mBitsPerChannel = 32
    asbd.mBytesPerFrame = 4         // single channel byte stride
    asbd.mBytesPerPacket = 4
    return asbd
  }
}

private func audioInputCallback(
  inAudioConverter: AudioConverterRef,
  ioNumberDataPackets: UnsafeMutablePointer<UInt32>,
  ioData: UnsafeMutablePointer<AudioBufferList>,
  outDataPacketDescription: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?,
  inUserData: UnsafeMutableRawPointer?
) -> OSStatus {
  guard let inUserData else {
    ioNumberDataPackets.pointee = 0
    return noErr
  }
  let renderer = Unmanaged<AudioRenderer>.fromOpaque(inUserData).takeUnretainedValue()
  return renderer.provideInputPacket(
    ioNumberDataPackets: ioNumberDataPackets,
    ioData: ioData,
    outDataPacketDescription: outDataPacketDescription
  )
}
