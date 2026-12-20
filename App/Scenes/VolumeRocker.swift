import AppKit
import QuartzCore
import ScrcpyClient

/// The phone's volume keys on the right edge of the bezel, where a phone has
/// them. At rest a sliver like the real keys; under the pointer they brighten
/// and widen into the screen's edge, so they're easy to hit. A press sends the
/// key; holding repeats it, as the phone's own keys do.
///
/// Shown only while audio is playing through the phone.
final class VolumeRockerView: NSView {
  enum Key: CaseIterable {
    case up, down
    var keycode: Int32 { self == .up ? 24 : 25 }  // KEYCODE_VOLUME_UP / _DOWN
    var shortcut: MirrorShortcut { self == .up ? .volumeUp : .volumeDown }
    var label: String { self == .up ? String(localized: "Volume Up") : String(localized: "Volume Down") }
  }

  /// Sends one key event: down (with its repeat count) or up.
  var onKey: ((Key, KeyEventAction, UInt32) -> Void)?

  /// Width of the bezel at the button's side.
  private let inset: CGFloat
  private let layers: [Key: CALayer]
  private let glyphs: [Key: CATextLayer]
  private var hovering = false
  private var hovered: Key?
  private var pressed: Key?
  private var repeats: UInt32 = 0
  private var repeatTimer: Timer?
  private var trackingArea: NSTrackingArea?

  /// Where the keys sit along the edge, as fractions of the bezel's height.
  private static let top: CGFloat = 0.2
  private static let keyHeight: CGFloat = 0.075
  private static let gap: CGFloat = 6
  /// How far a key reaches over the screen while the pointer is on it.
  private static let reach: CGFloat = 8
  /// First repeat, then every interval: NSButton's periodic defaults.
  private static let repeatDelay: TimeInterval = 0.4
  private static let repeatInterval: TimeInterval = 0.1

