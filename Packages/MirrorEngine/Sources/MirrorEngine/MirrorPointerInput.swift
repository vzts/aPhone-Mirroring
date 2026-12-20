import Foundation
import CoreGraphics
import ScrcpyClient

/// Converts window input into one ordered Android pointer stream. Positions are
/// video pixels, wheel deltas are Mac points (precise) or notches (discrete).
/// The caller supplies monotonic time and arms a single timer for nextDeadline.
public struct MirrorPointerInput {
  public enum Phase { case began, changed, ended, cancelled, momentum, momentumEnded, unphased }
  public enum Event {
    case down(CGPoint), drag(CGPoint), up(CGPoint), hover(CGPoint)
    case scroll(at: CGPoint, delta: CGPoint, phase: Phase, precise: Bool, fine: Bool, scale: CGFloat)
    /// Trackpad pinch: `magnification` is the change since the last event.
    case pinch(at: CGPoint, magnification: CGFloat, phase: Phase)
    case cancel, timer
  }

  private enum Axis { case deciding, horizontal, vertical }
  private struct Scroll {
    let origin: CGPoint
    var axis = Axis.deciding
    var delta = CGPoint.zero
    var released = false
    var expires: TimeInterval
    var fraction = 0.0
    var wheel = 0.0
    var wheelTick: TimeInterval?
  }

  private let width: UInt16
  private let height: UInt16
  private var scroll: Scroll?
  private var contact: CGPoint?
  private let desktop: Bool
  private var lastMove = -Double.infinity
  private var eventTime: TimeInterval = 0
  private var pendingDrag: (point: CGPoint, time: TimeInterval)?
  private var settleAt: TimeInterval?
  private var horizontalThreshold: CGFloat { min(24, CGFloat(width) * 0.02) }
  private var hover: CGPoint?
  private var nextHover = 0.0
  private var pendingHover: CGPoint?
  /// Two fingers of their own, apart from the single-finger stream.
  private var pinch: (center: CGPoint, half: CGFloat)?
  public static let pinchPointers: (UInt64, UInt64) = (0x504E_4331, 0x504E_4332)

  public init(size: CGSize = .zero, desktop: Bool = false) {
    self.desktop = desktop
    width = UInt16(exactly: size.width.rounded(.towardZero)) ?? 0
    height = UInt16(exactly: size.height.rounded(.towardZero)) ?? 0
  }

  public var nextDeadline: TimeInterval? {
    var deadline = settleAt ?? .infinity
    if let scroll { deadline = min(deadline, scroll.expires, scroll.wheelTick ?? .infinity) }
    if pendingHover != nil { deadline = min(deadline, nextHover) }
    if pendingDrag != nil { deadline = min(deadline, lastMove + Self.moveInterval) }
    return deadline.isFinite ? deadline : nil
  }

