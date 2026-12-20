import AppKit
import QuartzCore

/// A visual pointer in the mirror's own coordinate system. All animation runs
/// on the compositor, independent of video delivery, hit testing and capture.
@MainActor
final class MirrorCursor {
  private(set) var isFollowing = false
  private var dragPoints: [(time: CFTimeInterval, point: CGPoint)] = []
  private var motionEnabled = false
  private let overlay = CALayer()
  private let tip = CALayer()
  private let face = CALayer()
  private let eyes = CALayer()
  private let ring = CAShapeLayer()
  private let trail = CAShapeLayer()
  private var lastInteraction: CFTimeInterval?
  private static let mint = CGColor(red: 0.22, green: 1, blue: 0.70, alpha: 1)
  private static let ink = CGColor(red: 0.015, green: 0.09, blue: 0.13, alpha: 1)

  init() {
    overlay.masksToBounds = true
    for stroke in [trail, ring] {
      stroke.fillColor = nil
      stroke.strokeColor = Self.mint
      stroke.opacity = 0
      stroke.shadowColor = Self.ink
      stroke.shadowOpacity = 0.8
      stroke.shadowRadius = 1.5
      stroke.shadowOffset = .zero
      overlay.addSublayer(stroke)
    }
    trail.lineWidth = 3
    trail.lineCap = .round
    ring.lineWidth = 2
    ring.path = CGPath(ellipseIn: CGRect(x: -23, y: -23, width: 46, height: 46), transform: nil)
    overlay.addSublayer(tip)
    tip.opacity = 0
    tip.addSublayer(face)
    makeFace()
  }

  private func makeFace() {
    // Draw in points relative to the contact. A rounded, slightly asymmetric
    // silhouette keeps the eyes clear of the notch, even at small sizes.
    let outline = CGMutablePath()
    outline.move(to: CGPoint(x: 0, y: 0))
    outline.addCurve(to: CGPoint(x: 26.8, y: -8.3), control1: CGPoint(x: 2, y: 1.9), control2: CGPoint(x: 22, y: -6))
    outline.addCurve(to: CGPoint(x: 26, y: -15.4), control1: CGPoint(x: 31, y: -10.4), control2: CGPoint(x: 30.5, y: -14.3))
    outline.addCurve(to: CGPoint(x: 16.4, y: -21.2), control1: CGPoint(x: 19, y: -17), control2: CGPoint(x: 18, y: -17.2))
    outline.addLine(to: CGPoint(x: 14, y: -26.8))
    outline.addCurve(to: CGPoint(x: 6.7, y: -26), control1: CGPoint(x: 12.5, y: -30.8), control2: CGPoint(x: 8.5, y: -30.8))
    outline.addCurve(to: .zero, control1: CGPoint(x: 4.4, y: -20), control2: CGPoint(x: -2, y: -2))
    outline.closeSubpath()
    face.shadowPath = outline
    face.shadowColor = Self.ink
    face.shadowOpacity = 0.60
    face.shadowRadius = 2.5
    face.shadowOffset = CGSize(width: 0, height: -1.5)

    let fill = CAGradientLayer()
    fill.frame = CGRect(x: -2, y: -31, width: 34, height: 34)
    fill.type = .radial
    fill.startPoint = CGPoint(x: 0.24, y: 0.78)
    fill.endPoint = CGPoint(x: 0.95, y: 1.49)
    fill.colors = [CGColor.white, CGColor(red: 0.71, green: 1, blue: 0.89, alpha: 1),
                   Self.mint, CGColor(red: 0.03, green: 0.70, blue: 0.55, alpha: 1)]
    fill.locations = [0, 0.33, 0.74, 1]
    let mask = CAShapeLayer()
    mask.position = CGPoint(x: -fill.frame.minX, y: -fill.frame.minY)
    mask.path = outline
    fill.mask = mask
    face.addSublayer(fill)

    let rim = CAShapeLayer()
    rim.path = outline
    rim.fillColor = nil
    rim.lineWidth = 1.55
    rim.strokeColor = CGColor.white
    face.addSublayer(rim)
    eyes.position = CGPoint(x: 11.7, y: -11)
    face.addSublayer(eyes)
    for x: CGFloat in [-3.6, 3.6] {
      let eye = CAShapeLayer()
      eye.path = CGPath(ellipseIn: CGRect(x: x - 1.85, y: -2.95, width: 3.7, height: 5.9), transform: nil)
      eye.fillColor = Self.ink
      let shine = CAShapeLayer()
      shine.path = CGPath(ellipseIn: CGRect(x: x - 1.15, y: 0.75, width: 1.25, height: 1.45), transform: nil)
      shine.fillColor = CGColor.white
      eye.addSublayer(shine)
      eyes.addSublayer(eye)
    }
  }

