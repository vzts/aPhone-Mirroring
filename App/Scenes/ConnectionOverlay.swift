import AppKit

/// Covers the phone screen while its stream is down. The last frame stays,
/// dimmed, under a spinner; once reconnecting gives up, a Retry button takes
/// the spinner's place. It takes every click meanwhile, so nothing reaches
/// the phone half-connected.
final class ConnectionOverlayView: NSView {
  enum Mode { case hidden, reconnecting, disconnected }

  var onRetry: (() -> Void)?
  private(set) var mode: Mode = .hidden

  private let spinner = NSProgressIndicator()
  private let label = NSTextField(labelWithString: "")
  private let retryButton = NSButton(title: String(localized: "Retry now"), target: nil, action: nil)
  private var reveal: DispatchWorkItem?

  /// Recoveries quicker than this never flash the overlay.
  private static let revealDelay: TimeInterval = 0.7

  init() {
    super.init(frame: .zero)
    wantsLayer = true
    layer?.backgroundColor = NSColor.black.withAlphaComponent(0.4).cgColor
    appearance = NSAppearance(named: .darkAqua)

    spinner.style = .spinning
    spinner.controlSize = .regular
    spinner.isDisplayedWhenStopped = false

    label.font = .systemFont(ofSize: 13, weight: .semibold)
    label.textColor = .white
    label.alignment = .center
    label.maximumNumberOfLines = 3
    label.lineBreakMode = .byWordWrapping

    retryButton.target = self
    retryButton.action = #selector(retry)
    retryButton.bezelStyle = .push
    retryButton.keyEquivalent = "\r"

    let stack = NSStackView(views: [spinner, label, retryButton])
    stack.orientation = .vertical
    stack.alignment = .centerX
    stack.spacing = 10

    // A dark HUD panel keeps the text legible over any screen, light or dark.
    let panel = NSVisualEffectView()
    panel.material = .hudWindow
    panel.blendingMode = .withinWindow
    panel.state = .active
    panel.wantsLayer = true
    panel.layer?.cornerRadius = 14
    panel.layer?.cornerCurve = .continuous
    panel.layer?.masksToBounds = true
    panel.addSubview(stack)
    addSubview(panel)
    panel.translatesAutoresizingMaskIntoConstraints = false
    stack.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: panel.topAnchor, constant: 16),
      stack.bottomAnchor.constraint(equalTo: panel.bottomAnchor, constant: -16),
      stack.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 20),
      stack.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -20),
      panel.centerXAnchor.constraint(equalTo: centerXAnchor),
      panel.centerYAnchor.constraint(equalTo: centerYAnchor),
      panel.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 16),
      label.widthAnchor.constraint(lessThanOrEqualToConstant: 220),
    ])

    isHidden = true
    alphaValue = 0
  }

  required init?(coder: NSCoder) { fatalError() }

  func show(_ mode: Mode) {
    guard mode != self.mode else { return }
    self.mode = mode
    reveal?.cancel()
    reveal = nil
    switch mode {
    case .hidden:
      spinner.stopAnimation(nil)
      NSAnimationContext.runAnimationGroup({ ctx in
        ctx.duration = 0.15
        animator().alphaValue = 0
      }, completionHandler: { [weak self] in
        Task { @MainActor in
          guard let self, self.mode == .hidden else { return }
          self.isHidden = true
        }
      })
    case .reconnecting:
      label.stringValue = String(localized: "Reconnecting…")
      retryButton.isHidden = true
      spinner.startAnimation(nil)
      // Block input at once; only become visible if it takes a moment.
      isHidden = false
      let work = DispatchWorkItem { [weak self] in self?.fade(to: 1) }
      reveal = work
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.revealDelay, execute: work)
    case .disconnected:
      label.stringValue = String(localized: "Couldn't start mirroring")
      spinner.stopAnimation(nil)
      retryButton.isHidden = false
      isHidden = false
      fade(to: 1)
    }
  }

  private func fade(to alpha: CGFloat) {
    NSAnimationContext.runAnimationGroup { ctx in
      ctx.duration = 0.2
      animator().alphaValue = alpha
    }
  }

  @objc private func retry() { onRetry?() }

  // Swallow input that would otherwise land on the mirrored screen.
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard !isHidden, frame.contains(point) else { return nil }
    return super.hitTest(point) ?? self
  }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func mouseDown(with event: NSEvent) {}
  override func rightMouseDown(with event: NSEvent) {}
  override func otherMouseDown(with event: NSEvent) {}
  override func scrollWheel(with event: NSEvent) {}
  override func magnify(with event: NSEvent) {}
}
