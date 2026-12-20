import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox
import os
import SharedModels

private let log = Logger(subsystem: "io.github.vzts.aphonemirroring", category: "decoder")

/// Hardware H.264/H.265 decoder backed by VideoToolbox.
/// Consumes Annex-B NAL packets from scrcpy-server, emits CVPixelBuffers.
///
/// A failed picture doesn't end decoding. The decoder drops its session if
/// it has to, skips pictures until the next key frame (they would decode
/// against missing references) and says so through `FeedResult`, so the
/// caller can ask the encoder for that key frame instead of waiting for it.
public final class VTDecoder: @unchecked Sendable {
  public enum Codec: Sendable { case h264, h265 }

  public enum FeedResult: Sendable, Equatable {
    /// Taken: a parameter set, or a picture handed to VideoToolbox.
    case accepted
    /// Dropped while waiting for a key frame, or empty.
    case skipped
    /// Decoding failed. Nothing more decodes until a key frame arrives.
    case needsKeyframe
  }

  public typealias FrameHandler = @Sendable (CVPixelBuffer, CMTime) -> Void

  private let codec: Codec
  private let onFrame: FrameHandler

  // Session creation, decoder input and invalidation share one lock. Output
  // callbacks never take it: VideoToolbox may flush them during reset.
  private let inputLock = NSLock()
  private var formatDescription: CMVideoFormatDescription?
  private var session: VTDecompressionSession?

  // HEVC parameter sets — wait until we have all three before building the format.
  private var vps: Data?
  private var sps: Data?
  private var pps: Data?

  public private(set) var isAwaitingKeyframe: Bool {
    get { output.withLock { $0.waiting } }
    set { output.withLock { $0.waiting = newValue } }
  }

  /// Written on VideoToolbox's output thread, read by `feed`.
  private struct OutputState {
    var failure: OSStatus?
    var decoded: UInt64 = 0
    var waiting = false
  }
  private let output = OSAllocatedUnfairLock(initialState: OutputState())

  /// Pictures VideoToolbox has delivered so far.
  public var decodedFrameCount: UInt64 { output.withLock { $0.decoded } }

  public init(codec: Codec, onFrame: @escaping FrameHandler) {
    self.codec = codec
    self.onFrame = onFrame
  }

  deinit {
    dropSession()
  }

  /// Feed an Annex-B encoded packet. May contain parameter sets (config packet)
  /// or a coded picture. Decoded frames are delivered via `onFrame`.
  @discardableResult
  public func feed(packet: Data, pts: CMTime, isConfig: Bool, isKeyframe: Bool = false) throws -> FeedResult {
    inputLock.lock()
    defer { inputLock.unlock() }
    if isConfig {
      ingestParameterSets(NALU.split(annexB: packet))
      return .accepted
    }
    if let status = output.withLock({ state in defer { state.failure = nil }; return state.failure }) {
      // A picture already in flight failed; later ones depend on it.
      log.error("decode failed in flight (\(status)); waiting for a key frame")
      fail()
      if !isKeyframe { return .needsKeyframe }
    }
    if isAwaitingKeyframe, !isKeyframe { return .skipped }

    do {
      try ensureSession()
    } catch {
      log.error("decoder setup failed: \(error.localizedDescription, privacy: .public)")
      fail()
      return .needsKeyframe
    }
    guard let format = formatDescription, let session = session else { return .skipped }
    guard let sampleBuffer = try makeSampleBuffer(annexB: packet, pts: pts, format: format) else {
      return .skipped
    }
    var flagsOut: VTDecodeInfoFlags = []
    let status = VTDecompressionSessionDecodeFrame(
      session,
      sampleBuffer: sampleBuffer,
      flags: [._EnableAsynchronousDecompression],
      frameRefcon: nil,
      infoFlagsOut: &flagsOut
    )
    guard status == noErr else {
      // kVTInvalidSessionErr after sleep or a GPU change, a decoder
      // malfunction or bad data: a fresh session from the next key frame.
      log.error("VTDecompressionSessionDecodeFrame status=\(status); waiting for a key frame")
      fail()
      return .needsKeyframe
    }
    if isKeyframe { isAwaitingKeyframe = false }
    return .accepted
  }

  /// Drop session + parameter sets. Next config packet rebuilds everything.
  public func reset() {
    inputLock.lock()
    defer { inputLock.unlock() }
    dropSession()
    formatDescription = nil
    vps = nil; sps = nil; pps = nil
    isAwaitingKeyframe = false
    output.withLock { $0.failure = nil }
  }

