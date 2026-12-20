import XCTest
import CoreMedia
import CoreVideo
import VideoToolbox
@testable import MirrorEngine

/// Real VideoToolbox round trips: encode a short stream the way scrcpy-server
/// sends it (Annex-B, a separate config packet, no B-frames), then decode it.
final class VTDecoderRecoveryTests: XCTestCase {
  func test_decodesEveryFrameOfAStream() throws {
    let stream = try EncodedStream(codec: kCMVideoCodecType_H264, frames: 12, keyframesAt: [0])
    // A PPS fits in a Data's inline storage, which only bridges to a pointer
    // through a temporary: the case the parameter-set copy exists for.
    XCTAssertTrue(NALU.split(annexB: stream.config).contains { $0.count <= 14 })

    let decoder = VTDecoder(codec: .h264) { _, _ in }
    XCTAssertEqual(try decoder.feed(packet: stream.config, pts: .invalid, isConfig: true), .accepted)
    for packet in stream.packets {
      XCTAssertEqual(try decoder.feed(packet: packet.data, pts: packet.pts, isConfig: false, isKeyframe: packet.isKeyframe), .accepted)
    }
    decoder.waitForPendingFrames()
    XCTAssertEqual(decoder.decodedFrameCount, 12)
  }

  func test_decodesHEVC() throws {
    guard let stream = try? EncodedStream(codec: kCMVideoCodecType_HEVC, frames: 8, keyframesAt: [0]) else {
      throw XCTSkip("no HEVC encoder on this Mac")
    }
    let decoder = VTDecoder(codec: .h265) { _, _ in }
    try decoder.feed(packet: stream.config, pts: .invalid, isConfig: true)
    for packet in stream.packets {
      XCTAssertEqual(try decoder.feed(packet: packet.data, pts: packet.pts, isConfig: false, isKeyframe: packet.isKeyframe), .accepted)
    }
    decoder.waitForPendingFrames()
    XCTAssertEqual(decoder.decodedFrameCount, 8)
  }

  /// Sleep/wake or a GPU change invalidates the session under the decoder.
  /// It must skip to the next key frame and carry on, not stop for good.
  func test_invalidatedSession_resumesAtTheNextKeyframe() throws {
    let stream = try EncodedStream(codec: kCMVideoCodecType_H264, frames: 20, keyframesAt: [0, 10])
    let decoder = VTDecoder(codec: .h264) { _, _ in }
    try decoder.feed(packet: stream.config, pts: .invalid, isConfig: true)
    for packet in stream.packets[0..<5] {
      XCTAssertEqual(try decoder.feed(packet: packet.data, pts: packet.pts, isConfig: false, isKeyframe: packet.isKeyframe), .accepted)
    }
    decoder.waitForPendingFrames()
    XCTAssertEqual(decoder.decodedFrameCount, 5)

    decoder.invalidateSessionForTesting()
    let p5 = stream.packets[5]
    XCTAssertEqual(try decoder.feed(packet: p5.data, pts: p5.pts, isConfig: false, isKeyframe: false), .needsKeyframe)
    XCTAssertTrue(decoder.isAwaitingKeyframe)
    for packet in stream.packets[6..<10] {
      XCTAssertEqual(try decoder.feed(packet: packet.data, pts: packet.pts, isConfig: false, isKeyframe: false), .skipped)
    }
    for packet in stream.packets[10...] {
      XCTAssertEqual(try decoder.feed(packet: packet.data, pts: packet.pts, isConfig: false, isKeyframe: packet.isKeyframe), .accepted)
    }
    XCTAssertFalse(decoder.isAwaitingKeyframe)
    decoder.waitForPendingFrames()
    XCTAssertEqual(decoder.decodedFrameCount, 15)
  }