  /// Timer deadlines use delivery time. Touch velocity uses the time AppKit
  /// sampled the pointer, even when the main thread delivers several at once.
  public mutating func handle(_ event: Event, at now: TimeInterval,
                              timestamp: TimeInterval? = nil) -> [ControlMessage] {
    guard width > 0, height > 0, now.isFinite else { return [] }
    func bounded(_ p: CGPoint) -> CGPoint {
      CGPoint(x: min(CGFloat(width - 1), max(0, p.x)), y: min(CGFloat(height - 1), max(0, p.y)))
    }
    // Some synthetic wheels deliver zero for an entire gesture.
    if let timestamp, timestamp > 0, timestamp.isFinite { eventTime = timestamp }
    else { eventTime = now }
    switch event {
    case .down(let point):
      let previous = cancel()
      contact = bounded(point)
      return previous + [touch(.down, bounded(point))]
    case .drag(let point):
      guard scroll == nil, contact != nil else { return [] }
      pendingDrag = (bounded(point), eventTime)
      return flushDrag(now)
    case .up(let point):
      guard scroll == nil, contact != nil else { return [] }
      var packets: [ControlMessage] = []
      if let pendingDrag, pendingDrag.point != contact {
        packets.append(touch(.move, pendingDrag.point, at: pendingDrag.time))
      }
      pendingDrag = nil
      settleAt = nil
      contact = nil
      packets.append(touch(.up, bounded(point)))
      return packets
    case .hover(let point):
      // A wheel has no finger down. Keep desktop hover responsive even
      // while a vertical gesture waits for or consumes momentum.
      guard contact == nil, pinch == nil else { return [] }
      pendingHover = bounded(point)
      return flushHover(now)
    case let .pinch(center, magnification, phase):
      return pinchGesture(bounded(center), magnification.isFinite ? magnification : 0, phase)
    case let .scroll(origin, delta, phase, precise, fine, scale):
      guard pinch == nil, contact == nil || scroll != nil else { return [] }
      if phase == .began || scroll == nil {
        hover = nil
        pendingHover = nil
      }
      guard delta.x.isFinite, delta.y.isFinite, scale.isFinite else { return cancel() }
      return wheel(bounded(origin), delta, phase, precise, fine, scale, now)
    case .cancel:
      return cancel()
    case .timer:
      if pendingDrag != nil { return flushDrag(now) }
      if let settleAt, now >= settleAt, let contact {
        self.settleAt = nil
        return [touch(.move, contact)]
      }
      if let scroll, now >= scroll.expires { return finishScroll() }
      if var state = scroll, let tick = state.wheelTick, now >= tick {
        let packets = wheelStep(&state, now: now)
        scroll = state
        return packets
      }
      return flushHover(now)
    }
  }

  // Keep the newest sample from high-rate mice. The first move and release
  // never wait for a timer. Leave headroom for jitter at 120 Hz.
  private static let moveInterval = 1.0 / 144
  private mutating func flushDrag(_ now: TimeInterval) -> [ControlMessage] {
    guard let sample = pendingDrag, let previous = contact,
          now >= lastMove + Self.moveInterval else { return [] }
    pendingDrag = nil
    let point = sample.point
    guard point != previous else { return [] }
    eventTime = sample.time
    lastMove = now
    return [move(from: previous, to: point, at: now)]
  }

  private mutating func move(from previous: CGPoint, to point: CGPoint, at now: TimeInterval) -> ControlMessage {
    contact = point
    settleAt = nil
    // On Android, UP can reuse stale velocity even after a long hold, and
    // identical MOVE samples may be ignored. Reserve the last video pixel
    // of a moving drag for a resting sample after the velocity window.
    // Never extrapolate past the cursor or send anything after release.
    var sample = point
    if !desktop {
      func trailing(_ from: CGFloat, _ to: CGFloat) -> CGFloat {
        abs(to - from) < 2 ? to : to + (from > to ? 1 : -1)
      }
      sample.x = trailing(previous.x, point.x)
      sample.y = trailing(previous.y, point.y)
      if sample != point { settleAt = now + 0.075 }
    }
    return touch(.move, sample)
  }

  private mutating func flushHover(_ now: TimeInterval) -> [ControlMessage] {
    guard let point = pendingHover, now >= nextHover else { return [] }
    pendingHover = nil
    guard point != hover else { return [] }
    hover = point
    nextHover = now + 1.0 / 60
    return [.touch(action: .hoverMove, x: Int32(point.x), y: Int32(point.y),
                   screenWidth: width, screenHeight: height, pressure: 0, actionButton: [])]
  }

  // MARK: pinch