  /// Blocks until every picture handed to VideoToolbox has been delivered.
  public func waitForPendingFrames() {
    inputLock.lock()
    defer { inputLock.unlock() }
    if let session { VTDecompressionSessionWaitForAsynchronousFrames(session) }
  }

  // MARK: failure

  private func fail() {
    dropSession()
    isAwaitingKeyframe = true
  }

  /// Lets frames already in flight finish before the session goes, so no
  /// output callback can arrive for a session that no longer exists.
  private func dropSession() {
    guard let s = session else { return }
    session = nil
    VTDecompressionSessionWaitForAsynchronousFrames(s)
    VTDecompressionSessionInvalidate(s)
    output.withLock { $0.failure = nil }
  }

  /// A picture in flight failed (output callback). Also used by tests.
  func outputFailed(_ status: OSStatus) {
    output.withLock { $0.failure = status }
  }

  /// What the system does to a session on sleep/wake or a GPU change: the
  /// session object stays, but every call on it now fails.
  func invalidateSessionForTesting() {
    inputLock.lock()
    defer { inputLock.unlock() }
    if let session { VTDecompressionSessionInvalidate(session) }
  }

  // MARK: parameter sets

  private func ingestParameterSets(_ nalus: [Data]) {
    switch codec {
    case .h265:
      for nal in nalus {
        switch NALU.hevcType(of: nal) {
        case NALU.HEVCType.vpsNut.rawValue: vps = nal
        case NALU.HEVCType.spsNut.rawValue: sps = nal
        case NALU.HEVCType.ppsNut.rawValue: pps = nal
        default: break
        }
      }
    case .h264:
      for nal in nalus {
        switch NALU.avcType(of: nal) {
        case NALU.AVCType.sps.rawValue: sps = nal
        case NALU.AVCType.pps.rawValue: pps = nal
        default: break
        }
      }
    }
    formatDescription = nil
    dropSession()
  }

  private func ensureSession() throws {
    if session != nil { return }
    if formatDescription == nil {
      formatDescription = try buildFormatDescription()
    }
    guard let format = formatDescription else { return }
    let attrs: [CFString: Any] = [
      kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
      kCVPixelBufferMetalCompatibilityKey: true,
      kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
    ]
    var session: VTDecompressionSession?
    var callbacks = VTDecompressionOutputCallbackRecord(
      decompressionOutputCallback: vtCallback,
      decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque()
    )
    let status = VTDecompressionSessionCreate(
      allocator: nil,
      formatDescription: format,
      decoderSpecification: nil,
      imageBufferAttributes: attrs as CFDictionary,
      outputCallback: &callbacks,
      decompressionSessionOut: &session
    )
    guard status == noErr, let s = session else {
      throw DroidMirroringError.decoder("VTDecompressionSessionCreate status=\(status)")
    }
    VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
    self.session = s
  }

  private func buildFormatDescription() throws -> CMVideoFormatDescription {
    var format: CMVideoFormatDescription?
    let status: OSStatus
    switch codec {
    case .h265:
      guard let vps, let sps, let pps else {
        throw DroidMirroringError.decoder("HEVC parameter sets incomplete")
      }
      status = Self.withParameterSets([vps, sps, pps]) { pointers, sizes, count in
        CMVideoFormatDescriptionCreateFromHEVCParameterSets(
          allocator: nil, parameterSetCount: count, parameterSetPointers: pointers,
          parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil,
          formatDescriptionOut: &format)
      }
    case .h264:
      guard let sps, let pps else {
        throw DroidMirroringError.decoder("H.264 parameter sets incomplete")
      }
      status = Self.withParameterSets([sps, pps]) { pointers, sizes, count in
        CMVideoFormatDescriptionCreateFromH264ParameterSets(
          allocator: nil, parameterSetCount: count, parameterSetPointers: pointers,
          parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &format)
      }
    }
    guard status == noErr, let format else {
      throw DroidMirroringError.decoder("format creation status=\(status)")
    }
    return format
  }