  /// A picture that fails in the output callback poisons the ones after it.
  func test_failureInFlight_waitsForTheNextKeyframe() throws {
    let stream = try EncodedStream(codec: kCMVideoCodecType_H264, frames: 8, keyframesAt: [0, 4])
    let decoder = VTDecoder(codec: .h264) { _, _ in }
    try decoder.feed(packet: stream.config, pts: .invalid, isConfig: true)
    for packet in stream.packets[0..<2] {
      try decoder.feed(packet: packet.data, pts: packet.pts, isConfig: false, isKeyframe: packet.isKeyframe)
    }
    decoder.waitForPendingFrames()

    decoder.outputFailed(kVTVideoDecoderBadDataErr)
    let p2 = stream.packets[2]
    XCTAssertEqual(try decoder.feed(packet: p2.data, pts: p2.pts, isConfig: false, isKeyframe: false), .needsKeyframe)
    let p3 = stream.packets[3]
    XCTAssertEqual(try decoder.feed(packet: p3.data, pts: p3.pts, isConfig: false, isKeyframe: false), .skipped)
    for packet in stream.packets[4...] {
      XCTAssertEqual(try decoder.feed(packet: packet.data, pts: packet.pts, isConfig: false, isKeyframe: packet.isKeyframe), .accepted)
    }
    decoder.waitForPendingFrames()
    XCTAssertEqual(decoder.decodedFrameCount, 6)
  }

  /// A new config packet (encoder restart after RESET_VIDEO) rebuilds the
  /// session; the key frame after it decodes.
  func test_newConfigPacket_rebuildsTheSession() throws {
    let stream = try EncodedStream(codec: kCMVideoCodecType_H264, frames: 6, keyframesAt: [0, 3])
    let decoder = VTDecoder(codec: .h264) { _, _ in }
    try decoder.feed(packet: stream.config, pts: .invalid, isConfig: true)
    for packet in stream.packets[0..<3] {
      try decoder.feed(packet: packet.data, pts: packet.pts, isConfig: false, isKeyframe: packet.isKeyframe)
    }
    decoder.waitForPendingFrames()
    XCTAssertEqual(try decoder.feed(packet: stream.config, pts: .invalid, isConfig: true), .accepted)
    for packet in stream.packets[3...] {
      XCTAssertEqual(try decoder.feed(packet: packet.data, pts: packet.pts, isConfig: false, isKeyframe: packet.isKeyframe), .accepted)
    }
    decoder.waitForPendingFrames()
    XCTAssertEqual(decoder.decodedFrameCount, 6)
  }

  func test_pictureBeforeAnyConfig_asksForAKeyframe() throws {
    let stream = try EncodedStream(codec: kCMVideoCodecType_H264, frames: 1, keyframesAt: [0])
    let decoder = VTDecoder(codec: .h264) { _, _ in }
    let p0 = stream.packets[0]
    XCTAssertEqual(try decoder.feed(packet: p0.data, pts: p0.pts, isConfig: false, isKeyframe: true), .needsKeyframe)
  }

  func test_emptyPacket_isSkippedWithoutAFailure() throws {
    let stream = try EncodedStream(codec: kCMVideoCodecType_H264, frames: 1, keyframesAt: [0])
    let decoder = VTDecoder(codec: .h264) { _, _ in }
    try decoder.feed(packet: stream.config, pts: .invalid, isConfig: true)
    XCTAssertEqual(try decoder.feed(packet: Data(), pts: .zero, isConfig: false), .skipped)
    XCTAssertFalse(decoder.isAwaitingKeyframe)
  }
}

final class KeyframeRecoveryTests: XCTestCase {
  func test_asksAtOnce_thenPacesRetries_thenGivesUp() {
    var recovery = KeyframeRecovery(retryInterval: 1, requestsBeforeRestart: 3)
    XCTAssertEqual(recovery.stalled(now: 10), .requestKeyframe)
    XCTAssertEqual(recovery.stalled(now: 10.5), .wait)
    XCTAssertEqual(recovery.stalled(now: 11.0), .requestKeyframe)
    XCTAssertEqual(recovery.stalled(now: 12.0), .requestKeyframe)
    XCTAssertEqual(recovery.stalled(now: 12.9), .wait)
    XCTAssertEqual(recovery.stalled(now: 13.0), .restartSession)
  }

  func test_recovered_startsOver() {
    var recovery = KeyframeRecovery(retryInterval: 1, requestsBeforeRestart: 2)
    _ = recovery.stalled(now: 0)
    _ = recovery.stalled(now: 1)
    XCTAssertTrue(recovery.isRecovering)
    recovery.recovered()
    XCTAssertFalse(recovery.isRecovering)
    XCTAssertEqual(recovery.stalled(now: 1.1), .requestKeyframe)
  }
}

// MARK: - encoder

