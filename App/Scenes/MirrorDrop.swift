import AppKit

/// What a drop onto the phone does, as the Android Emulator and scrcpy do it:
/// apps install, everything else is copied to the phone's Downloads.
struct MirrorDrop: Equatable {
  var apps: [URL] = []
  var files: [URL] = []

  init(urls: [URL]) {
    for url in urls {
      if ["apk", "xapk"].contains(url.pathExtension.lowercased()) { apps.append(url) } else { files.append(url) }
    }
  }

  /// Resolve concurrently but preserve Finder's order. On window close,
  /// stop waiting for providers even if a provider never calls back.
  @MainActor
  static func load(_ providers: [NSItemProvider]) async -> MirrorDrop {
    let (results, sender) = AsyncStream<(Int, URL?)>.makeStream()
    let loads = providers.enumerated().map { index, provider in
      provider.loadObject(ofClass: URL.self) { url, _ in
        sender.yield((index, url?.isFileURL == true ? url : nil))
      }
    }
    defer {
      sender.finish()
      if Task.isCancelled { loads.forEach { $0.cancel() } }
    }
    var urls = [URL?](repeating: nil, count: providers.count)
    for await (index, url) in results.prefix(providers.count) {
      urls[index] = url
    }
    return MirrorDrop(urls: Task.isCancelled ? [] : urls.compactMap { $0 })
  }

  var isEmpty: Bool { apps.isEmpty && files.isEmpty }

  /// Shown while the files are over the phone.
  var summary: String {
    switch (apps.isEmpty, files.isEmpty) {
    case (false, true): String(localized: "Install on the phone")
    case (true, false): String(localized: "Copy to the phone’s Downloads")
    default: String(localized: "Install apps and copy files to Downloads")
    }
  }
}

/// The phone screen's container. It takes file drops for the phone, with a
/// highlight while they're over it, and shows what happens to them after.
final class MirrorDropView: NSView {
  var onDrop: ((MirrorDrop) -> Void)?

  private let highlight = NSView()
  private let highlightLabel = PillLabel()
  private let toast = PillLabel()
  private var toastHide: DispatchWorkItem?

  override init(frame: NSRect) {
    super.init(frame: frame)
    registerForDraggedTypes([.fileURL])

    highlight.wantsLayer = true
    highlight.layer?.borderWidth = 3
    highlight.layer?.borderColor = NSColor.controlAccentColor.cgColor
    highlight.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.14).cgColor
    highlight.isHidden = true
    toast.isHidden = true
  }

  required init?(coder: NSCoder) { fatalError() }

  /// Call after the screen's own subviews are in, so these draw on top.
  func installOverlays(cornerRadius: CGFloat) {
    highlight.layer?.cornerRadius = cornerRadius
    highlight.layer?.cornerCurve = .continuous
    for view in [highlight, highlightLabel, toast] as [NSView] {
      addSubview(view)
      view.translatesAutoresizingMaskIntoConstraints = false
    }
    highlightLabel.isHidden = true
    NSLayoutConstraint.activate([
      highlight.leadingAnchor.constraint(equalTo: leadingAnchor),
      highlight.trailingAnchor.constraint(equalTo: trailingAnchor),
      highlight.topAnchor.constraint(equalTo: topAnchor),
      highlight.bottomAnchor.constraint(equalTo: bottomAnchor),
      highlightLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
      highlightLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
      highlightLabel.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32),
      toast.centerXAnchor.constraint(equalTo: centerXAnchor),
      toast.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -48),
      toast.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32),
    ])
  }

  // MARK: toast

  /// `progress` 0...1 shows a bar; `done` hides the toast a moment later.
  func showStatus(_ text: String, progress: Double? = nil, done: Bool = false) {
    toastHide?.cancel()
    toast.set(text, progress: progress)
    toast.isHidden = false
    guard done else { return }
    let work = DispatchWorkItem { [weak self] in self?.toast.isHidden = true }
    toastHide = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
  }

  // MARK: dragging destination

  private func drop(from info: NSDraggingInfo) -> MirrorDrop {
    let urls = info.draggingPasteboard.readObjects(
      forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    return MirrorDrop(urls: urls)
  }

  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    let drop = drop(from: sender)
    guard !drop.isEmpty else { return [] }
    highlightLabel.set(drop.summary, progress: nil)
    highlight.isHidden = false
    highlightLabel.isHidden = false
    return .copy
  }

  override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
    highlight.isHidden ? [] : .copy
  }

  override func draggingExited(_ sender: NSDraggingInfo?) { endHighlight() }
  override func draggingEnded(_ sender: NSDraggingInfo) { endHighlight() }

  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    let drop = drop(from: sender)
    endHighlight()
    guard !drop.isEmpty else { return false }
    onDrop?(drop)
    return true
  }

  private func endHighlight() {
    highlight.isHidden = true
    highlightLabel.isHidden = true
  }
}

/// A dark rounded label, legible over any screen, with an optional bar.
final class PillLabel: NSVisualEffectView {
  private let label = NSTextField(labelWithString: "")
  private let bar = NSProgressIndicator()

  override init(frame: NSRect) {
    super.init(frame: frame)
    material = .hudWindow
    blendingMode = .withinWindow
    state = .active
    appearance = NSAppearance(named: .darkAqua)
    wantsLayer = true
    layer?.cornerRadius = 12
    layer?.cornerCurve = .continuous
    layer?.masksToBounds = true

    label.font = .systemFont(ofSize: 12, weight: .semibold)
    label.textColor = .white
    label.alignment = .center
    label.maximumNumberOfLines = 2
    label.lineBreakMode = .byTruncatingMiddle
    bar.style = .bar
    bar.controlSize = .small
    bar.isIndeterminate = false
    bar.minValue = 0
    bar.maxValue = 1

    let stack = NSStackView(views: [label, bar])
    stack.orientation = .vertical
    stack.spacing = 6
    addSubview(stack)
    stack.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: topAnchor, constant: 8),
      stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
      stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
      stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
      bar.widthAnchor.constraint(equalToConstant: 140),
    ])
  }

  required init?(coder: NSCoder) { fatalError() }

  func set(_ text: String, progress: Double?) {
    label.stringValue = text
    bar.isHidden = progress == nil
    if let progress { bar.doubleValue = progress }
  }

  // Never in the way of the phone underneath.
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