  func hide() {
    guard overlay.superlayer != nil else { return }
    isFollowing = false
    motionEnabled = false
    dragPoints.removeAll(keepingCapacity: true)
    lastInteraction = nil
    overlay.removeFromSuperlayer()
    for layer in [tip, eyes, ring, trail] { layer.removeAllAnimations() }
  }

  private func attach(to host: CALayer) {
    if overlay.superlayer !== host {
      overlay.frame = host.bounds
      host.addSublayer(overlay)
    }
  }

  // Flip the body, never the hotspot, at a screen edge.
  private func orient(from start: CGPoint, to target: CGPoint, in bounds: CGRect) {
    // Leave a little space before flipping back so tiny movements along
    // the threshold don't move the entire face from side to side.
    let previous = face.affineTransform()
    let right = bounds.maxX - (previous.a < 0 ? 46 : 35)
    let bottom = bounds.minY + (previous.d < 0 ? 46 : 35)
    let sx: CGFloat = max(start.x, target.x) > right && target.x > bounds.minX + 35 ? -1 : 1
    let sy: CGFloat = min(start.y, target.y) < bottom && target.y < bounds.maxY - 35 ? -1 : 1
    let transform = CGAffineTransform(scaleX: sx, y: sy)
    if previous != transform {
      face.setAffineTransform(transform)
      eyes.setAffineTransform(transform)
    }
  }

  private func pulse(at point: CGPoint, time: CFTimeInterval) {
    animate(tip, "transform.scale", [1, 0.8, 1.07, 1], [0, 0.065, 0.17, 0.27], time)
    ring.position = point
    animate(ring, "transform.scale", [0.22, 0.92, 1.12], [0, 0.23, 0.39], time)
    animate(ring, "opacity", [1, 0.75, 0], [0, 0.16, 0.39], time)
  }

  /// The Mac pointer owns this position until it leaves the video. Do not
  /// interpolate, fade or restart animations on each high-rate mouse sample.
  func follow(on host: CALayer, at point: CGPoint, press: Bool, drag: Bool,
              reducedMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) {
    guard !host.bounds.isEmpty else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    let entering = !isFollowing
    if entering {
      hide()
      attach(to: host)
      isFollowing = true
      tip.opacity = 1
    }
    tip.position = point
    orient(from: point, to: point, in: host.bounds)
    if reducedMotion {
      if motionEnabled {
        for layer in [tip, eyes, ring, trail] { layer.removeAllAnimations() }
        dragPoints.removeAll(keepingCapacity: true)
        motionEnabled = false
      }
      return
    }
    motionEnabled = true
    let now = overlay.convertTime(CACurrentMediaTime(), from: nil)
    if entering || press {
      animate(eyes, "transform.scale.y", [1, 0.1, 1], [0, 0.064, 0.15], now + 0.9)
    }
    if press {
      pulse(at: point, time: now)
      trail.removeAllAnimations()
      dragPoints = [(now, point)]
    } else if drag {
      // Keep a short curved tail with a bounded cost on high-polling mice.
      dragPoints.removeAll { now - $0.time > 0.09 }
      if dragPoints.count >= 24 { dragPoints.removeFirst() }
      dragPoints.append((now, point))
      guard dragPoints.count > 1 else { return }
      let path = CGMutablePath()
      path.addLines(between: dragPoints.map(\.point))
      trail.path = path
      animate(trail, "strokeStart", [0, 1], [0, 0.14], now, linear: true)
      animate(trail, "opacity", [0.74, 0], [0, 0.14], now)
    } else {
      dragPoints.removeAll(keepingCapacity: true)
    }
  }

