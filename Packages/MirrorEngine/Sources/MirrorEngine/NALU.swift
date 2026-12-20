import Foundation

/// Annex-B byte-stream NAL unit utilities.
///
/// Annex-B uses start codes `00 00 00 01` (4-byte) or `00 00 01` (3-byte) as
/// NAL boundaries. VideoToolbox wants AVCC: each NAL is prefixed with its
/// 4-byte big-endian length.
public enum NALU {
  /// Byte ranges of the NAL units in an Annex-B payload, start codes and
  /// trailing zero bytes excluded. Scans in place, without copying.
  ///
  /// A NAL unit never ends in a zero byte, so zeros before a start code are
  /// padding (or the first byte of a 4-byte start code) and are dropped.
  public static func ranges(annexB bytes: UnsafeRawBufferPointer) -> [Range<Int>] {
    let count = bytes.count
    var result: [Range<Int>] = []
    var start = -1
    func close(at end: Int) {
      var end = end
      while end > start, bytes[end - 1] == 0 { end -= 1 }
      if end > start { result.append(start..<end) }
    }
    var i = 0
    while i + 2 < count {
      if bytes[i + 2] > 1 {
        // No start code can begin at i, i+1 or i+2.
        i += 3
      } else if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
        if start >= 0 { close(at: i) }
        i += 3
        start = i
      } else {
        i += 1
      }
    }
    if start >= 0 { close(at: count) }
    return result
  }

  /// Split an Annex-B encoded payload into a flat array of NAL unit bodies
  /// (start codes stripped).
  public static func split(annexB data: Data) -> [Data] {
    data.withUnsafeBytes { raw in
      ranges(annexB: raw).map { Data(UnsafeRawBufferPointer(rebasing: raw[$0])) }
    }
  }

  /// Convert Annex-B → AVCC (length-prefixed) in one pass.
  public static func annexBToAVCC(_ data: Data) -> Data {
    data.withUnsafeBytes { raw in
      let nals = ranges(annexB: raw)
      var out = Data(capacity: nals.reduce(0) { $0 + 4 + $1.count })
      for range in nals {
        var length = UInt32(range.count).bigEndian
        withUnsafeBytes(of: &length) { out.append(contentsOf: $0) }
        out.append(contentsOf: UnsafeRawBufferPointer(rebasing: raw[range]))
      }
      return out
    }
  }

  // MARK: HEVC NAL types (RFC 7798 §1.1.4)
  public enum HEVCType: UInt8 {
    case vpsNut = 32
    case spsNut = 33
    case ppsNut = 34
  }

  /// Extract the HEVC NAL unit type from the first byte: bits 1..6.
  public static func hevcType(of nal: Data) -> UInt8 {
    guard let first = nal.first else { return 0 }
    return (first >> 1) & 0x3F
  }

  // MARK: H.264 NAL types
  public enum AVCType: UInt8 {
    case sps = 7
    case pps = 8
  }

  public static func avcType(of nal: Data) -> UInt8 {
    guard let first = nal.first else { return 0 }
    return first & 0x1F
  }
}
