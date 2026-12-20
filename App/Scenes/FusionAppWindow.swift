import AppKit
import SwiftUI
import CoreVideo
import CoreMedia
import FusionEngine
import MirrorEngine
import ScrcpyClient
import SharedModels

/// One desktop or freeform app per window, with its own display and keyboard.
@MainActor
final class FusionAppWindowController: NSWindowController, NSToolbarDelegate {
  let renderer: MetalFrameRenderer
  let eventView: MirrorEventView
  private let capture: WindowCapture
  let appLabel: String

  private var fusion: FusionSession?
  private var clipboardBridge: ClipboardBridge?

  func applyClipboardSync(_ on: Bool) {
    clipboardBridge?.enabled = on
  }

  private var currentDeviceSize: CGSize = .zero
  private var isPinned = false
  private let statusModel = FusionStatusModel()

  /// Opens the virtual display for this window, sized for `DesktopDisplay`.
  /// Set by SessionCoordinator before `start()`; run again to reconnect.
  var launch: (@MainActor (DesktopDisplay) async throws -> FusionSession)?
  /// Runs once as the window closes, however it closes (red button, failed
  /// launch, phone gone), before anything is torn down.
  var onClose: (() -> Void)?

  private let mirrorContainer = NSView()
  private let connectionOverlay = ConnectionOverlayView()
  private var launchTask: Task<Void, Never>?
  private var teardownTask: Task<Void, Never>?
  private var observers: [NSObjectProtocol] = []
  /// The display the current session was opened with, and the size last
  /// asked of it since.
  private var display: DesktopDisplay?
  private var requestedSize: (width: Int, height: Int)?
  private var resizePending = false
  /// The largest picture the phone's encoder turned out to take, if smaller
  /// than asked.
  private var encoderLongSide: Int?