  /// A gesture sent outside the Mac window has a duration but no ongoing
  /// hover. Replay only its visual path and fade it when the gesture ends.
  func show(on host: CALayer, at start: CGPoint, to end: CGPoint? = nil, duration: TimeInterval = 0,
            reducedMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) {
    let bounds = host.bounds
    guard !bounds.isEmpty else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    if isFollowing { hide() }
    attach(to: host)
    tip.opacity = 0
    let target = end ?? start
    let now = overlay.convertTime(CACurrentMediaTime(), from: nil)
    let current = tip.presentation()
    let opacity = current?.opacity ?? 0
    // Reading the next screen can take longer than the fade. Keep nearby
    // gestures connected without leaving the pointer over the phone UI.
    let recent = lastInteraction.map { now - $0 < 12 } ?? false
    lastInteraction = now
    let origin = recent ? current?.position ?? tip.position : start
    let distance = hypot(start.x - origin.x, start.y - origin.y)
    let glide = reducedMotion || distance < 2 ? 0 : min(0.15, 0.055 + distance / 3600)
    let swipe = reducedMotion ? 0 : duration
    let travel = glide + swipe
    tip.position = target
    tip.removeAnimation(forKey: "position")
    if travel > 0 {
      let motion = CAKeyframeAnimation(keyPath: "position")
      let ease = CAMediaTimingFunction(controlPoints: 0.2, 0.72, 0.24, 1)
      let linear = CAMediaTimingFunction(name: .linear)
      if glide > 0 && swipe > 0 {
        motion.values = [origin, start, target]
        motion.keyTimes = [0, NSNumber(value: glide / travel), 1]
        motion.timingFunctions = [ease, linear]
      } else {
        motion.values = [origin, target]
        motion.timingFunctions = [glide > 0 ? ease : linear]
      }
      motion.duration = travel
      motion.beginTime = now
      tip.add(motion, forKey: "position")
    }

    orient(from: start, to: target, in: bounds)
    let lifetime = travel + 2.25
    animate(tip, "opacity", [Double(opacity), 1, 1, 0], [0, 0.085, lifetime - 0.42, lifetime], now)
    if reducedMotion {
      for layer in [eyes, ring, trail] { layer.removeAllAnimations() }
      tip.removeAnimation(forKey: "transform.scale")
      tip.removeAnimation(forKey: "transform.rotation")
      return
    }

    animate(tip, "transform.rotation", [0, 0.052, -0.032, 0], [0, 0.54, 1.24, 1.87], now + travel + 0.22)
    animate(eyes, "transform.scale.y", [1, 0.1, 1], [0, 0.064, 0.15], now + travel + 0.76)
    let contact = now + glide
    pulse(at: start, time: contact)
    trail.removeAllAnimations()
    if swipe > 0 && start != target {
      let path = CGMutablePath()
      path.move(to: start)
      path.addLine(to: target)
      trail.path = path
      let tail = min(0.13, swipe * 0.5)
      animate(trail, "strokeEnd", [0, 1], [0, swipe], contact, linear: true)
      animate(trail, "strokeStart", [0, 1], [0, swipe], contact + tail, linear: true)
      animate(trail, "opacity", [0, 0.84, 0.84, 0], [0, tail, swipe, swipe + tail], contact)
    }
  }

  private func animate(_ layer: CALayer, _ key: String, _ values: [Double], _ times: [Double],
                       _ start: CFTimeInterval, linear: Bool = false) {
    guard let duration = times.last else { return }
    let animation = CAKeyframeAnimation(keyPath: key)
    animation.values = values
    animation.keyTimes = times.map { NSNumber(value: $0 / duration) }
    if !linear {
      animation.timingFunctions = Array(repeating: CAMediaTimingFunction(name: .easeInEaseOut), count: times.count - 1)
    }
    animation.duration = duration
    animation.beginTime = start
    layer.add(animation, forKey: key)
  }
}
