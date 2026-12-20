import AppKit
import Combine
import ADBKit
import CoreVideo
import CoreMedia
import MirrorEngine
import ScrcpyClient
import SharedModels
import SwiftUI
import os

private let log = Logger(subsystem: "io.github.vzts.aphonemirroring", category: "mirror-window")

/// Free-standing mirror window. One per device.
@MainActor
final class MirrorWindowController: NSWindowController, NSWindowDelegate {
  let renderer: MetalFrameRenderer
  let session: MirrorSession
  let eventView: MirrorEventView
  private let capture: WindowCapture
  private var titlebarControls: MirrorTitlebarControls?
  /// The rounded phone screen (mirror view's container), for the shutter flash.
  private weak var screenView: NSView?

  private var currentDeviceSize: CGSize = .zero
  private var hasSetInitialFrame = false
  private var isPinned = false
  /// "mac" | "phone" | "none" — persisted in UserDefaults
  private var audioOutput: String {
    UserDefaults.standard.string(forKey: "mirror.audioOutput") ?? "mac"
  }
  private var clipboardBridge: ClipboardBridge?
  let deviceDisplayName: String

  private let adb = ADBClient()
  private var wakefulness: PhoneWakefulness?
  private var screenEvents: Task<Void, Never>?
  private var screenStatePoller: Task<Void, Never>?
  private var screenCheck = 0
  private var keepAwakeTask: Task<Void, Never>?
  /// Settings › Mirroring › Turn off phone screen while mirroring, applied live.
  private var autoScreenOffEnabled = false
  /// How the phone was muted for the "None" sound mode, to undo it the same way.
  private var phoneMute: MediaVolume.Mute?
  private var phoneAudioTask: Task<Void, Never>?

  // iPhone-Mirroring-style chrome auto-hide.
  // Starts true so the initial setChrome(revealed: false) actually hides it.
  private var chromeRevealed = true
  private var chromeHideTimer: Timer?
  private var mouseMonitor: Any?
  static let bezelInset: CGFloat = 8
  private static let bezelCornerRadius: CGFloat = 34
  private static let innerCornerRadius: CGFloat = 26
  /// Empty strip above the phone bezel — gives traffic lights and the overlay
  /// HUD their own real estate so they don't crowd the Android status bar.
  private static let chromeStrip: CGFloat = 32

  /// Set by SessionCoordinator after the controller is created.
  var deviceSerial: String?
  /// Actual preset of this stream, including during a network handoff.
  var lowDataActive = false
  var recovery = StreamRecovery()
  var isRestarting = false
  var restartPending = false
  var onClose: (() -> Void)?
  private var teardownTask: Task<Void, Never>?
  private var navigationTask: Task<Void, Never>?

  enum ConnectionState { case connected, reconnecting, disconnected }
  /// Driven by SessionCoordinator when the stream drops and comes back.
  var connectionState: ConnectionState = .connected {
    didSet {
      guard connectionState != oldValue else { return }
      switch connectionState {
      case .connected: connectionOverlay.show(.hidden)
      case .reconnecting: connectionOverlay.show(.reconnecting)
      case .disconnected: connectionOverlay.show(.disconnected)
      }
    }
  }
  /// The overlay's Retry button, and waking the Mac while disconnected.
  var onRetry: (() -> Void)?
  private let connectionOverlay = ConnectionOverlayView()
  private let volumeRocker = VolumeRockerView(inset: MirrorWindowController.bezelInset)
  private var wakeObserver: NSObjectProtocol?
  #if DEBUG
  private var debugObserver: NSObjectProtocol?
  private var debugCloseObserver: NSObjectProtocol?
  private var debugDesktopObserver: NSObjectProtocol?
  private var debugDropObserver: NSObjectProtocol?
  #endif