  init(inset: CGFloat) {
    self.inset = inset
    var layers: [Key: CALayer] = [:]
    var glyphs: [Key: CATextLayer] = [:]
    for key in Key.allCases {
      let layer = CALayer()
      layer.cornerCurve = .continuous
      let glyph = CATextLayer()
      glyph.string = key == .up ? "+" : "−"
      glyph.fontSize = 11
      glyph.alignmentMode = .center
      glyph.foregroundColor = NSColor.white.withAlphaComponent(0.8).cgColor
      glyph.opacity = 0
      layer.addSublayer(glyph)
      layers[key] = layer
      glyphs[key] = glyph
    }
    self.layers = layers
    self.glyphs = glyphs
    super.init(frame: .zero)
    wantsLayer = true
    layers.values.forEach { layer?.addSublayer($0) }
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityLabel(String(localized: "Volume"))
  }

  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override var mouseDownCanMoveWindow: Bool { false }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    glyphs.values.forEach { $0.contentsScale = window?.backingScaleFactor ?? 2 }
  }

  // MARK: geometry

  /// The key as drawn: a sliver in the bezel, wider while hovered.
  private func keyRect(_ key: Key, expanded: Bool) -> NSRect {
    let height = max(28, bounds.height * Self.keyHeight)
    let y = bounds.height * Self.top + (key == .up ? 0 : height + Self.gap)
    let width: CGFloat = expanded ? inset - 3 + Self.reach : 3
    return NSRect(x: bounds.width - 2 - width, y: y, width: width, height: height)
  }

  /// What a click hits: the whole bezel beside the key at rest (the sliver
  /// alone is too thin to aim at), the widened key while hovered.
  private func hitRect(_ key: Key) -> NSRect {
    let drawn = keyRect(key, expanded: hovering)
    return NSRect(x: min(drawn.minX, bounds.width - inset), y: drawn.minY,
                  width: bounds.width - min(drawn.minX, bounds.width - inset), height: drawn.height)
  }

  private func key(at point: NSPoint) -> Key? {
    Key.allCases.first { hitRect($0).contains(point) }
  }

  override func layout() {
    super.layout()
    updateTracking()
    redraw(animated: false)
  }

  private var trackingZone: NSRect {
    let up = keyRect(.up, expanded: true).union(hitRect(.up))
    let down = keyRect(.down, expanded: true).union(hitRect(.down))
    return up.union(down).insetBy(dx: -2, dy: -4)
  }

  private func updateTracking() {
    if let trackingArea { removeTrackingArea(trackingArea) }
    removeAllToolTips()
    let area = NSTrackingArea(rect: trackingZone,
                              options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways],
                              owner: self, userInfo: nil)
    addTrackingArea(area)
    trackingArea = area
    for key in Key.allCases {
      addToolTip(keyRect(key, expanded: true).union(hitRect(key)), owner: key.shortcut.tooltip(key.label) as NSString, userData: nil)
    }
  }

  private func redraw(animated: Bool) {
    CATransaction.begin()
    CATransaction.setDisableActions(!animated)
    CATransaction.setAnimationDuration(0.12)
    for key in Key.allCases {
      guard let layer = layers[key], let glyph = glyphs[key] else { continue }
      var rect = keyRect(key, expanded: hovering)
      if pressed == key { rect = rect.offsetBy(dx: 1, dy: 0) }
      layer.frame = rect
      layer.cornerRadius = hovering ? 4 : 1.5
      layer.backgroundColor = color(for: key).cgColor
      layer.borderWidth = hovering && hovered == key ? 1 : 0
      layer.borderColor = NSColor.white.withAlphaComponent(0.25).cgColor
      glyph.frame = CGRect(x: 0, y: (rect.height - 14) / 2, width: rect.width, height: 14)
      glyph.opacity = hovering && rect.width >= 10 ? 1 : 0
    }
    CATransaction.commit()
  }

  private func color(for key: Key) -> NSColor {
    if pressed == key { return NSColor(white: 0.14, alpha: 1) }
    if hovering { return NSColor(white: hovered == key ? 0.4 : 0.28, alpha: 1) }
    return NSColor(white: 0.3, alpha: 1)
  }

  // MARK: hit testing

  override func hitTest(_ point: NSPoint) -> NSView? {
    guard !isHidden, let superview else { return nil }
    return key(at: convert(point, from: superview)) == nil ? nil : self
  }

  // MARK: pointer

  override func mouseEntered(with event: NSEvent) { pointerMoved(event) }
  override func mouseMoved(with event: NSEvent) { pointerMoved(event) }

  override func mouseExited(with event: NSEvent) {
    guard pressed == nil else { return }
    hovering = false
    hovered = nil
    redraw(animated: true)
  }

  private func pointerMoved(_ event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)
    let over = trackingZone.contains(point)
    let key = over ? key(at: point) : nil
    guard over != hovering || key != hovered else { return }
    hovering = over
    hovered = key
    redraw(animated: true)
  }

  override func mouseDown(with event: NSEvent) {
    guard let key = key(at: convert(event.locationInWindow, from: nil)) else { return }
    press(key)
  }

  override func mouseDragged(with event: NSEvent) {
    guard let pressed else { return }
    // Sliding off the key lets go of it, like a button.
    if !hitRect(pressed).insetBy(dx: -6, dy: -6).contains(convert(event.locationInWindow, from: nil)) { release() }
  }

  override func mouseUp(with event: NSEvent) { release() }

  override func viewWillMove(toWindow newWindow: NSWindow?) {
    if newWindow == nil { release() }
    super.viewWillMove(toWindow: newWindow)
  }

  override var isHidden: Bool {
    didSet { if isHidden { release(); hovering = false; hovered = nil } }
  }

  private func press(_ key: Key) {
    release()
    pressed = key
    repeats = 0
    onKey?(key, .down, 0)
    redraw(animated: true)
    repeatTimer = Timer.scheduledTimer(withTimeInterval: Self.repeatDelay, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated { self?.startRepeating() }
    }
  }

  private func startRepeating() {
    repeatTimer = Timer.scheduledTimer(withTimeInterval: Self.repeatInterval, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, let key = self.pressed else { return }
        self.repeats += 1
        self.onKey?(key, .down, self.repeats)
      }
    }
  }

  private func release() {
    repeatTimer?.invalidate()
    repeatTimer = nil
    guard let key = pressed else { return }
    pressed = nil
    onKey?(key, .up, 0)
    redraw(animated: true)
  }

  // MARK: accessibility

  /// Kept, not made per call: VoiceOver reads them after the call returns.
  private lazy var keyElements: [KeyElement] = Key.allCases.map { KeyElement(key: $0, parent: self) }

  override func accessibilityChildren() -> [Any]? {
    guard !isHidden else { return [] }
    for element in keyElements {
      element.setAccessibilityFrameInParentSpace(keyRect(element.key, expanded: true))
    }
    return keyElements
  }

  fileprivate func tap(_ key: Key) {
    onKey?(key, .down, 0)
    onKey?(key, .up, 0)
  }

  private final class KeyElement: NSAccessibilityElement {
    let key: Key
    init(key: Key, parent: VolumeRockerView) {
      self.key = key
      super.init()
      setAccessibilityParent(parent)
      setAccessibilityRole(.button)
      setAccessibilityLabel(key.label)
    }
    override func accessibilityPerformPress() -> Bool {
      guard let parent = accessibilityParent() as? VolumeRockerView else { return false }
      Task { @MainActor [key] in parent.tap(key) }
      return true
    }
  }
}
