import Foundation
import Network
import SharedModels

extension Data {
  /// Wire fields are big-endian. Foundation does not guarantee the alignment
  /// of Data storage, particularly for slices and small inline values.
  func bigEndian<T: FixedWidthInteger>(at offset: Int = 0) -> T {
    withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self) }.bigEndian
  }
}

extension NWConnection {
  /// Request a complete field in one receive, without copying fragments into
  /// a second buffer. A short read is only valid at EOF, mid-field here.
  func readExactly(_ count: Int) async throws -> Data {
    if count == 0 { return Data() }
    return try await withCheckedThrowingContinuation { cont in
      receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
        if let error { cont.resume(throwing: error); return }
        guard let data, data.count == count else {
          cont.resume(throwing: DroidMirroringError.scrcpyProtocol("socket closed while reading \(count) bytes"))
          return
        }
        cont.resume(returning: data)
      }
    }
  }

  func readMediaFrame(video: Bool, adaptive: Bool = false, onSession: (@Sendable () -> Void)? = nil) async throws -> MediaFrame {
    try await withTaskCancellationHandler {
      while true {
        try Task.checkCancellation()
        let header = try await readExactly(12)
        let flags: UInt64 = header.bigEndian()
        if flags & MediaFrame.sessionFlag != 0 {
          // Rotation and resize start a new video session. Decoded frames
          // carry the new size. Audio does not have session packets.
          guard video else { throw DroidMirroringError.scrcpyProtocol("unexpected audio session packet") }
          onSession?()
          continue
        }
        let field: UInt32 = header.bigEndian(at: 8)
        let size = adaptive ? field & 0x3fff_ffff : field
        let count = adaptive ? Int(field >> 30) + 1 : nil
        if count == 1 { throw DroidMirroringError.scrcpyProtocol("invalid adaptive lane count") }
        guard size <= (video ? 64 : 1) * 1024 * 1024 else {
          throw DroidMirroringError.scrcpyProtocol("oversized media frame: \(size)")
        }
        let payload = try await readExactly(Int(size))
        var frame = MediaFrame(pts: flags & MediaFrame.ptsMask, isConfig: flags & MediaFrame.configFlag != 0,
                          isKeyframe: flags & MediaFrame.keyFrameFlag != 0, payload: payload)
        frame.activeLanes = count
        return frame
      }
    } onCancel: {
      self.cancel()
    }
  }
}

/// scrcpy 4+ uses the top three bits of the 64-bit timestamp for flags.
/// The remaining 61 bits are presentation time in microseconds.
public struct MediaFrame: Sendable {
  public static let sessionFlag: UInt64 = 1 << 63
  public static let configFlag: UInt64 = 1 << 62
  public static let keyFrameFlag: UInt64 = 1 << 61
  public static let ptsMask: UInt64 = (1 << 61) - 1

  public let pts: UInt64
  public let isConfig: Bool
  public let isKeyframe: Bool
  public let payload: Data
  public internal(set) var activeLanes: Int?

  public init(pts: UInt64, isConfig: Bool, isKeyframe: Bool, payload: Data) {
    self.pts = pts
    self.isConfig = isConfig
    self.isKeyframe = isKeyframe
    self.payload = payload
  }
}