  init(appLabel: String, wireless: Bool = false) throws {
    let renderer = try MetalFrameRenderer(wireless: wireless)
    self.renderer = renderer
    self.eventView = MirrorEventView(layer: renderer.layer, desktop: true)
    self.eventView.onPointerActivity = { [weak renderer] in renderer?.noteInteraction() }
    self.appLabel = appLabel
    self.capture = WindowCapture(renderer: renderer, source: appLabel)

    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1600, height: 900),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered,
      defer: false
    )
    window.title = appLabel
    // Keep the normal opaque titlebar/toolbar — transparent titlebar leaves the
    // toolbar buttons floating over the Android desktop content; on a white
    // background (e.g. Samsung home) the SF Symbols become invisible.
    window.toolbarStyle = .unified

    // Composite the Metal mirror + a status footer in one vertical stack so the
    // window has a visible bottom edge against white Android wallpapers and
    // surfaces device/connection info at a glance.
    for view in [eventView, connectionOverlay] as [NSView] {
      mirrorContainer.addSubview(view)
      view.translatesAutoresizingMaskIntoConstraints = false
      NSLayoutConstraint.activate([
        view.leadingAnchor.constraint(equalTo: mirrorContainer.leadingAnchor),
        view.trailingAnchor.constraint(equalTo: mirrorContainer.trailingAnchor),
        view.topAnchor.constraint(equalTo: mirrorContainer.topAnchor),
        view.bottomAnchor.constraint(equalTo: mirrorContainer.bottomAnchor),
      ])
    }
    let host = FusionWindowContent(
      mirror: mirrorContainer,
      status: statusModel
    )
    window.contentView = NSHostingView(rootView: host)
    window.contentMinSize = NSSize(width: 640, height: 420)
    window.setFrame(Self.initialFrame(for: window), display: false)

    super.init(window: window)
    connectionOverlay.onRetry = { [weak self] in self?.reconnect() }
    let center = NotificationCenter.default
    observers.append(center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.tearDown() }
    })
    observers.append(center.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.windowResized() }
    })
    observers.append(center.addObserver(forName: NSWindow.didEndLiveResizeNotification, object: window, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.sendResize() }
    })

    let toolbar = NSToolbar(identifier: "io.github.vzts.aphonemirroring.fusion.toolbar")
    toolbar.delegate = self
    toolbar.displayMode = .iconOnly
    toolbar.allowsUserCustomization = false
    window.toolbar = toolbar

    renderer.onDimensionsChanged = { [weak self] size in
      Task { @MainActor in self?.applyDimensions(size) }
    }

  }

  required init?(coder: NSCoder) { fatalError() }

  override func close() {
    tearDown()
    super.close()
  }

  private var didTearDown = false

  /// Opens the display for the window as it is now laid out.
  func start() {
    launchTask = Task { [weak self] in await self?.open(reconnecting: false) }
  }

  /// Waits for the session to be stopped after the window closed.
  func waitUntilStopped() async {
    await teardownTask?.value
  }

  /// Runs once, however the window closes: the red button skips close().
  private func tearDown() {
    guard !didTearDown else { return }
    didTearDown = true
    // A launch still opening the display stops what it started on the phone.
    let pendingLaunch = launchTask
    pendingLaunch?.cancel()
    launchTask = nil
    launch = nil
    observers.forEach(NotificationCenter.default.removeObserver)
    observers.removeAll()
    connectionOverlay.onRetry = nil
    unbindControl()
    renderer.onDimensionsChanged = nil
    let session = fusion?.mirrorSession
    session?.onUnexpectedEnd = nil
    fusion = nil
    teardownTask = Task { [capture] in
      async let finish: Void = capture.finish()
      await pendingLaunch?.value
      await session?.stop()
      await finish
    }
    onClose?()
    onClose = nil
  }

  // MARK: session

  private var recovery = StreamRecovery()

  /// Opens the display. A first open that fails says why and closes the
  /// window; a reconnect retries, then offers Retry.
  private func open(reconnecting: Bool) async {
    if reconnecting { connectionOverlay.show(.reconnecting) }
    var lastError: Error?
    for delay in reconnecting ? StreamRecovery.delays : [.zero] {
      if delay > .zero { try? await Task.sleep(for: delay) }
      guard !Task.isCancelled, !didTearDown, let launch else { return }
      guard let display = layoutDisplay() else {
        connectionOverlay.show(.disconnected)
        return
      }
      do {
        let session = try await launch(display)
        guard !Task.isCancelled, !didTearDown else {
          await session.mirrorSession.stop()
          return
        }
        guard session.mirrorSession.state == .streaming else {
          await session.mirrorSession.stop()
          lastError = DroidMirroringError.scrcpyProtocol("Desktop stream ended during launch")
          continue
        }
        attach(session, display: display)
        connectionOverlay.show(.hidden)
        return
      } catch is CancellationError {
        return
      } catch {
        lastError = error
      }
    }
    guard !didTearDown, !Task.isCancelled else { return }
    if reconnecting {
      connectionOverlay.show(.disconnected)
    } else {
      if let lastError { NSAlert(error: lastError).runModal() }
      close()
    }
  }

  /// The display for the mirror area at its current size and screen.
  private func layoutDisplay() -> DesktopDisplay? {
    guard let window else { return nil }
    window.contentView?.layoutSubtreeIfNeeded()
    let size = mirrorContainer.bounds.size
    guard size.width > 0, size.height > 0 else { return nil }
    return DesktopDisplay(points: size, backingScale: window.backingScaleFactor)
  }

  private func unbindControl() {
    eventView.bindControl(nil)
    clipboardBridge?.stop()
    clipboardBridge = nil
  }

  private func attach(_ session: FusionSession, display: DesktopDisplay) {
    fusion = session
    self.display = display
    encoderLongSide = nil
    requestedSize = (display.width, display.height)
    session.mirrorSession.onUnexpectedEnd = { [weak self, weak stream = session.mirrorSession] _ in
      Task { @MainActor in
        guard let stream, self?.fusion?.mirrorSession === stream else { return }
        self?.sessionEnded()
      }
    }
    capture.beginStream()
    eventView.bindControl(session.mirrorSession.control)
    if let reader = session.mirrorSession.deviceMessageReader {
      let bridge = ClipboardBridge(reader: reader)
      bridge.enabled = UserDefaults.standard.object(forKey: "mirror.clipboardSync") as? Bool ?? true
      bridge.start()
      clipboardBridge = bridge
    }
    statusModel.deviceName = session.mirrorSession.deviceName
    statusModel.displayId = session.virtualDisplayId
    applyDimensions(CGSize(
      width: Int(session.mirrorSession.dimensions.width),
      height: Int(session.mirrorSession.dimensions.height)
    ))
    // The window may have been resized while the display was opening.
    sendResize()
  }

  /// The server died or the picture couldn't recover. The display went with
  /// it; open a new one in this window.
  private func sessionEnded() {
    guard !didTearDown, let ended = fusion else { return }
    ended.mirrorSession.onUnexpectedEnd = nil
    unbindControl()
    connectionOverlay.show(.reconnecting)
    fusion = nil
    let retry = recovery.shouldRetry()
    launchTask = Task { [weak self] in
      await ended.mirrorSession.stop()
      guard !Task.isCancelled, let self, !self.didTearDown else { return }
      if retry { await self.open(reconnecting: true) }
      else { self.connectionOverlay.show(.disconnected) }
    }
  }

  private func reconnect() {
    guard !didTearDown, fusion == nil, connectionOverlay.mode == .disconnected else { return }
    recovery = StreamRecovery()
    connectionOverlay.show(.reconnecting)
    launchTask = Task { [weak self] in await self?.open(reconnecting: true) }
  }

  // MARK: resize

  /// The display follows the window (flex display). During a live resize ask
  /// at most every 300 ms, the server's own pace; the end sends the final size.
  private func windowResized() {
    guard fusion != nil, !resizePending else { return }
    resizePending = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
      MainActor.assumeIsolated {
        self?.resizePending = false
        self?.sendResize()
      }
    }
  }

  private func sendResize() {
    // A recording keeps one frame size; the display follows once it stops.
    guard let display, let writer = fusion?.mirrorSession.control, !capture.isRecording else { return }
    let size = display.resized(to: mirrorContainer.bounds.size, maxLongSide: encoderLongSide ?? DesktopDisplay.maxLongSide)
    guard requestedSize.map({ $0 != size }) ?? true else { return }
    requestedSize = size
    writer.enqueue(.resizeDisplay(width: UInt16(size.width), height: UInt16(size.height)))
  }

  // MARK: NSToolbarDelegate

  private enum ToolbarID {
    static let screenshot = NSToolbarItem.Identifier("aphonemirroring.fusion.screenshot")
    static let record     = NSToolbarItem.Identifier("aphonemirroring.fusion.record")
    static let pin        = NSToolbarItem.Identifier("aphonemirroring.fusion.pin")
  }

  func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    [.flexibleSpace, ToolbarID.screenshot, ToolbarID.record, ToolbarID.pin, .flexibleSpace]
  }

  func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    toolbarDefaultItemIdentifiers(toolbar) + [.space]
  }

  func toolbar(_ toolbar: NSToolbar,
               itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
               willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
    switch itemIdentifier {
    case ToolbarID.screenshot: return makeItem(itemIdentifier, label: String(localized: "Take Screenshot"), symbol: "camera", action: #selector(takeScreenshot))
    case ToolbarID.record:     return makeItem(itemIdentifier, label: String(localized: "Record"), symbol: "record.circle", action: #selector(toggleRecord))
    case ToolbarID.pin:        return makeItem(itemIdentifier, label: String(localized: "Keep Window on Top"), symbol: "pin", action: #selector(togglePin))
    default: return nil
    }
  }

  private func makeItem(_ id: NSToolbarItem.Identifier, label: String, symbol: String, action: Selector) -> NSToolbarItem {
    let item = NSToolbarItem(itemIdentifier: id)
    item.label = label
    item.paletteLabel = label
    item.toolTip = label
    item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
    item.target = self
    item.action = action
    item.isBordered = true
    return item
  }

  // MARK: toolbar actions

  @objc private func takeScreenshot() {
    capture.takeScreenshot { [weak self] error in
      guard let self, !self.didTearDown, let error else { return }
      self.showAlert(error)
    }
  }

  @objc private func toggleRecord() {
    do {
      try capture.toggleRecording { [weak self] error in
        guard let self, !self.didTearDown else { return }
        self.showAlert(error)
      }
      window?.toolbar?.validateVisibleItems()
      if !capture.isRecording { sendResize() }
    } catch {
      showAlert(error)
    }
  }

  @objc private func togglePin() {
    isPinned.toggle()
    window?.level = isPinned ? .floating : .normal
    window?.toolbar?.validateVisibleItems()
  }

  // MARK: window adapt

  private func applyDimensions(_ size: CGSize) {
    guard !didTearDown, size.width > 0, size.height > 0 else { return }
    let previous = currentDeviceSize
    currentDeviceSize = size
    fitDisplayToEncoder(delivered: size, previous: previous)
    eventView.deviceDimensions = size
    statusModel.resolution = "\(Int(size.width))×\(Int(size.height))"
  }

  /// An encoder that can't take the display's size makes the server encode a
  /// smaller picture of it — the top-left part, cut off. A new size that's
  /// neither the one before (frames still in flight during a resize) nor
  /// the one asked for is that smaller picture: fit the display to it.
  private func fitDisplayToEncoder(delivered: CGSize, previous: CGSize) {
    guard fusion != nil, let requested = requestedSize, delivered != previous else { return }
    let got = Int(max(delivered.width, delivered.height))
    guard got + 16 < max(requested.width, requested.height) else { return }
    encoderLongSide = got
    sendResize()
  }

  /// A 16:10 desktop filling most of the screen. The display is then sized
  /// from the window, not the other way round.
  private static func initialFrame(for window: NSWindow) -> NSRect {
    let visible = (window.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    var content = CGSize(width: visible.width * 0.85, height: visible.height * 0.85)
    if content.width / content.height > 1.6 {
      content.width = content.height * 1.6
    } else {
      content.height = content.width / 1.6
    }
    var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: content))
    frame.origin = CGPoint(x: visible.midX - frame.width / 2, y: visible.midY - frame.height / 2)
    return frame
  }

  private func showAlert(_ error: Error) {
    let alert = NSAlert(error: error)
    if let window { alert.beginSheetModal(for: window) }
    else { alert.runModal() }
  }
}

// MARK: SwiftUI content + status model

@MainActor
final class FusionStatusModel: ObservableObject {
  @Published var deviceName: String = ""
  @Published var displayId: Int = -1
  @Published var resolution: String = ""
}

/// Vertical stack: Metal mirror view on top, a thin status footer at the bottom.
/// The footer pins the visible bottom edge of the window so it doesn't get lost
/// against a light-themed Android desktop.
private struct FusionWindowContent: View {
  let mirror: NSView
  @ObservedObject var status: FusionStatusModel

  var body: some View {
    VStack(spacing: 0) {
      MirrorViewHost(view: mirror)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      Divider()
      HStack(spacing: 8) {
        Image(systemName: "display").foregroundStyle(.tint)
        Text(status.deviceName.isEmpty ? "Android" : status.deviceName)
          .font(.caption.weight(.medium))
        Text(verbatim: "·").foregroundStyle(.tertiary)
        Text(verbatim: status.resolution).font(.caption.monospacedDigit())
          .foregroundStyle(.secondary)
        if status.displayId >= 0 {
          Text(verbatim: "·").foregroundStyle(.tertiary)
          Text("Display \(status.displayId)").font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
        Spacer()
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 6)
      .background(.background.secondary)
    }
  }
}

private struct MirrorViewHost: NSViewRepresentable {
  let view: NSView
  func makeNSView(context: Context) -> NSView { view }
  func updateNSView(_ nsView: NSView, context: Context) {}
}

extension FusionAppWindowController: NSToolbarItemValidation {
  func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
    if item.itemIdentifier == ToolbarID.record {
      let title = capture.isRecording ? String(localized: "Stop Recording") : String(localized: "Start Recording")
      item.label = title
      item.toolTip = title
      item.image = NSImage(systemSymbolName: capture.isRecording ? "stop.circle.fill" : "record.circle",
                           accessibilityDescription: title)
    }
    if item.itemIdentifier == ToolbarID.pin {
      item.image = NSImage(
        systemSymbolName: isPinned ? "pin.fill" : "pin",
        accessibilityDescription: String(localized: "Keep Window on Top")
      )
    }
    return true
  }
}