private struct EncodedStream {
  struct Packet { let data: Data; let isKeyframe: Bool; let pts: CMTime }
  let config: Data
  let packets: [Packet]

  init(codec: CMVideoCodecType, frames: Int, keyframesAt: Set<Int>, width: Int32 = 320, height: Int32 = 240) throws {
    var session: VTCompressionSession?
    var status = VTCompressionSessionCreate(
      allocator: nil, width: width, height: height, codecType: codec,
      encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
      outputCallback: nil, refcon: nil, compressionSessionOut: &session)
    guard status == noErr, let session else { throw Failure("VTCompressionSessionCreate \(status)") }
    defer { VTCompressionSessionInvalidate(session) }
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 10_000 as CFNumber)

    let collected = Collected()
    for index in 0..<frames {
      let pixels = try Self.solidFrame(width: Int(width), height: Int(height), shade: UInt8(30 + index * 9 % 200))
      let pts = CMTime(value: CMTimeValue(index), timescale: 30)
      let properties = keyframesAt.contains(index)
        ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary : nil
      status = VTCompressionSessionEncodeFrame(
        session, imageBuffer: pixels, presentationTimeStamp: pts, duration: .invalid,
        frameProperties: properties, infoFlagsOut: nil
      ) { status, _, sample in
        if status == noErr, let sample { collected.append(sample) }
      }
      guard status == noErr else { throw Failure("encode \(status)") }
    }
    VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)

    let samples = collected.samples
    guard samples.count == frames, let format = CMSampleBufferGetFormatDescription(samples[0]) else {
      throw Failure("encoded \(samples.count) of \(frames)")
    }
    config = try Self.annexBParameterSets(format, codec: codec)
    packets = try samples.map { sample in
      Packet(data: try Self.annexB(sample), isKeyframe: Self.isKeyframe(sample),
             pts: CMSampleBufferGetPresentationTimeStamp(sample))
    }
  }

  private final class Collected: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [CMSampleBuffer] = []
    func append(_ sample: CMSampleBuffer) { lock.lock(); list.append(sample); lock.unlock() }
    var samples: [CMSampleBuffer] { lock.lock(); defer { lock.unlock() }; return list }
  }

  struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
  }

  private static let startCode: [UInt8] = [0, 0, 0, 1]

  private static func solidFrame(width: Int, height: Int, shade: UInt8) throws -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
    let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs, &buffer)
    guard status == kCVReturnSuccess, let buffer else { throw Failure("CVPixelBufferCreate \(status)") }
    CVPixelBufferLockBaseAddress(buffer, [])
    for plane in 0..<CVPixelBufferGetPlaneCount(buffer) {
      let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane)!
      let bytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane)
      memset(base, Int32(plane == 0 ? shade : 128), bytes)
    }
    CVPixelBufferUnlockBaseAddress(buffer, [])
    return buffer
  }

  private static func isKeyframe(_ sample: CMSampleBuffer) -> Bool {
    guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]],
          let first = attachments.first else { return true }
    return !(first[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
  }

  private static func annexB(_ sample: CMSampleBuffer) throws -> Data {
    guard let block = CMSampleBufferGetDataBuffer(sample) else { throw Failure("no data") }
    let length = CMBlockBufferGetDataLength(block)
    var avcc = Data(count: length)
    let status = avcc.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
    guard status == noErr else { throw Failure("copy \(status)") }
    var out = Data()
    var i = 0
    while i + 4 <= avcc.count {
      let n = avcc[i..<i + 4].reduce(0) { $0 << 8 | Int($1) }
      out.append(contentsOf: startCode)
      out.append(avcc[i + 4..<i + 4 + n])
      i += 4 + n
    }
    return out
  }

  private static func annexBParameterSets(_ format: CMFormatDescription, codec: CMVideoCodecType) throws -> Data {
    var out = Data()
    var count = 0
    var index = 0
    repeat {
      var pointer: UnsafePointer<UInt8>?
      var size = 0
      let status = codec == kCMVideoCodecType_HEVC
        ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
        : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
      guard status == noErr, let pointer else { throw Failure("parameter set \(index): \(status)") }
      out.append(contentsOf: startCode)
      out.append(pointer, count: size)
      index += 1
    } while index < count
    return out
  }
}