  /// Two fingers either side of the pointer that spread and close with the
  /// trackpad, as a pinch on the phone's own screen. A finger already down
  /// (a drag) keeps the gesture to itself.
  private mutating func pinchGesture(_ center: CGPoint, _ magnification: CGFloat, _ phase: Phase) -> [ControlMessage] {
    if phase == .ended || phase == .cancelled { return endPinch() }
    let shortSide = CGFloat(min(width, height))
    let largest = max(8, shortSide / 2 - 2)
    guard var state = pinch else {
      guard contact == nil else { return [] }
      let packets = cancel()
      let state = (center: center, half: min(largest, max(24, shortSide * 0.1)))
      pinch = state
      let (a, b) = pinchFingers(state)
      let down = [pinchTouch(.down, a, Self.pinchPointers.0), pinchTouch(.down, b, Self.pinchPointers.1)]
      // A trackpad may deliver its first delta without a separate began event.
      if magnification == 0 { return packets + down }
      return packets + down + pinchGesture(center, magnification, .changed)
    }
    state.half = min(largest, max(8, state.half * (1 + magnification)))
    pinch = state
    let (a, b) = pinchFingers(state)
    return [pinchTouch(.move, a, Self.pinchPointers.0), pinchTouch(.move, b, Self.pinchPointers.1)]
  }

  private mutating func endPinch() -> [ControlMessage] {
    guard let state = pinch else { return [] }
    pinch = nil
    let (a, b) = pinchFingers(state)
    return [pinchTouch(.up, b, Self.pinchPointers.1), pinchTouch(.up, a, Self.pinchPointers.0)]
  }

  /// On a diagonal through the pointer, kept on the screen.
  private func pinchFingers(_ state: (center: CGPoint, half: CGFloat)) -> (CGPoint, CGPoint) {
    let d = state.half * 0.7071
    func clamp(_ p: CGPoint) -> CGPoint {
      CGPoint(x: min(CGFloat(width) - 1, max(0, p.x.rounded())), y: min(CGFloat(height) - 1, max(0, p.y.rounded())))
    }
    return (clamp(CGPoint(x: state.center.x - d, y: state.center.y - d)),
            clamp(CGPoint(x: state.center.x + d, y: state.center.y + d)))
  }

  private func pinchTouch(_ action: TouchAction, _ point: CGPoint, _ pointer: UInt64) -> ControlMessage {
    .touch(action: action, x: Int32(point.x), y: Int32(point.y), screenWidth: width, screenHeight: height,
           pressure: action == .up ? 0 : 1, pointerId: pointer, actionButton: [], buttons: [])
  }

  private mutating func cancel() -> [ControlMessage] {
    let fingers = endPinch()
    scroll = nil
    pendingDrag = nil
    lastMove = -Double.infinity
    settleAt = nil
    hover = nil
    pendingHover = nil
    guard let point = contact else { return fingers }
    contact = nil
    // Android must cancel the gesture, and scrcpy 5.0.1 only retires the
    // pointer ID on UP. Without it the next touch can become a second finger.
    return fingers + [touch(.cancel, point), touch(.up, point)]
  }

  private mutating func finishScroll() -> [ControlMessage] {
    if let point = contact, let scroll, abs(point.x - scroll.origin.x) < horizontalThreshold {
      // Returning to the start aborts a swipe. An ordinary UP here can
      // activate the item under the original contact or fling it backwards.
      return cancel()
    }
    settleAt = nil
    scroll = nil
    guard let point = contact else { return [] }
    contact = nil
    return [touch(.up, point)]
  }

  private func touch(_ action: TouchAction, _ point: CGPoint, at time: TimeInterval? = nil) -> ControlMessage {
    .finger(action: action, x: Int32(point.x), y: Int32(point.y),
            screenWidth: width, screenHeight: height, timestamp: time ?? eventTime)
  }