  init(deviceName: String, wireless: Bool = false) throws {
    let renderer = try MetalFrameRenderer(wireless: wireless)
    self.renderer = renderer
    self.eventView = MirrorEventView(layer: renderer.layer)
    self.eventView.onPointerActivity = { [weak renderer] in renderer?.noteInteraction() }
    self.session = MirrorSession { pixelBuffer, pts in
      renderer.render(pixelBuffer: pixelBuffer, pts: pts)
    }
    self.deviceDisplayName = deviceName.isEmpty ? "Mirror" : deviceName
    self.capture = WindowCapture(renderer: renderer, source: deviceDisplayName)

    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 360, height: 720),
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered,
      defer: false
    )
    // iPhone-Mirroring look: clear background, transparent titlebar with no
    // title text, soft drop shadow follows the rounded phone-bezel content.
    window.title = ""
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    window.titlebarSeparatorStyle = .none
    window.isMovableByWindowBackground = true
    window.backgroundColor = .clear
    window.isOpaque = false
    window.hasShadow = true
    window.toolbarStyle = .unified
    window.contentAspectRatio = NSSize(
      width: ConnectWindowController.defaultDevice.width + 2 * Self.bezelInset,
      height: ConnectWindowController.defaultDevice.height + Self.chromeStrip + 2 * Self.bezelInset
    )

    // Wrap the Metal eventView in a rounded black phone-shell view.
    // Putting the inner-rounded mask on a *parent* NSView (instead of the
    // Metal layer itself) gives a clean clip — CAMetalLayer's own
    // cornerRadius/masksToBounds is flaky during resize animations.
    let screenClip = MirrorDropView()
    screenClip.wantsLayer = true
    screenClip.layer?.cornerRadius = Self.innerCornerRadius
    screenClip.layer?.cornerCurve = .continuous
    screenClip.layer?.masksToBounds = true
    screenClip.layer?.backgroundColor = NSColor.black.cgColor
    screenClip.addSubview(eventView)
    eventView.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      eventView.leadingAnchor.constraint(equalTo: screenClip.leadingAnchor),
      eventView.trailingAnchor.constraint(equalTo: screenClip.trailingAnchor),
      eventView.topAnchor.constraint(equalTo: screenClip.topAnchor),
      eventView.bottomAnchor.constraint(equalTo: screenClip.bottomAnchor),
    ])
    screenClip.addSubview(connectionOverlay)
    connectionOverlay.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      connectionOverlay.leadingAnchor.constraint(equalTo: screenClip.leadingAnchor),
      connectionOverlay.trailingAnchor.constraint(equalTo: screenClip.trailingAnchor),
      connectionOverlay.topAnchor.constraint(equalTo: screenClip.topAnchor),
      connectionOverlay.bottomAnchor.constraint(equalTo: screenClip.bottomAnchor),
    ])
    screenClip.installOverlays(cornerRadius: Self.innerCornerRadius)
    self.screenView = screenClip
    let bezel = PhoneBezelView(
      content: screenClip,
      inset: Self.bezelInset,
      cornerRadius: Self.bezelCornerRadius
    )
    bezel.addSubview(volumeRocker)
    volumeRocker.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      volumeRocker.trailingAnchor.constraint(equalTo: bezel.trailingAnchor),
      volumeRocker.topAnchor.constraint(equalTo: bezel.topAnchor),
      volumeRocker.bottomAnchor.constraint(equalTo: bezel.bottomAnchor),
      volumeRocker.widthAnchor.constraint(equalToConstant: Self.bezelInset + 14),
    ])

    // Container that hosts both the phone bezel and the chrome strip above it.
    // Window background stays clear, so only the bezel (and overlay) cast a
    // shadow — the chrome strip is invisible until the HUD bar fades in.
    let container = NSView()
    container.wantsLayer = true
    container.layer?.backgroundColor = NSColor.clear.cgColor
    container.addSubview(bezel)
    bezel.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      bezel.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      bezel.trailingAnchor.constraint(equalTo: container.trailingAnchor),
      bezel.bottomAnchor.constraint(equalTo: container.bottomAnchor),
      bezel.topAnchor.constraint(equalTo: container.topAnchor, constant: Self.chromeStrip),
    ])

    window.contentView = container
    window.isReleasedWhenClosed = false
    if let last = MirrorFramePersistence.lastFrame(),
       NSScreen.screens.contains(where: { $0.visibleFrame.intersects(last) }) {
      // Open where the phone was; the real aspect is applied on the first frame.
      window.setFrame(MirrorFramePersistence.fit(last, aspect: window.contentAspectRatio, in: window), display: false)
    } else {
      window.setFrame(PhoneWindowSizing.defaultFrame(aspect: window.contentAspectRatio, in: window, screen: NSScreen.main), display: false)
    }
    super.init(window: window)
    window.delegate = self
    connectionOverlay.onRetry = { [weak self] in self?.onRetry?() }
    (screenView as? MirrorDropView)?.onDrop = { [weak self] drop in self?.handleDrop(drop) }
    volumeRocker.onKey = { [weak self] key, action, repeats in
      self?.session.control?.enqueue(.keycode(key.keycode, action: action, repeatCount: repeats))
    }
    volumeRocker.isHidden = audioOutput != "phone"
    #if DEBUG
    // Debug builds only, for testing recovery:
    // `notifyutil`-style post of io.github.vzts.aphonemirroring.debug.invalidateDecoder.
    debugObserver = DistributedNotificationCenter.default().addObserver(
      forName: Notification.Name("io.github.vzts.aphonemirroring.debug.invalidateDecoder"), object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.session.simulateDecoderInvalidation() }
    }
    // The More menu's Desktop Mode item.
    debugDesktopObserver = DistributedNotificationCenter.default().addObserver(
      forName: Notification.Name("io.github.vzts.aphonemirroring.debug.openDesktop"), object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.openDesktop() }
    }
    // What a drop delivers, without a drag: userInfo["paths"] = [String].
    debugDropObserver = DistributedNotificationCenter.default().addObserver(
      forName: Notification.Name("io.github.vzts.aphonemirroring.debug.drop"), object: nil, queue: .main
    ) { [weak self] note in
      let paths = note.userInfo?["paths"] as? [String] ?? []
      MainActor.assumeIsolated { self?.handleDrop(MirrorDrop(urls: paths.map { URL(fileURLWithPath: $0) })) }
    }
    // The red button's path (NSWindow.close), without bringing the app forward.
    debugCloseObserver = DistributedNotificationCenter.default().addObserver(
      forName: Notification.Name("io.github.vzts.aphonemirroring.debug.closeWindow"), object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.window?.close() }
    }
    #endif
    wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.connectionState == .disconnected else { return }
        self.onRetry?()
      }
    }

    // iPhone-Mirroring-style title bar: traffic lights on the left, Android
    // navigation on the right, both revealed when the pointer nears the top.
    let controls = MirrorTitlebarControls(
      onBack: { [weak self] in self?.sendBack() },
      onHome: { [weak self] in self?.sendHome() },
      onRecents: { [weak self] in self?.sendRecents() },
      onScreenshot: { [weak self] in self?.takeScreenshot() },
      onRecord: { [weak self] in self?.toggleRecord() },
      onRotate: { [weak self] in self?.rotateDevice() },
      onTogglePhoneScreen: { [weak self] in
        // Same single setting as Settings › Mirroring, so both always agree.
        guard let self else { return }
        SessionCoordinator.shared.setPhoneScreenOff(!self.autoScreenOffEnabled)
      },
      onMore: { [weak self] anchor in self?.showMoreMenu(anchor: anchor) }
    )
    self.titlebarControls = controls
    controls.setNavigationVisible(Self.showsNavigationButtons)
    container.addSubview(controls)
    controls.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      controls.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -6),
      controls.centerYAnchor.constraint(equalTo: container.topAnchor, constant: Self.chromeStrip / 2),
    ])

    renderer.onDimensionsChanged = { [weak self] size in
      Task { @MainActor in self?.applyDimensions(size) }
    }


    // Hide all chrome by default; cursor near the top edge fades it back in.
    DispatchQueue.main.async { [weak self] in
      self?.setChrome(revealed: false, animated: false)
      window.invalidateShadow()
    }
    let mask: NSEvent.EventTypeMask = [
      .mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown,
      .leftMouseDragged, .scrollWheel, .keyDown,
    ]
    mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
      if let self, event.window === self.window {
        // ⌘. — toggle the More panel (keyboard shortcut).
        if event.type == .keyDown,
           event.keyCode == 47,   // "." key
           event.modifierFlags.contains(.command) {
          Task { @MainActor in
            if let moreBtn = self.titlebarControls?.moreButton {
              self.showMoreMenu(anchor: moreBtn)
            }
          }
          return nil  // consume the event
        }
        // AppKit delivers local events on the main thread. Keep a high-rate
        // drag from queuing an independent task for every movement.
        self.handleMouseMoved(event)
      }
      return event
    }
  }

  required init?(coder: NSCoder) { fatalError() }

  func windowDidMove(_ notification: Notification) { saveWindowFrame() }
  func windowDidEndLiveResize(_ notification: Notification) { saveWindowFrame() }
  func windowWillClose(_ notification: Notification) { tearDown() }

  func waitUntilStopped() async { await teardownTask?.value }

  override func close() {
    tearDown()
    super.close()
  }

  private var didTearDown = false

  /// Stops the session and restores the phone. Runs once, however the window
  /// closes: programmatically through close() or with the red button.
  private func tearDown() {
    guard !didTearDown else { return }
    didTearDown = true
    saveWindowFrame()
    session.onUnexpectedEnd = nil
    renderer.onDimensionsChanged = nil
    dropQueue?.cancel()
    eventView.onMacInteraction = nil
    eventView.macInput = nil
    unbindControl()
    if let monitor = mouseMonitor {
      NSEvent.removeMonitor(monitor)
      mouseMonitor = nil
    }
    chromeHideTimer?.invalidate()
    chromeHideTimer = nil
    #if DEBUG
    for token in [debugObserver, debugDesktopObserver, debugDropObserver, debugCloseObserver].compactMap({ $0 }) {
      DistributedNotificationCenter.default().removeObserver(token)
    }
    #endif
    if let wakeObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
      self.wakeObserver = nil
    }
    connectionOverlay.onRetry = nil
    onRetry = nil
    teardownTask = Task {
      async let finished: Void = capture.finish()
      if autoScreenOffEnabled, let writer = session.control {
        await writer.sendAndClose(.setScreenPowerMode(2))
      }
      await session.stop()
      await keepAwakeTask?.value
      await dropQueue?.value
      await finished
    }
    onClose?()
    onClose = nil
  }

  /// Read only after the capture route has stopped. The original transport
  /// can be gone by then, so the coordinator chooses the restoration route.
  func takePhoneMute() async -> MediaVolume.Mute? {
    await phoneAudioTask?.value
    defer { phoneMute = nil }
    return phoneMute == .unchanged ? nil : phoneMute
  }

  // MARK: bind

  func unbindControl() {
    applyKeepAwake(false)
    screenStatePoller?.cancel()
    screenEvents?.cancel()
    navigationTask?.cancel()
    eventView.wakeIfSleeping = nil
    eventView.bindControl(nil)
    clipboardBridge?.stop()
    clipboardBridge = nil
  }

  func bindControl() {
    guard !didTearDown, let writer = session.control else { return }
    let defaults = UserDefaults.standard
    autoScreenOffEnabled = defaults.object(forKey: "mirror.autoScreenOff") as? Bool ?? true
    titlebarControls?.setPhoneScreenOff(autoScreenOffEnabled)
    if autoScreenOffEnabled { writer.enqueue(.setScreenPowerMode(0)) }
    startScreenStatePoller()
    applyKeepAwake(defaults.bool(forKey: "mirror.keepAwake"))
    eventView.wakeIfSleeping = { [weak self] in
      guard let self, self.wakefulness == .sleeping else { return false }
      writer.enqueue(.keycode(224, action: .down))
      writer.enqueue(.keycode(224, action: .up))
      Task { [weak self] in
        try? await Task.sleep(for: .milliseconds(200))
        guard self?.session.control === writer else { return }
        await self?.refreshWakefulness()
      }
      return true
    }
    capture.beginStream()
    eventView.bindControl(writer)
    if let reader = session.deviceMessageReader {
      let bridge = ClipboardBridge(writer: writer, reader: reader)
      bridge.enabled = defaults.object(forKey: "mirror.clipboardSync") as? Bool ?? true
      bridge.start()
      clipboardBridge = bridge
    }
    applyDimensions(CGSize(width: Int(session.dimensions.width), height: Int(session.dimensions.height)))
    applyAudioOutput(audioOutput)
    window?.toolbar?.validateVisibleItems()

    // The navigation preference is independent of the stream handshake.
    guard let serial = deviceSerial else { return }
    navigationTask = Task { [weak self, adb] in
      let raw = try? await adb.shell(
        "settings get global navigationbar_key_order; getprop ro.product.manufacturer", serial: serial
      )
      guard !Task.isCancelled, let self, self.session.control === writer, let raw else { return }
      let lines = raw.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
      let order = lines.first ?? ""
      let isSamsung = lines.dropFirst().first?.lowercased() == "samsung"
      self.titlebarControls?.setNavigationOrder(backFirst: order == "1" || (order != "0" && !isSamsung))
    }
  }

  // MARK: actions (wired from the title bar, More menu, Device menu, keyboard)

  /// Saves to the Desktop. A quick white flash on the phone screen confirms
  /// it, instead of a Finder window popping up every time.
  @objc func takeScreenshot() {
    capture.takeScreenshot { [weak self] error in
      guard let self, !self.didTearDown else { return }
      if let error { self.showAlert(error) } else { self.flashScreen() }
    }
  }

  private func flashScreen() {
    guard let screen = screenView else { return }
    let flash = NSView(frame: screen.bounds)
    flash.autoresizingMask = [.width, .height]
    flash.wantsLayer = true
    flash.layer?.backgroundColor = NSColor.white.cgColor
    flash.alphaValue = 0.7
    screen.addSubview(flash)
    NSAnimationContext.runAnimationGroup({ ctx in
      ctx.duration = 0.35
      flash.animator().alphaValue = 0
    }, completionHandler: { Task { @MainActor in flash.removeFromSuperview() } })
  }

  @objc func toggleRecord() {
    do {
      try capture.toggleRecording { [weak self] error in
        guard let self, !self.didTearDown else { return }
        self.showAlert(error)
      }
      titlebarControls?.setRecording(capture.isRecording)
    } catch {
      showAlert(error)
    }
  }

  @objc func togglePin() {
    isPinned.toggle()
    window?.level = isPinned ? .floating : .normal
  }

  @objc func sendBack() {
    session.control?.enqueue(.backOrScreenOn(action: .down))
    session.control?.enqueue(.backOrScreenOn(action: .up))
  }

  func switchKeyboardLanguage() { eventView.switchPhoneLanguage() }
  @objc func sendHome() { sendKey(3) }
  @objc func sendRecents() { sendKey(187) }
  @objc func rotateDevice() { session.control?.enqueue(.rotateDevice()) }

  // MARK: live settings — SessionCoordinator calls these when Settings change

  func applyClipboardSync(_ on: Bool) {
    clipboardBridge?.enabled = on
  }

  func applyKeepAwake(_ enabled: Bool) {
    let previous = keepAwakeTask
    previous?.cancel()
    guard enabled, !didTearDown, session.state == .streaming, let serial = deviceSerial else { return }
    keepAwakeTask = Task { [weak self, adb] in
      await previous?.value
      guard !Task.isCancelled else { return }
      do {
        guard let helper = Bundle.main.url(forResource: "KeepScreenOn", withExtension: "dex")
        else { throw CocoaError(.fileNoSuchFile) }
        try await adb.keepScreenAwake(serial: serial, helper: helper) { [weak self] in
          await MainActor.run { [weak self] in self?.session.state == .streaming }
        }
      } catch {
        guard !Task.isCancelled, let self, !self.didTearDown, self.session.state == .streaming,
              let window = self.window else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Couldn’t keep this phone awake. The screen may turn off while mirroring.")
        alert.beginSheetModal(for: window, completionHandler: nil)
      }
    }
  }

  /// Settings › Turn off phone screen while mirroring. On keeps the panel dark
  /// (the poller re-darkens it if the phone lights up); off lights it now.
  func applyPhoneScreenOff(_ on: Bool) {
    autoScreenOffEnabled = on
    titlebarControls?.setPhoneScreenOff(on)
    session.control?.enqueue(.setScreenPowerMode(on ? 0 : 2))
  }

  /// Device menu: the phone's volume key, while the phone plays the sound.
  func pressVolume(_ key: VolumeRockerView.Key) {
    guard audioOutput == "phone", let writer = session.control else { return }
    writer.enqueue(.keycode(key.keycode, action: .down))
    writer.enqueue(.keycode(key.keycode, action: .up))
  }

  private func applyAudioOutput(_ mode: String) {
    volumeRocker.isHidden = mode != "phone"
    // 1. Mac-side renderer
    switch mode {
    case "mac":   session.resumeAudio()
    default:      session.pauseAudio()
    }

    // 2. The phone's own sound. "None" mutes it. "Mac" leaves it alone:
    // scrcpy's capture already keeps the phone quiet, and muting the phone as
    // well silenced the capture itself (Android 16 emulator: RMS 0.0033 → 0)
    // — the Mac got nothing. (The mute this used to send also failed on
    // Android 16, which has no `media` command, so neither mode ever muted.)
    setPhoneMuted(mode == "none")
  }

  func setPhoneMuted(_ muted: Bool) {
    guard let serial = deviceSerial, !didTearDown else { return }
    let shell: MediaVolume.Shell = { [adb] in try await adb.shell($0, serial: serial) }
    // A later output change or close must see the result of the preceding mute.
    let previous = phoneAudioTask
    phoneAudioTask = Task {
      await previous?.value
      guard !didTearDown else { return }
      if muted {
        guard phoneMute == nil else { return }
        phoneMute = await MediaVolume.mute(shell)
        if phoneMute == nil { log.error("couldn't mute the phone") }
      } else if let mute = phoneMute {
        if await MediaVolume.unmute(mute, shell) { phoneMute = nil }
        else { log.error("couldn't unmute the phone") }
      }
    }
  }

  // MARK: screen-state poller

  private func startScreenStatePoller() {
    screenStatePoller?.cancel()
    screenEvents?.cancel()
    guard let serial = deviceSerial, !didTearDown else { return }
    screenEvents = Task { [weak self, adb] in
      await adb.watchScreenChanges(serial: serial) { [weak self] in
        await self?.refreshWakefulness()
      }
    }
    // Seed on bind and keep a fallback for phones without screen events.
    screenStatePoller = Task { [weak self] in
      while !Task.isCancelled {
        await self?.refreshWakefulness()
        try? await Task.sleep(for: .seconds(3))
      }
    }
  }

  private func refreshWakefulness() async {
    guard let serial = deviceSerial, !didTearDown, !Task.isCancelled else { return }
    screenCheck += 1
    let check = screenCheck
    guard let state = try? await adb.wakefulness(serial: serial),
          check == screenCheck, !Task.isCancelled, !didTearDown else { return }
    wakefulness = state
    // Android waking and the user's preference to keep the physical panel
    // dark are independent. Reapply the latter without consuming normal taps.
    if autoScreenOffEnabled, state == .interactive {
      session.control?.enqueue(.setScreenPowerMode(0))
    }
  }

  @objc func openFiles() {
    guard let device = currentDevice else { return }
    SessionCoordinator.shared.openFiles(for: device)
  }

  @objc func openDesktop() {
    guard let device = currentDevice else { return }
    Task { await SessionCoordinator.shared.openDesktop(for: device) }
  }

  // MARK: dropped files

  private var dropQueue: Task<Void, Never>?

  /// Drops are delivered one after another, in the order they came.
  private func handleDrop(_ drop: MirrorDrop) {
    guard !didTearDown, let device = currentDevice, let view = screenView as? MirrorDropView else { return }
    let previous = dropQueue
    dropQueue = Task { [weak self] in
      await withTaskCancellationHandler {
        await previous?.value
      } onCancel: {
        previous?.cancel()
      }
      guard let self, !self.didTearDown, !Task.isCancelled else { return }
      await self.deliver(drop, to: device, view: view)
    }
  }

  /// The Files window's own install and upload, into the phone's Downloads.
  private func deliver(_ drop: MirrorDrop, to device: Device, view: MirrorDropView) async {
    let files = FilesViewModel(device: device, initialPath: "/sdcard/Download", cacheListings: false)
    for app in drop.apps {
      guard !Task.isCancelled else { return }
      let name = app.lastPathComponent
      view.showStatus(String(format: String(localized: "Installing %@…"), name))
      await files.installAPK(app)
      switch files.installState?.phase {
      case .succeeded: view.showStatus(String(format: String(localized: "Installed %@"), name), done: true)
      case .failed(let message): view.showStatus(String(format: String(localized: "Install failed: %@"), message), done: true)
      default: break
      }
    }
    guard !Task.isCancelled, !drop.files.isEmpty else { return }
    view.showStatus(String(localized: "Uploading"), progress: 0)
    let progress = files.$transfer.sink { [weak view] transfer in
      guard let transfer else { return }
      view?.showStatus(String(localized: "Uploading"), progress: transfer.batchFraction)
    }
    await files.upload(localURLs: drop.files)
    progress.cancel()
    guard !Task.isCancelled else { return }
    if files.lastError == nil {
      // Photos and videos show up in the phone's gallery right away.
      session.control?.enqueue(.scanFile(path: "/sdcard/Download"))
      view.showStatus(String(localized: "Copied to Downloads"), done: true)
    } else {
      view.showStatus(String(localized: "Couldn’t copy to the phone"), done: true)
    }
  }

  /// The monitor's entry carries the phone's own name; the stream only knows the model.
  private var currentDevice: Device? {
    guard let serial = deviceSerial else { return nil }
    return SessionCoordinator.shared.monitor?.devices.first { $0.id == serial }
      ?? Device(id: serial, model: session.deviceName, androidSDK: 34, state: .online)
  }

  private func sendKey(_ code: Int32) {
    session.control?.enqueue(.keycode(code, action: .down))
    session.control?.enqueue(.keycode(code, action: .up))
  }

  // MARK: more menu — native NSMenu so toggles show checkmarks and choices
  // read as choices; rebuilt on every open so state is always current.

  private var isMoreMenuOpen = false

  private func showMoreMenu(anchor: NSView) {
    guard !isMoreMenuOpen else { return }
    let menu = makeMoreMenu()
    setChrome(revealed: true)
    chromeHideTimer?.invalidate()
    chromeHideTimer = nil
    isMoreMenuOpen = true
    let y = anchor.isFlipped ? anchor.bounds.maxY + 6 : -6
    menu.popUp(positioning: nil, at: NSPoint(x: 0, y: y), in: anchor)
    isMoreMenuOpen = false
    scheduleHideChrome()
  }

  /// Things you do to this phone or window. Preferences (quality, sound,
  /// phone screen, clipboard) live only in Settings, which applies them live.
  private func makeMoreMenu() -> NSMenu {
    let menu = NSMenu()
    menu.autoenablesItems = false

    let keyboard = MirrorShortcut.softwareKeyboard
    let visible = SessionCoordinator.shared.showSoftwareKeyboard
    menu.addItem(ActionMenuItem(
      String(localized: "Show on-screen keyboard"), symbol: "keyboard",
      key: keyboard.key, modifiers: keyboard.modifiers, state: visible ? .on : .off
    ) { SessionCoordinator.shared.setSoftwareKeyboardVisible(!visible) })
    let language = MirrorShortcut.keyboardLanguage
    menu.addItem(ActionMenuItem(
      String(localized: "Switch Phone Input Language"), symbol: "globe",
      key: language.key, modifiers: language.modifiers
    ) { [weak self] in self?.switchKeyboardLanguage() })
    menu.addItem(.separator())

    let showsNav = Self.showsNavigationButtons
    menu.addItem(ActionMenuItem(
      showsNav ? String(localized: "Hide Navigation Buttons") : String(localized: "Show Navigation Buttons"),
      symbol: "chevron.left.chevron.right"
    ) { SessionCoordinator.shared.setNavigationButtonsVisible(!showsNav) })
    menu.addItem(ActionMenuItem(String(localized: "Keep Window on Top"), symbol: "pin", state: isPinned ? .on : .off) { [weak self] in
      self?.togglePin()
    })
    menu.addItem(.separator())

    menu.addItem(ActionMenuItem(String(localized: "Files…"), symbol: "folder") { [weak self] in
      self?.openFiles()
    })
    if currentDevice?.supportsFreeform == true {
      menu.addItem(ActionMenuItem(String(localized: "Desktop Mode…"), symbol: "display") { [weak self] in
        self?.openDesktop()
      })
    }
    menu.addItem(.separator())

    let settings = MirrorShortcut.settings
    menu.addItem(ActionMenuItem(String(localized: "Mirroring Settings…"), symbol: "gearshape",
                                key: settings.key, modifiers: settings.modifiers) {
      SettingsLauncher.open(tab: "mirror")
    })
    return menu
  }

  // MARK: navigation buttons

  /// Off by default — Back/Home/Recents are also on ⌘[ / ⌘1 / ⌘2.
  static var showsNavigationButtons: Bool {
    UserDefaults.standard.bool(forKey: "mirror.showNavigationButtons")
  }

  func applyNavigationButtonsVisible(_ visible: Bool) {
    titlebarControls?.setNavigationVisible(visible)
    guard let window else { return }
    let aspect = window.contentAspectRatio
    let minimum = minimumContentSize(aspect: aspect)
    window.contentMinSize = minimum
    // Grow if the wider title bar would now run into the traffic lights.
    let content = window.contentRect(forFrameRect: window.frame)
    if content.width < minimum.width {
      var grown = content
      grown.size = minimum
      grown.origin.x = content.maxX - minimum.width
      grown.origin.y = content.maxY - minimum.height
      window.setFrame(window.frameRect(forContentRect: grown), display: true)
    }
  }

  /// Wide enough for the traffic lights plus the title-bar capsules.
  private func minimumContentSize(aspect: NSSize) -> NSSize {
    titlebarControls?.layoutSubtreeIfNeeded()
    let controls = titlebarControls?.fittingSize.width ?? 0
    let width = max(290, (controls + 96).rounded())
    return NSSize(width: width, height: (width * aspect.height / aspect.width).rounded())
  }

  // MARK: chrome reveal — iPhone-Mirroring style

  private func handleMouseMoved(_ event: NSEvent) {
    guard let window = self.window else { return }
    let loc = event.locationInWindow
    let h = window.frame.height
    // Top ~80pt reveals chrome immediately; anywhere else inside the window
    // just keeps the existing hide timer running.
    if !chromeRevealed, loc.y > h - 80 {
      setChrome(revealed: true)
    }
    scheduleHideChrome()
  }

  private func setChrome(revealed: Bool, animated: Bool = true) {
    var revealed = revealed
    #if DEBUG
    if UserDefaults.standard.bool(forKey: "DMChromeVisible") { revealed = true }
    #endif
    chromeHideTimer?.invalidate()
    chromeHideTimer = nil
    if chromeRevealed == revealed { return }
    chromeRevealed = revealed
    guard let window else { return }
    let alpha: CGFloat = revealed ? 1.0 : 0.0
    let buttons: [NSButton?] = [
      window.standardWindowButton(.closeButton),
      window.standardWindowButton(.miniaturizeButton),
      window.standardWindowButton(.zoomButton),
    ]
    // The window is transparent around the bezel, so its shadow follows
    // whatever is drawn; recompute it or a hidden capsule leaves an outline.
    if animated {
      NSAnimationContext.runAnimationGroup({ ctx in
        ctx.duration = 0.18
        buttons.forEach { $0?.animator().alphaValue = alpha }
        titlebarControls?.animator().alphaValue = alpha
      }, completionHandler: { [weak window] in
        Task { @MainActor in window?.invalidateShadow() }
      })
    } else {
      buttons.forEach { $0?.alphaValue = alpha }
      titlebarControls?.alphaValue = alpha
      window.invalidateShadow()
    }
  }

  private func scheduleHideChrome() {
    // Don't hide under an open More menu — showMoreMenu re-arms on close.
    guard chromeRevealed, !isMoreMenuOpen else { return }
    if let timer = chromeHideTimer, timer.isValid {
      timer.fireDate = Date(timeIntervalSinceNow: 2)
      return
    }
    // Stays visible 2s after the last cursor activity. Any mouseMoved /
    // mouseDown / scroll resets this timer (see mouseMonitor in init), so as
    // long as the user is interacting, chrome stays put.
    chromeHideTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: false) { [weak self] _ in
      Task { @MainActor in self?.setChrome(revealed: false) }
    }
  }

  // MARK: window adapt

  private func applyDimensions(_ size: CGSize) {
    guard !didTearDown, size.width > 0, size.height > 0, currentDeviceSize != size else { return }
    currentDeviceSize = size
    eventView.deviceDimensions = size

    guard let window = self.window else { return }
    // contentAspectRatio is set on the *window content rect*, which is the
    // device area + 2*bezelInset on each side + chromeStrip at the top.
    let aspect = aspectRatio(for: size)
    window.contentAspectRatio = aspect
    // Narrower than this and the title-bar capsules run into the traffic lights.
    window.contentMinSize = minimumContentSize(aspect: aspect)

    if !hasSetInitialFrame {
      hasSetInitialFrame = true
      if !restoreWindowFrame() {
        setInitialFrame(window: window)
      }
      return
    }

    let oldFrame = window.frame
    let oldContent = window.contentRect(forFrameRect: oldFrame).size
    let oldArea = max(1, oldContent.width * oldContent.height)
    let scale = sqrt(oldArea / (aspect.width * aspect.height))
    let newContent = CGSize(width: aspect.width * scale, height: aspect.height * scale)
    let newFrame = window.frameRect(forContentRect: NSRect(origin: .zero, size: newContent))
    var finalFrame = newFrame
    finalFrame.origin = CGPoint(
      x: oldFrame.midX - finalFrame.width / 2,
      y: oldFrame.midY - finalFrame.height / 2
    )
    finalFrame = Self.keepOnScreen(finalFrame, window: window, aspect: aspect)
    // `animate: true` makes NSWindow interpolate the frame, but during that
    // animation the rounded-bezel mask and the titlebar layer fall briefly
    // out of sync — you see a black square flash. Instant resize avoids it.
    window.setFrame(finalFrame, display: true, animate: false)
    window.invalidateShadow()
  }

  /// Shrinks and moves `frame` until all of it is on its screen. A portrait
  /// window by the screen's edge, turned landscape, used to hang off it.
  private static func keepOnScreen(_ frame: NSRect, window: NSWindow, aspect: NSSize) -> NSRect {
    let screen = NSScreen.screens.first { $0.visibleFrame.intersects(window.frame) } ?? window.screen ?? NSScreen.main
    guard let visible = screen?.visibleFrame, aspect.width > 0, aspect.height > 0 else { return frame }
    var rect = frame
    let fit = min(1, visible.width / rect.width, visible.height / rect.height)
    if fit < 1 {
      let content = window.contentRect(forFrameRect: rect)
      let width = (content.width * fit).rounded(.down)
      let size = NSSize(width: width, height: (width * aspect.height / aspect.width).rounded(.down))
      rect = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
      rect.origin = CGPoint(x: frame.midX - rect.width / 2, y: frame.midY - rect.height / 2)
    }
    rect.origin.x = min(max(rect.minX, visible.minX), visible.maxX - rect.width)
    rect.origin.y = min(max(rect.minY, visible.minY), visible.maxY - rect.height)
    return rect
  }

  private func setInitialFrame(window: NSWindow) {
    window.setFrame(PhoneWindowSizing.defaultFrame(aspect: window.contentAspectRatio, in: window, screen: window.screen), display: true)
  }

  private func saveWindowFrame() {
    // Before the first video frame the window still has its placeholder size.
    guard hasSetInitialFrame, let f = window?.frame else { return }
    MirrorFramePersistence.save(f, serial: deviceSerial)
  }

  /// Put the phone where it last was on screen: the shared last frame (also
  /// written by the Connect window) unless another Mirror already sits there,
  /// then this device's own frame. Width follows the current device aspect.
  @discardableResult
  private func restoreWindowFrame() -> Bool {
    guard let win = self.window else { return false }
    let othersOpen = NSApp.windows.contains {
      $0 !== win && $0.isVisible && $0.windowController is MirrorWindowController
    }
    let device = deviceSerial.flatMap(MirrorFramePersistence.frame(serial:))
    let candidates = othersOpen ? [device] : [MirrorFramePersistence.lastFrame(), device]
    guard let f = candidates.compactMap({ $0 }).first(where: { r in
      NSScreen.screens.contains { $0.visibleFrame.intersects(r) }
    }) else { return false }
    win.setFrame(MirrorFramePersistence.fit(f, aspect: win.contentAspectRatio, in: win), display: true)
    win.invalidateShadow()
    return true
  }

  private func aspectRatio(for deviceSize: CGSize) -> NSSize {
    NSSize(
      width:  deviceSize.width  + 2 * Self.bezelInset,
      height: deviceSize.height + Self.chromeStrip + 2 * Self.bezelInset
    )
  }

  private func showAlert(_ error: Error) {
    let alert = NSAlert(error: error)
    if let window { alert.beginSheetModal(for: window) }
    else { alert.runModal() }
  }
}

// MARK: PhoneBezelView — black rounded shell hosting the Metal mirror view

final class PhoneBezelView: NSView {
  init(content: NSView, inset: CGFloat, cornerRadius: CGFloat) {
    super.init(frame: .zero)
    wantsLayer = true
    layer?.backgroundColor = NSColor.black.cgColor
    layer?.cornerRadius = cornerRadius
    layer?.cornerCurve = .continuous
    layer?.masksToBounds = true

    addSubview(content)
    content.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
      content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
      content.topAnchor.constraint(equalTo: topAnchor, constant: inset),
      content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -inset),
    ])
  }

  required init?(coder: NSCoder) { fatalError() }
}
