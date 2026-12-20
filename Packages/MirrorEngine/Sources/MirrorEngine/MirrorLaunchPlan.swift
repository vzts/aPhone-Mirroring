import ScrcpyClient

/// Plan retries from the actual wire options. For example, disabling audio
/// cannot fix an already silent low-data launch.
public struct MirrorLaunchPlan {
  public struct Video: Equatable, Sendable {
    public let codec: String
    public let encoder: String?

    public init(_ options: ScrcpyOptions) {
      codec = options.videoCodec
      encoder = options.videoEncoder
    }
  }

  private var attempts: [ScrcpyOptions] = []
  private var smallerPicture: ScrcpyOptions?
  private let requested: ScrcpyOptions
  private var triedSoftware: Bool

  public init(requested: ScrcpyOptions, remembered: Video? = nil) {
    self.requested = requested
    triedSoftware = remembered?.encoder != nil || requested.videoEncoder != nil
    if let remembered, remembered != Video(requested) {
      append(codec: remembered.codec, encoder: remembered.encoder)
    }
    append(codec: requested.videoCodec, encoder: requested.videoEncoder)
    if requested.videoCodec != "h264", remembered?.codec != "h264" || remembered?.encoder != nil {
      append(codec: "h264")
    }
  }

  private mutating func append(codec: String, encoder: String? = nil) {
    var options = requested
    options.videoCodec = codec
    options.videoEncoder = encoder
    if options.audioEnabled { attempts.append(options) }
    options.audioEnabled = false
    attempts.append(options)
  }

  public mutating func next() -> ScrcpyOptions? {
    if !attempts.isEmpty { return attempts.removeFirst() }
    defer { smallerPicture = nil }
    return smallerPicture
  }

  /// Try another codec before accepting a shrunken picture. Keep the working
  /// configuration as a last resort when no other encoder can start.
  public mutating func retryShrunkenVideo(_ current: ScrcpyOptions) -> Bool {
    guard current.videoCodec == "h265", smallerPicture == nil,
          attempts.contains(where: { $0.videoCodec == "h264" }) else { return false }
    smallerPicture = current
    attempts.removeAll { $0.videoCodec == "h265" }
    return true
  }

  public mutating func encoderFailed(sdk: Int) {
    guard !triedSoftware else { return }
    triedSoftware = true
    append(codec: "h264", encoder: sdk == 0 || sdk >= 29 ? "c2.android.avc.encoder" : "OMX.google.h264.encoder")
  }
}