  /// Pointers into one buffer that outlives the call. A pointer taken from a
  /// bridged `Data` is only valid while that temporary exists, and small
  /// parameter sets (a PPS is a few bytes) are stored inline, so they always
  /// bridge through a temporary.
  private static func withParameterSets<R>(
    _ sets: [Data],
    _ body: (UnsafePointer<UnsafePointer<UInt8>>, UnsafePointer<Int>, Int) -> R
  ) -> R {
    var blob = Data(capacity: sets.reduce(0) { $0 + $1.count })
    var offsets: [Int] = []
    for set in sets {
      offsets.append(blob.count)
      blob.append(set)
    }
    let sizes = sets.map(\.count)
    return blob.withUnsafeBytes { raw in
      let base = raw.bindMemory(to: UInt8.self).baseAddress!
      let pointers = offsets.map { UnsafePointer(base + $0) }
      return pointers.withUnsafeBufferPointer { p in
        sizes.withUnsafeBufferPointer { s in body(p.baseAddress!, s.baseAddress!, sets.count) }
      }
    }
  }

  // MARK: sample buffer construction

  /// Writes the packet's NAL units, length-prefixed, straight into the block
  /// buffer VideoToolbox reads: one copy of the picture.
  private func makeSampleBuffer(annexB packet: Data, pts: CMTime, format: CMVideoFormatDescription) throws -> CMSampleBuffer? {
    try packet.withUnsafeBytes { raw -> CMSampleBuffer? in
      let nals = NALU.ranges(annexB: raw)
      guard !nals.isEmpty, let source = raw.baseAddress else { return nil }
      let length = nals.reduce(0) { $0 + 4 + $1.count }

      var blockBuffer: CMBlockBuffer?
      var status = CMBlockBufferCreateWithMemoryBlock(
        allocator: kCFAllocatorDefault,
        memoryBlock: nil,
        blockLength: length,
        blockAllocator: kCFAllocatorDefault,
        customBlockSource: nil,
        offsetToData: 0,
        dataLength: length,
        flags: kCMBlockBufferAssureMemoryNowFlag,
        blockBufferOut: &blockBuffer
      )
      guard status == noErr, let block = blockBuffer else {
        throw DroidMirroringError.decoder("CMBlockBufferCreate status=\(status)")
      }
      var dataPointer: UnsafeMutablePointer<CChar>?
      status = CMBlockBufferGetDataPointer(
        block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: nil, dataPointerOut: &dataPointer)
      guard status == noErr, let dataPointer else {
        throw DroidMirroringError.decoder("CMBlockBufferGetDataPointer status=\(status)")
      }
      var out = UnsafeMutableRawPointer(dataPointer)
      for range in nals {
        out.storeBytes(of: UInt32(range.count).bigEndian, as: UInt32.self)
        out = out.advanced(by: 4)
        out.copyMemory(from: source.advanced(by: range.lowerBound), byteCount: range.count)
        out = out.advanced(by: range.count)
      }

      var sampleSize = length
      var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
      var sampleBuffer: CMSampleBuffer?
      status = CMSampleBufferCreateReady(
        allocator: kCFAllocatorDefault,
        dataBuffer: block,
        formatDescription: format,
        sampleCount: 1,
        sampleTimingEntryCount: 1,
        sampleTimingArray: &timing,
        sampleSizeEntryCount: 1,
        sampleSizeArray: &sampleSize,
        sampleBufferOut: &sampleBuffer
      )
      guard status == noErr, let sampleBuffer else {
        throw DroidMirroringError.decoder("CMSampleBufferCreate status=\(status)")
      }
      return sampleBuffer
    }
  }

  fileprivate func deliver(_ pixelBuffer: CVPixelBuffer, pts: CMTime) {
    output.withLock { $0.decoded += 1 }
    onFrame(pixelBuffer, pts)
  }
}

private func vtCallback(
  decompressionOutputRefCon: UnsafeMutableRawPointer?,
  sourceFrameRefCon: UnsafeMutableRawPointer?,
  status: OSStatus,
  infoFlags: VTDecodeInfoFlags,
  imageBuffer: CVImageBuffer?,
  presentationTimeStamp: CMTime,
  presentationDuration: CMTime
) {
  guard let ref = decompressionOutputRefCon else { return }
  let decoder = Unmanaged<VTDecoder>.fromOpaque(ref).takeUnretainedValue()
  guard status == noErr else {
    decoder.outputFailed(status)
    return
  }
  // A dropped frame (no image, no error) is not a failure.
  guard let imageBuffer else { return }
  decoder.deliver(imageBuffer, pts: presentationTimeStamp)
}