  private mutating func wheel(_ origin: CGPoint, _ delta: CGPoint, _ phase: Phase,
                              _ precise: Bool, _ fine: Bool, _ scale: CGFloat,
                              _ now: TimeInterval) -> [ControlMessage] {
    if phase == .cancelled { return cancel() }
    let momentum = phase == .momentum || phase == .momentumEnded
    // Only the vertical wheel consumes macOS momentum. Horizontal gestures
    // already coast on Android after UP. Ignore tails interrupted by a click.
    if momentum, scroll?.axis != .vertical { return finishScroll() }
    var packets: [ControlMessage] = []
    if phase == .began || (scroll?.released == true && !momentum) {
      packets = cancel()
    }
    if phase == .unphased, !precise, let axis = scroll?.axis, axis != .deciding, delta != .zero {
      // A mouse can switch axes (e.g. Shift-wheel) without a phase change.
      let nextAxis: Axis = abs(delta.x) > abs(delta.y) * 1.25 ? .horizontal : .vertical
      if axis != nextAxis { packets += finishScroll() }
    }
    var state = scroll ?? Scroll(origin: origin, expires: now)
    // A real phase-ended event releases immediately, including zero-delta
    // endings. The timeout is a safety net for devices missing that event.
    state.expires = now + (phase == .unphased ? 0.12 : 0.35)
    state.delta.x += delta.x
    state.delta.y += delta.y
    let ended = phase == .ended || phase == .momentumEnded
    if state.axis == .deciding {
      let x = abs(state.delta.x), y = abs(state.delta.y)
      if x > y * 1.25 {
        // Don't turn a tiny wobble into a tap. Only begin a touch when
        // there is enough travel to clear the phone's gesture threshold.
        if x >= (precise ? 10 : 1) { state.axis = .horizontal }
      } else if y > 0, !precise || y >= 2 || ended || phase == .unphased {
        state.axis = .vertical
      }
    }

    switch state.axis {
    case .deciding:
      scroll = ended ? nil : state
    case .horizontal:
      let start = contact ?? state.origin
      let factor = (precise ? 1 : 32) * scale
      guard factor > 0 else { return packets + cancel() }
      let x = min(CGFloat(width - 1), max(0, start.x + state.delta.x * factor))
      let point = CGPoint(x: x.rounded(), y: start.y)
      if contact == nil {
        guard abs(point.x - start.x) >= horizontalThreshold else {
          // Keep accumulating in Mac points, even in an enlarged window.
          state.delta = CGPoint(x: (x - start.x) / factor, y: 0)
          scroll = ended ? nil : state
          return packets
        }
        pendingHover = nil
        hover = nil
        packets.append(touch(.down, start))
      }
      state.delta = CGPoint(x: (x - point.x) / factor, y: 0)
      if point != contact { packets.append(move(from: start, to: point, at: now)) }
      scroll = state
      if ended { packets += finishScroll() }
    case .vertical:
      let dy = state.delta.y * (fine ? 0.4 : 1)
      state.delta = .zero
      if precise {
        // One Android wheel unit typically spans 64 dp. Let AppKit supply
        // acceleration and inertia, including its final fractional deltas.
        packets += vertical(&state, units: dy / 64)
      } else if dy != 0 {
        // Spread a discrete notch over a few frames. A reversal brakes
        // immediately instead of draining queued travel in the old direction.
        if dy * state.wheel < 0 { state.wheel = 0 }
        state.wheel = max(-3, min(3, state.wheel + dy * 0.5))
        if state.wheelTick == nil { packets += wheelStep(&state, now: now) }
      }
      state.released = ended || momentum
      scroll = phase == .momentumEnded ? nil : state
    }
    return packets
  }

  private func wheelStep(_ state: inout Scroll, now: TimeInterval) -> [ControlMessage] {
    let step = abs(state.wheel) < 0.045 ? state.wheel : state.wheel * 0.42
    state.wheel -= step
    state.wheelTick = state.wheel == 0 ? nil : now + 1.0 / 90
    return vertical(&state, units: step)
  }

  private func vertical(_ state: inout Scroll, units: Double) -> [ControlMessage] {
    state.fraction += units
    // Below about a pixel, many Android views round each event to zero.
    guard abs(state.fraction) >= 1.0 / 128 else { return [] }
    let amount = max(-2, min(2, state.fraction))
    state.fraction = amount - Double(ControlMessage.scrollFixedPoint(amount)) / 2048
    return [.scroll(x: Int32(state.origin.x), y: Int32(state.origin.y),
                    screenWidth: width, screenHeight: height, hscroll: 0, vscroll: amount)]
  }
}
