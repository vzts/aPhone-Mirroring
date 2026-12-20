import Foundation
@preconcurrency import AVFoundation
import CoreVideo
import CoreMedia
import CoreImage
import SharedModels

/// Writes decoded mirror frames to an .mp4 on disk via `AVAssetWriter`.
///
/// Lifecycle: `start(outputURL:size:)` → repeatedly `append(pixelBuffer:pts:)`
/// from MetalFrameRenderer's `onFrame` hook → `stop()` to flush and close.
public final class ScreenRecorder: @unchecked Sendable {
  // The window starts and stops recordings on the main thread, while
  // VideoToolbox delivers frames independently of presentation.
  private let lock = NSLock()
  private let finishing = DispatchGroup()
  public var isRecording: Bool { lock.withLock { writer != nil } }
  public var outputURL: URL? { lock.withLock { destination } }
  private var destination: URL?

  private var writer: AVAssetWriter?
  private var input: AVAssetWriterInput?
  private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
  private var hostStart: CMTime?
  private var streamOrigin: CMTime?
  private var lastPTS: CMTime?

  public init() {}

  public func start(outputURL: URL, size: CGSize, initialFrame: CVPixelBuffer? = nil) throws {
    lock.lock()
    defer { lock.unlock() }
    guard writer == nil else { return }
    guard let width = Int(exactly: size.width), let height = Int(exactly: size.height),
          (1...65535).contains(width), (1...65535).contains(height) else {
      throw DroidMirroringError.decoder("invalid recording dimensions")
    }
    guard !FileManager.default.fileExists(atPath: outputURL.path) else {
      throw CocoaError(.fileWriteFileExists)
    }
    try FileManager.default.createDirectory(
      at: outputURL.deletingLastPathComponent(),
      withIntermediateDirectories: true
    )

    let writer = try AVAssetWriter(url: outputURL, fileType: .mp4)
    let settings: [String: Any] = [
      AVVideoCodecKey: AVVideoCodecType.h264,
      AVVideoWidthKey: width,
      AVVideoHeightKey: height,
      AVVideoScalingModeKey: AVVideoScalingModeResizeAspect,
      AVVideoCompressionPropertiesKey: [
        AVVideoAverageBitRateKey: 8_000_000,
        AVVideoMaxKeyFrameIntervalKey: 60,
      ],
    ]
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
    input.expectsMediaDataInRealTime = true

    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
      assetWriterInput: input,
      sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height,
      ]
    )
    guard writer.canAdd(input) else {
      throw DroidMirroringError.decoder("AVAssetWriter rejected video input")
    }
    writer.add(input)
    guard writer.startWriting() else {
      throw writer.error ?? DroidMirroringError.decoder("could not start recording")
    }
    writer.startSession(atSourceTime: .zero)
    self.writer = writer
    self.input = input
    self.adaptor = adaptor
    destination = outputURL
    streamOrigin = nil
    hostStart = nil
    lastPTS = nil
    // Android may send no packets at all while the screen is still. Start
    // with the displayed picture and hold it until a new one arrives.
    if let initialFrame {
      hostStart = CMClockGetTime(CMClockGetHostTimeClock())
      if input.isReadyForMoreMediaData, adaptor.append(initialFrame, withPresentationTime: .zero) {
        lastPTS = .zero
      }
    }
  }

  /// A replacement encoder can use a different timestamp origin. Map its
  /// first picture onto this recording's clock, then preserve its own pacing.
  public func beginStream() {
    lock.withLock { streamOrigin = nil }
  }

  private var elapsed: CMTime {
    guard let hostStart else { return .zero }
    return CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()), hostStart)
  }

  public func append(pixelBuffer: CVPixelBuffer, pts: CMTime) {
    lock.lock()
    defer { lock.unlock() }
    guard let input, let adaptor, pts.isNumeric, input.isReadyForMoreMediaData else { return }
    let origin = streamOrigin ?? CMTimeSubtract(pts, elapsed)
    let relative = CMTimeSubtract(pts, origin)
    guard relative.isNumeric else { return }
    if let lastPTS, relative <= lastPTS { return }
    if adaptor.append(pixelBuffer, withPresentationTime: relative) {
      if hostStart == nil { hostStart = CMClockGetTime(CMClockGetHostTimeClock()) }
      streamOrigin = origin
      lastPTS = relative
    }
  }

  /// Finish writing. Calls `completion` once the file is sealed and safe to open.
  public func stop(completion: @escaping @Sendable (URL?) -> Void) {
    // Detach atomically before finishing so a callback cannot append to
    // a finished input and the next recording can start immediately.
    let recording = lock.withLock { () -> (AVAssetWriter, AVAssetWriterInput?, URL?, Bool)? in
      guard let writer else { return nil }
      finishing.enter()
      if let lastPTS, hostStart != nil, writer.status == .writing {
        let end = elapsed
        if end > lastPTS { writer.endSession(atSourceTime: end) }
      }
      let recording = (writer, input, destination, lastPTS != nil)
      self.writer = nil
      input = nil
      adaptor = nil
      hostStart = nil
      streamOrigin = nil
      lastPTS = nil
      destination = nil
      return recording
    }
    guard let (writer, input, url, hasFrames) = recording else { completion(nil); return }
    guard hasFrames, writer.status == .writing else {
      if writer.status == .writing { writer.cancelWriting() }
      finishing.leave()
      completion(nil)
      return
    }
    input?.markAsFinished()
    Task { [finishing] in
      await writer.finishWriting()
      finishing.leave()
      completion(writer.status == .completed ? url : nil)
    }
  }

  /// Closing a window also waits for a movie that the user just stopped.
  public func finish() async {
    stop { _ in }
    await withCheckedContinuation { continuation in
      finishing.notify(queue: .global()) { continuation.resume() }
    }
  }
}

/// An immutable snapshot retains this frame even after the display advances.
public struct Screenshotter: Sendable {
  private static let context = CIContext()
  private let image: CIImage

  public init(pixelBuffer: CVPixelBuffer) {
    image = CIImage(cvPixelBuffer: pixelBuffer)
  }

  public func savePNG(to url: URL) throws {
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let png = Self.context.pngRepresentation(of: image, format: .RGBA8, colorSpace: space) else {
      throw DroidMirroringError.decoder("Could not encode screenshot")
    }
    let folder = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try png.write(to: url, options: .withoutOverwriting)
  }

  public static func savePNG(pixelBuffer: CVPixelBuffer, to url: URL) throws {
    try Screenshotter(pixelBuffer: pixelBuffer).savePNG(to: url)
  }
}
