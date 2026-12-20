import CoreGraphics

/// Size and density of the Android desktop's virtual display, chosen from the
/// Mac window it's shown in: one video pixel per screen pixel (so text stays
/// sharp), and a density at which Android's text reads at about the size of
/// the Mac's own. A fixed 2560×1440 at 160 dpi drew Android at half the size
/// of the Mac's interface on a Retina screen, and soft on a large one.
public struct DesktopDisplay: Equatable, Sendable {
  public let width: Int
  public let height: Int
  public let dpi: Int
  /// Video pixels per Mac point. Resizes keep it, so the interface keeps its
  /// size while the desktop grows or shrinks with the window.
  public let pixelsPerPoint: CGFloat

  /// Mac points per Android dp. Android's body text is 14 sp and the Mac's
  /// 13 pt, so a dp a little under a point makes them match.
  static let pointsPerDp: CGFloat = 0.9375
  /// The long side most phone encoders accept.
  public static let maxLongSide = 3840
  static let minSide = 320

  /// `points`: the area the desktop is drawn in; `backingScale`: its screen's.
  public init(points: CGSize, backingScale: CGFloat, maxLongSide: Int = DesktopDisplay.maxLongSide) {
    let points = Self.normalized(points)
    let limit = CGFloat(Self.limit(maxLongSide))
    let scale = backingScale.isFinite ? min(8, max(1, backingScale)) : 1
    let perPoint = min(scale, limit / max(points.width, points.height))
    let size = Self.pixels(for: points, perPoint: perPoint, maxLongSide: maxLongSide)
    width = size.width
    height = size.height
    dpi = max(1, Int((160 * perPoint * Self.pointsPerDp).rounded()))
    pixelsPerPoint = perPoint
  }

  /// `new_display` argument for scrcpy-server.
  public var newDisplayArgument: String { "\(width)x\(height)/\(dpi)" }

  /// The display size for the window's area after a resize, at the same
  /// density.
  /// `maxLongSide`: lower when the phone's encoder turned out to take less.
  public func resized(to points: CGSize, maxLongSide: Int = DesktopDisplay.maxLongSide) -> (width: Int, height: Int) {
    Self.pixels(for: Self.normalized(points), perPoint: pixelsPerPoint, maxLongSide: min(maxLongSide, Self.maxLongSide))
  }

  private static func normalized(_ points: CGSize) -> CGSize {
    func valid(_ value: CGFloat) -> CGFloat { value.isFinite ? max(1, value) : 1 }
    return CGSize(width: valid(points.width), height: valid(points.height))
  }

  private static func limit(_ longSide: Int) -> Int {
    max(minSide, min(longSide, Int(UInt16.max)))
  }

  /// Multiples of 8, which every encoder accepts, and never past the cap.
  private static func pixels(for points: CGSize, perPoint: CGFloat, maxLongSide: Int) -> (width: Int, height: Int) {
    let factor = min(perPoint, CGFloat(limit(maxLongSide)) / max(points.width, points.height))
    let w = points.width * factor
    let h = points.height * factor
    func align(_ v: CGFloat) -> Int { max(minSide, Int(v) / 8 * 8) }
    return (align(w), align(h))
  }
}
