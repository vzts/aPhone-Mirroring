import Network
import SharedModels

/// The bundled server zero-pads three-character codec IDs on the left.
public enum AudioCodec: String, Sendable {
  case opus, aac, flac, raw

  public static func parse(fourCC value: UInt32) -> AudioCodec? {
    switch value {
    case 0x6f707573: return .opus
    case 0x00616163, 0x20616163: return .aac
    case 0x666c6163: return .flac
    case 0x00726177, 0x72617720: return .raw
    default: return nil
    }
  }
}

public typealias AudioFrame = MediaFrame

public actor AudioStream {
  private let conn: NWConnection

  public init(connection: NWConnection) {
    conn = connection
  }

  public func readCodecHeader() async throws -> AudioCodec {
    let header = try await withTimeout(.seconds(10)) { [conn] in
      try await withTaskCancellationHandler {
        try await conn.readExactly(4)
      } onCancel: {
        conn.cancel()
      }
    }
    let fourCC: UInt32 = header.bigEndian()
    guard let codec = AudioCodec.parse(fourCC: fourCC) else {
      throw DroidMirroringError.audioUnavailable("unsupported audio codec 0x\(String(fourCC, radix: 16))")
    }
    return codec
  }

  public func nextFrame() async throws -> AudioFrame {
    try await conn.readMediaFrame(video: false)
  }

  public func close() { conn.cancel() }
}
