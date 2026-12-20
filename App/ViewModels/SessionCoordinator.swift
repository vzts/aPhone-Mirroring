import Foundation
import AppKit
import ADBKit
import DeviceDiscovery
import ScrcpyClient
import MirrorEngine
import FusionEngine
import SharedModels
import os
import VideoToolbox

private let log = Logger(subsystem: "io.github.vzts.aphonemirroring", category: "coordinator")

/// Top-level glue between UI and engines. Owned by `APhoneMirroringApp`.
///
/// Per-device state machine:
///   1. User picks a device → `startMirror`
///   2. We pick the largest active physical display (folded outer / unfolded inner)
///      and launch a scrcpy session pinned to its display_id
///   3. Video session events and a fallback display check detect changes. On a panel switch,
///      relaunch on the new display_id. The mirror window stays open and just
///      re-receives the new size via `onDimensionsChanged` → auto-resize.
@MainActor
final class SessionCoordinator: ObservableObject {
  static let shared = SessionCoordinator()

  /// Use the same close path as the red button. This also waits for
  /// previously closed windows whose recording or phone restore is pending.
  func shutdownEverything() async {
    shuttingDown = true
    settingsRestart?.cancel()
    startingMirrors.removeAll()
    closeConnectWindow()
    PhoneNotificationBridge.shared.sync(devices: [])
    for task in pollTasks.values { task.cancel() }
    pollTasks.removeAll()
    for controller in Array(mirrorWindows.values) { controller.close() }
    for controller in Array(fusionWindows.values) { controller.close() }
    for controller in Array(filesWindows.values) { controller.close() }
    await phoneKeyboard.drain()
    for task in Array(closingMirrors.values) { await task.value }
    for task in Array(closingFiles.values) { await task.value }
    for task in Array(closingDesktops.values) { await task.value }
  }

  private let adb = ADBClient()
  private var mirrorWindows: [String: MirrorWindowController] = [:]
  private var filesWindows: [String: FilesWindowController] = [:]
  private var fusionWindows: [String: FusionAppWindowController] = [:]
  private lazy var freeform = FreeformActivator(adb: adb)
  private var freeformTokens: [String: ActivationToken] = [:]
  private var closingFiles: [String: Task<Void, Never>] = [:]
  private var closingMirrors: [String: Task<Void, Never>] = [:]
  private var closingDesktops: [String: Task<Void, Never>] = [:]
  private var pendingUnmute: [String: MediaVolume.Mute] = [:]
  private var activePanel: [String: MirrorPanel] = [:]
  private var pollTasks: [String: Task<Void, Never>] = [:]
  private var autoMirroredSerials: Set<String> = []
  private var connectController: ConnectWindowController?
  /// Online serials at the moment the user asked for the Connect window while
  /// already mirroring; it stays up until a phone outside this set appears.
  private var connectBaseline: Set<String>?
  /// The user closed the idle Connect window; don't push it back until the
  /// next mirror session ends or they ask for it.
  private var connectDismissed = false
  private var lastOnlineSerials: Set<String> = []
  /// A phone mirrored over Wi-Fi that dropped off (its name), until a phone
  /// comes back. Some phones (Galaxy) stop wireless debugging when the screen
  /// locks with USB debugging off, and it stays off after unlocking; the
  /// Connect window says what to do.
  @Published private(set) var lostWirelessPhone: String?
  /// Set by the app delegate; the Connect window lists its online devices.
  weak var monitor: DeviceMonitor?

  private let trustedKey = "mirror.trustedDeviceSerials"
  private var trusted: Set<String> {
    get { Set(UserDefaults.standard.stringArray(forKey: trustedKey) ?? []) }
    set { UserDefaults.standard.set(Array(newValue), forKey: trustedKey) }
  }
  // IP와 포트는 바뀝니다. 연결이 확인된 무선 기기는 Android ID로도 기억합니다.
  private let wifiIDsKey = "mirror.trustedWirelessIDs"
  private var pausedPhones: Set<String> = []
  private var wirelessIDs: Set<String> {
    Set(UserDefaults.standard.stringArray(forKey: wifiIDsKey) ?? [])
  }

  func trustDevice(_ serial: String) {
    if !serial.contains(":"), !trusted.contains(serial) {
      trusted = trusted.union([serial])
    }
    guard Self.isWireless(serial), let id = monitor?.phoneKey(serial),
          !wirelessIDs.contains(id) else { return }
    UserDefaults.standard.set(Array(wirelessIDs.union([id])), forKey: wifiIDsKey)
  }

  func isTrusted(_ serial: String) -> Bool {
    if !serial.contains(":"), trusted.contains(serial) { return true }
    guard Self.isWireless(serial), let id = monitor?.phoneKey(serial) else { return false }
    return wirelessIDs.contains(id)
  }

  private func paused(_ serial: String) -> Bool {
    pausedPhones.contains(monitor?.phoneKey(serial) ?? serial) && Self.isWireless(serial)
  }

  private var autoMirrorEnabled: Bool {
    UserDefaults.standard.object(forKey: "mirror.autoOnConnect") as? Bool ?? true
  }

  func canReconnectMobile(androidID: String) -> Bool {
    autoMirrorEnabled && wirelessIDs.contains(androidID) && !pausedPhones.contains(androidID)
  }

  /// 주소만으로는 신뢰하지 않습니다. 이전 버전에서 저장한 주소는 MAC도 대조합니다.
  private func rememberWireless(_ serial: String) {
    guard let id = monitor?.phoneKey(serial) else { return }
    Task {
      let address: (host: String, port: Int)
      let parts = serial.split(separator: ":")
      if parts.count == 2, let port = Int(parts[1]) {
        address = (String(parts[0]), port)
      } else if let service = try? await ResourceLocator.wireless.announcedAddress(for: serial) {
        address = service
      } else { return }
      let known = KnownWirelessPhones()
      let old = known.phones.first { $0.host == address.host }
      guard isTrusted(serial) || old?.hardwareAddress != nil else { return }
      let mac = await ARPTable.hardwareAddress(of: address.host)
      guard monitor?.phoneKey(serial) == id, !paused(serial) else { return }
      if !isTrusted(serial) {
        guard let mac, old?.hardwareAddress == mac, old?.port == nil || trusted.contains(serial) else { return }
        trustDevice(serial)
        autoMirrorIfNeeded(devices: monitor?.devices ?? [])
      }
      known.record(host: address.host, hardwareAddress: mac, port: address.port)
    }
  }

  var hasActiveSession: Bool { !mirrorWindows.isEmpty || !fusionWindows.isEmpty }
  /// Anything quitting must tear down first (servers, desktop-mode settings).
  var needsShutdown: Bool {
    hasActiveSession || !closingMirrors.isEmpty || !closingDesktops.isEmpty ||
      !filesWindows.isEmpty || !closingFiles.isEmpty || phoneKeyboard.hasPendingChanges
  }

  /// Called from the App on every DeviceMonitor publish. Opens Mirror for the
  /// first online device we haven't already auto-mirrored this session,
  /// provided the user hasn't disabled the auto-mirror preference.
  /// Also tears down Mirror/Files for devices that just disappeared, and
  /// toggles the "no device connected" placeholder window.
  func autoMirrorIfNeeded(devices: [Device]) {
    guard !shuttingDown else { return }
    PhoneNotificationBridge.shared.sync(devices: devices)
    let online = devices.filter { $0.state == .online }
    let onlineSerials = Set(online.map(\.id))
    let lostLastPhone = onlineSerials.isEmpty && !lastOnlineSerials.isEmpty
    let arrived = onlineSerials.subtracting(lastOnlineSerials)
    autoMirroredSerials.formIntersection(onlineSerials)
    for serial in lastOnlineSerials.subtracting(onlineSerials) {
      startingMirrors.removeValue(forKey: serial)
    }
    lastOnlineSerials = onlineSerials
    for serial in arrived where Self.isWireless(serial) && !paused(serial) {
      if isTrusted(serial) { trustDevice(serial) }
      if MobileMirroring.shared.phone?.serial != serial { rememberWireless(serial) }
    }
    if lostLastPhone { connectController?.pairing.retry() }

    // Reap zombies — when USB is unplugged the device drops out of the publish
    // list, but our Mirror controller still holds a frozen frame. Close it so
    // the Waiting placeholder can take over.
    if !online.isEmpty, lostWirelessPhone != nil { lostWirelessPhone = nil }
    for serial in Array(mirrorWindows.keys) where !onlineSerials.contains(serial) {
      log.notice("device gone — closing Mirror")
      if Self.isWireless(serial), online.isEmpty {
        lostWirelessPhone = mirrorWindows[serial]?.deviceDisplayName
      }
      mirrorWindows.removeValue(forKey: serial)?.close()
      pollTasks[serial]?.cancel()
      pollTasks.removeValue(forKey: serial)
      activePanel.removeValue(forKey: serial)
      autoMirroredSerials.remove(serial)
    }
    for serial in Array(filesWindows.keys) where !onlineSerials.contains(serial) {
      filesWindows[serial]?.close()
      filesWindows.removeValue(forKey: serial)
    }
    // A desktop on a phone that left would otherwise sit on a frozen frame.
    for serial in Array(fusionWindows.keys) where !onlineSerials.contains(serial) {
      fusionWindows[serial]?.close()
    }
    for serial in arrived {
      let id = phoneKey(serial)
      let knownIdentity = !Self.isWireless(serial) || monitor?.phoneKey(serial) != nil
      guard knownIdentity else { continue }
      if closingMirrors[id] == nil, mirrorWindows[serial] == nil,
         pendingUnmute[id] != nil || phoneKeyboard.hasSavedSettings(serial: serial) {
        restoreMirror(id: id, serial: serial)
      }
      if freeformTokens[id] != nil, closingDesktops[id] == nil, fusionWindows[serial] == nil {
        restoreDesktop(id: id)
      }
    }

    let autoEnabled = autoMirrorEnabled
    let known = Set(online.filter { isTrusted($0.id) && !paused($0.id) }.map(\.id))
    let willAutoMirror = autoEnabled && online.contains {
      known.contains($0.id) && mirrorWindows[$0.id] == nil && !autoMirroredSerials.contains($0.id)
    }
    syncConnectWindow(willMirror: willAutoMirror)

    guard autoEnabled else { return }
    for device in online {
      if mirrorWindows[device.id] != nil { continue }
      if autoMirroredSerials.contains(device.id) { continue }
      if !known.contains(device.id) { continue }
      autoMirroredSerials.insert(device.id)
      Task {
        guard !paused(device.id), isTrusted(device.id) else { return }
        await startMirror(for: device)
      }
    }
  }

  /// An adb serial for a connection over Wi-Fi: `host:port` or an mDNS name.
  static func isWireless(_ serial: String) -> Bool {
    serial.contains(":") || serial.hasSuffix("._adb-tls-connect._tcp")
  }

  // MARK: Live settings

  private var settingsRestart: Task<Void, Never>?

  /// Quality and sound are scrcpy-server launch options, so open
  /// mirrors restart to pick them up. Debounced so dragging the bitrate slider
  /// restarts once, after it settles.
  func mirrorLaunchSettingsChanged() {
    settingsRestart?.cancel()
    settingsRestart = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 700_000_000)
      guard !Task.isCancelled, let self else { return }
      // Cancellation is only for debouncing. Once started, finish a
      // relaunch even if another setting changes during the handshake.
      self.settingsRestart = nil
      for serial in Array(self.mirrorWindows.keys) {
        await self.restartMirror(for: serial)
      }
    }
  }

  /// Title-bar button and Device menu: flip the setting itself, then apply.
  func setPhoneScreenOff(_ on: Bool) {
    UserDefaults.standard.set(on, forKey: "mirror.autoScreenOff")
    phoneScreenOffChanged(on)
  }

  func setKeepAwake(_ enabled: Bool) {
    UserDefaults.standard.set(enabled, forKey: "mirror.keepAwake")
    mirrorWindows.values.forEach { $0.applyKeepAwake(enabled) }
  }

  /// More menu and View menu: one setting for every mirror window.
  func setNavigationButtonsVisible(_ visible: Bool) {
    UserDefaults.standard.set(visible, forKey: "mirror.showNavigationButtons")
    mirrorWindows.values.forEach { $0.applyNavigationButtonsVisible(visible) }
  }

  func phoneScreenOffChanged(_ on: Bool) {
    mirrorWindows.values.forEach { $0.applyPhoneScreenOff(on) }
  }

  func customCursorChanged(_ on: Bool) {
    mirrorWindows.values.forEach { $0.eventView.useCustomCursor = on }
    fusionWindows.values.forEach { $0.eventView.useCustomCursor = on }
  }

  func clipboardSyncChanged(_ on: Bool) {
    mirrorWindows.values.forEach { $0.applyClipboardSync(on) }
    fusionWindows.values.forEach { $0.applyClipboardSync(on) }
  }

  // MARK: Connect window

  /// Show the Connect window whenever nothing is mirroring and no trusted
  /// phone is about to be; hide it as soon as a Mirror takes over.
  func syncConnectWindow(willMirror: Bool = false) {
    guard !shuttingDown else { return }
    if let baseline = connectBaseline {
      let newPhone = !lastOnlineSerials.subtracting(baseline).isEmpty
      if newPhone && (willMirror || !mirrorWindows.isEmpty) { closeConnectWindow() }
      return
    }
    if willMirror || !mirrorWindows.isEmpty {
      closeConnectWindow()
    } else if !connectDismissed {
      presentConnectWindow(userInitiated: false)
    }
  }

  /// User-initiated: menu bar "Connect a Phone…", Dock click with nothing open.
  func showConnectWindow() {
    pausedPhones.removeAll()
    connectDismissed = false
    connectBaseline = mirrorWindows.isEmpty ? nil : lastOnlineSerials
    presentConnectWindow(userInitiated: true)
  }

  /// Device-list updates arrive constantly; only a new window or an explicit
  /// request may come forward, or the app would keep stealing focus.
  private func presentConnectWindow(userInitiated: Bool) {
    let isNew = connectController == nil
    if isNew {
      let wc = ConnectWindowController(monitor: monitor)
      connectController = wc
      wc.onClose = { [weak self, weak wc] in
        guard let self, let wc, self.connectController === wc else { return }
        self.connectController = nil
        self.connectBaseline = nil
        self.connectDismissed = true
      }
    }
    guard isNew || userInitiated else { return }
    if userInitiated { NSApp.activate(ignoringOtherApps: true) }
    connectController?.showWindow(nil)
    connectController?.window?.makeKeyAndOrderFront(nil)
  }

  private func closeConnectWindow() {
    guard let wc = connectController else { return }
    connectController = nil
    connectBaseline = nil
    wc.close()
  }

  /// Serials whose launch is in flight: the window is only registered after
  /// the display lookup, so a second caller in that gap would open another.
  private var startingMirrors: [String: UUID] = [:]

  func startMirror(for device: Device) async {
    guard !shuttingDown, lastOnlineSerials.contains(device.id) else { return }
    if device.transport == .wifi { pausedPhones.remove(monitor?.phoneKey(device.id) ?? device.id) }
    trustDevice(device.id)
    if let existing = mirrorWindows[device.id] {
      existing.window?.makeKeyAndOrderFront(nil)
      return
    }
    guard startingMirrors[device.id] == nil else { return }
    let id = phoneKey(device.id)
    let launch = UUID()
    startingMirrors[device.id] = launch
    defer {
      if startingMirrors[device.id] == launch {
        startingMirrors[device.id] = nil
        runPendingRestart(for: device.id)
      }
    }
    await closingMirrors[id]?.value
    guard startingMirrors[device.id] == launch, !shuttingDown, phoneKey(device.id) == id else { return }
    let displays = try? await adb.physicalDisplays(serial: device.id)
    guard startingMirrors[device.id] == launch, lastOnlineSerials.contains(device.id) else { return }
    activePanel[device.id] = MirrorPanel(displays: displays ?? [])
    do {
      let c = try makeMirrorWindow(for: device)
      try await launchWithFallbacks(for: device, into: c)
      guard mirrorWindows[device.id] === c else { await c.session.stop(); return }
      startActiveDisplayPolling(for: device)
      if MobileMirroring.shared.phone?.serial != device.id { checkGalaxyUSB(device, window: c.window) }
    } catch {
      guard startingMirrors[device.id] == launch else { return }
      activePanel[device.id] = nil
      let name = device.displayName
      let detailMsg = String(localized: "If this keeps happening, open Settings › Advanced, choose Remove Leftover Mirroring Files, then reconnect the phone.")
        + "\n\n\(name) · \(androidVersionName(sdk: device.androidSDK)) · \(device.transport.rawValue)\n\(error.localizedDescription)"
      mirrorWindows.removeValue(forKey: device.id)?.close()
      syncConnectWindow()
      // The phone dropped off mid-launch (Wi-Fi blip): nothing to report —
      // the Connect window shows it, and Mirror reopens when it's back.
      guard lastOnlineSerials.contains(device.id) else {
        log.notice("device disconnected during launch, waiting for it to return")
        return
      }
      let alert = NSAlert()
      alert.messageText = String(localized: "Couldn't start mirroring")
      alert.informativeText = detailMsg
      alert.addButton(withTitle: String(localized: "OK"))
      // A second device can fail while the first is streaming. Keep the
      // error on Connect so its modal loop cannot stall input or shutdown.
      if connectController == nil {
        connectBaseline = mirrorWindows.isEmpty ? nil : lastOnlineSerials
        presentConnectWindow(userInitiated: false)
      }
      if let window = connectController?.window {
        alert.beginSheetModal(for: window, completionHandler: nil)
      }
    }
  }

  /// One place that creates, registers, and shows a Mirror window, so every
  /// path gets the same close handling and hands off from the Connect window.
  private func makeMirrorWindow(for device: Device) throws -> MirrorWindowController {
    let c = try MirrorWindowController(deviceName: device.displayName, wireless: device.transport == .wifi)
    c.deviceSerial = device.id
    c.eventView.keyboardLanguage = keyboardLanguage(for: device.id)
    mirrorWindows[device.id] = c
    let serial = device.id
    c.eventView.observeAgentGestures(serial: serial) { [weak self] in self?.activePanel[serial] }
    let id = phoneKey(serial)
    c.eventView.onMacInteraction = { [weak self, weak c] click in
      guard let self, let c, !self.shuttingDown, self.mirrorWindows[serial] === c else { return nil }
      return self.phoneKeyboard.macInteraction(serial: serial, click: click)
    }
    c.session.onUnexpectedEnd = { [weak self, weak c] _ in
      Task { @MainActor in
        guard let self, let c else { return }
        await self.mirrorSessionEnded(serial: serial, controller: c)
      }
    }
    c.onRetry = { [weak self, weak c] in
      guard let self, let c else { return }
      Task { await self.retryMirror(serial: serial, controller: c) }
    }
    c.onClose = { [weak self, weak c] in
      guard let self, let c else { return }
      self.restoreMirror(id: id, serial: serial, after: c)
      // Programmatic closes unregister first. A matching controller means
      // the user closed this window, including while it was still launching.
      guard self.mirrorWindows[serial] === c else { return }
      self.startingMirrors[serial] = nil
      self.mirrorWindows[serial] = nil
      self.pollTasks.removeValue(forKey: serial)?.cancel()
      self.activePanel[serial] = nil
      self.connectDismissed = true
    }
    connectDismissed = false
    c.showWindow(nil)
    closeConnectWindow()
    return c
  }

  /// The Connect window just paired or connected `serial`. Starts or shows
  /// that phone's mirror and returns what to tell the user: the phone may
  /// already be on screen (under another of its connections, too), or
  /// auto-mirroring may be off.
  func phonePaired(serial: String, automatic: Bool = false) async -> String {
    var phone = monitor?.publishedSerial(for: serial)
    for _ in 0..<10 where phone == nil {  // the monitor may not have seen it yet
      if Task.isCancelled { return String(localized: "Waiting for your phone…") }
      try? await Task.sleep(nanoseconds: 300_000_000)
      phone = monitor?.publishedSerial(for: serial)
    }
    // adb can report "connected" for a connection that stays offline; there's
    // nothing to mirror yet, and auto-mirror takes over if it comes up.
    guard !Task.isCancelled, let id = phone, !paused(id),
          let device = monitor?.devices.first(where: { $0.id == id && $0.state == .online }) else {
      return String(localized: "Waiting for your phone…")
    }
    if automatic && !isTrusted(serial) && !isTrusted(id) { return String(localized: "Connected.") }
    trustDevice(serial)
    trustDevice(id)
    if let existing = mirrorWindows[id] {
      existing.window?.makeKeyAndOrderFront(nil)
      closeConnectWindow()
      return String(localized: "Connected.")
    }
    guard autoMirrorEnabled else {
      checkGalaxyUSB(device, window: connectController?.window)
      return String(localized: "Connected.")
    }
    if startingMirrors[id] == nil {
      autoMirroredSerials.insert(id)
      Task { await startMirror(for: device) }
    }
    return String(localized: "Connected. Starting Mirror…")
  }

  func openFiles(for device: Device) {
    guard !shuttingDown, lastOnlineSerials.contains(device.id) else { return }
    let id = phoneKey(device.id)
    if let closing = closingFiles[id] {
      Task {
        await closing.value
        if phoneKey(device.id) == id { openFiles(for: device) }
      }
      return
    }
    trustDevice(device.id)
    if let existing = filesWindows[device.id] {
      existing.window?.makeKeyAndOrderFront(nil)
      return
    }
    let controller = FilesWindowController(device: device, phoneID: monitor?.phoneKey(device.id))
    filesWindows[device.id] = controller
    controller.onClose = { [weak self, weak controller] in
      guard let self, let controller, self.filesWindows[device.id] === controller else { return }
      self.filesWindows[device.id] = nil
      self.closingFiles[id] = Task {
        await controller.viewModel.waitUntilStopped()
        self.closingFiles[id] = nil
      }
    }
    controller.showWindow(nil)
  }

  // MARK: desktop mode

  private func phoneKey(_ serial: String) -> String { monitor?.phoneKey(serial) ?? serial }

  /// Register the window before any phone work. Its launch task owns the
  /// activation too, so a second click cannot take a second snapshot.
  func openDesktop(for device: Device) async {
    let serial = device.id
    let id = phoneKey(serial)
    await closingDesktops[id]?.value
    guard !shuttingDown, lastOnlineSerials.contains(serial), phoneKey(serial) == id else { return }
    if let existing = fusionWindows[serial] {
      existing.window?.makeKeyAndOrderFront(nil)
      return
    }
    trustDevice(serial)
    let controller: FusionAppWindowController
    do {
      let resources = try ResourceLocator.scrcpyResources()
      controller = try FusionAppWindowController(appLabel: String(localized: "Desktop — \(device.displayName)"),
                                                 wireless: device.transport == .wifi)
      controller.eventView.keyboardLanguage = keyboardLanguage(for: serial)
      let renderer = controller.renderer
      var activated = false
      controller.launch = { [weak self] display in
        guard let self, !self.shuttingDown else { throw CancellationError() }
        if !activated {
          self.freeformTokens[id] = try await self.freeform.activate(serial: serial, previous: self.freeformTokens[id]) {
            self.freeformTokens[id] = $0
          }
          activated = true
        }
        try Task.checkCancellation()
        let attempts = await self.desktopAttempts(for: device, display: display)
        let launcher = FusionLauncher(adb: self.adb, scrcpyResources: resources)
        let session = try await launcher.openDesktop(serial: serial, attempts: attempts) { pixelBuffer, pts in
          renderer.render(pixelBuffer: pixelBuffer, pts: pts)
        }
        self.desktopCodec[serial] = session.options.videoCodec
        return session
      }
    } catch {
      NSAlert(error: error).runModal()
      return
    }
    fusionWindows[serial] = controller
    controller.onClose = { [weak self, weak controller] in
      guard let self, let controller, self.fusionWindows[serial] === controller else { return }
      self.fusionWindows[serial] = nil
      self.restoreDesktop(id: id, after: controller)
    }
    controller.showWindow(nil)
    controller.start()
  }

  /// The codec the desktop fell back to, kept until the codec setting changes.
  private var desktopCodec: [String: String] = [:]

  /// Same quality settings and data saving as the Mirror window. H.265 first
  /// (a desktop has many more pixels than a phone screen), H.264 if the phone
  /// can't encode it or this Mac can't decode it in hardware.
  private func desktopAttempts(for device: Device, display: DesktopDisplay) async -> [ScrcpyOptions] {
    let serial = device.id
    let settings = Self.videoSettings
    let codecs: [String]
    if settings.codec == "h264" || !VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) {
      codecs = ["h264"]
    } else {
      codecs = desktopCodec[serial] == "h264" ? ["h264", "h265"] : ["h265", "h264"]
    }
    let limit = await MobileMirroring.shared.shouldLimit(serial, adb: adb)
    return codecs.map { codec in
      var options = ScrcpyOptions(
        videoBitRate: settings.bitrate,
        maxFps: settings.fps,
        videoCodec: codec,
        audioEnabled: false,
        controlEnabled: true,
        newDisplay: display.newDisplayArgument,
        flexDisplay: true,
        // Show the phone's on-screen keyboard, when it's shown at all, in
        // the desktop being typed in rather than on the phone's own screen.
        displayImePolicy: "local"
      )
      options.wirelessVideo = device.transport == .wifi
      if limit { options.applyLowDataMode() }
      return options
    }
  }

  /// Wait for the server and any pending activation before restoring.
  /// Keep failed restores under the stable phone ID for its next connection.
  private func restoreDesktop(id: String, after window: FusionAppWindowController? = nil) {
    closingDesktops[id] = Task {
      defer { closingDesktops[id] = nil }
      await window?.waitUntilStopped()
      var tried = Set<String>()
      while let token = freeformTokens[id], let serial = onlineSerial(for: id), tried.insert(serial).inserted {
        let current = ActivationToken(serial: serial, restoreSnapshot: token.restoreSnapshot)
        freeformTokens[id] = await freeform.restore(current)
        if freeformTokens[id] != nil { log.warning("Could not restore all desktop settings") }
      }
    }
  }

  func disconnectWirelessDevice(for device: Device) async {
    guard device.transport == .wifi else { return }
    let serial = device.id
    let id = phoneKey(serial)
    pausedPhones.insert(id)
    startingMirrors[serial] = nil
    autoMirroredSerials.remove(serial)
    connectDismissed = true
    closeConnectWindow()
    mirrorWindows[serial]?.close()
    fusionWindows[serial]?.close()
    filesWindows[serial]?.close()
    await closingMirrors[id]?.value
    await closingDesktops[id]?.value
    await closingFiles[id]?.value
    await phoneKeyboard.drain()
    guard pausedPhones.contains(id), phoneKey(serial) == id else { return }
    do { try await ResourceLocator.wireless.disconnect(serial: serial) }
    catch { log.error("disconnect error: \(error)") }
  }

  // MARK: launch / relaunch

  private static var videoSettings: (codec: String, bitrate: Int, fps: Int) {
    let defaults = UserDefaults.standard
    let mbps = defaults.object(forKey: "mirror.bitrate") as? Int ?? ScrcpyOptions.defaultMbps
    let fps = defaults.object(forKey: "mirror.maxFps") as? Int ?? ScrcpyOptions.defaultFPS
    let codec = defaults.string(forKey: "mirror.codec") == "h264" ? "h264" : "h265"
    return (codec, min(24, max(1, mbps)) * 1_000_000, [30, 60, 90, 120].contains(fps) ? fps : ScrcpyOptions.defaultFPS)
  }

  /// What scrcpy-server sets `screen_off_timeout` to while mirroring. Not 30
  /// minutes exactly: that's one of Android's own choices, and a phone set to
  /// it was taken for our leftover and "restored" to an older value.
  private static let keepAwakeScreenOffTimeoutMs = 30 * 60 * 1000 + 1

  /// Video a phone fell back to; kept until the codec setting changes so
  /// relaunches (rotation, settings) don't sit through the failing tries.
  private var fallbackVideo: [String: MirrorLaunchPlan.Video] = [:]

  private func launchWithFallbacks(for device: Device, into controller: MirrorWindowController) async throws {
    let serial = device.id
    let resources = try ResourceLocator.scrcpyResources()
    let limit = await MobileMirroring.shared.shouldLimit(serial, adb: adb)
    guard !shuttingDown, mirrorWindows[serial] === controller else { throw CancellationError() }
    if limit != controller.lowDataActive {
      fallbackVideo[serial] = nil
      controller.lowDataActive = limit
    }
    // A retry changes only the stream. Never reset the keyboard or its
    // touch listener for each encoder candidate.
    let applied = await phoneKeyboard.prepareMirror(showKeyboard: showSoftwareKeyboard, serial: serial)
    if !applied { log.warning("Could not apply the phone keyboard setting") }
    let settings = Self.videoSettings
    let audioOutput = UserDefaults.standard.string(forKey: "mirror.audioOutput") ?? "mac"
    var requested = ScrcpyOptions(videoBitRate: settings.bitrate, maxFps: settings.fps,
                                  videoCodec: settings.codec, audioEnabled: audioOutput == "mac",
                                  displayId: activePanel[serial]?.displayID ?? 0,
                                  screenOffTimeoutMs: Self.keepAwakeScreenOffTimeoutMs)
    requested.wirelessVideo = device.transport == .wifi
    if limit { requested.applyLowDataMode() }
    var plan = MirrorLaunchPlan(requested: requested, remembered: fallbackVideo[serial])
    var lastError: Error?
    while let options = plan.next() {
      try Task.checkCancellation()
      guard !shuttingDown, mirrorWindows[serial] === controller else { throw CancellationError() }
      await prepareScreenOffTimeout(serial: serial)
      guard !shuttingDown, mirrorWindows[serial] === controller else { throw CancellationError() }
      let launcher = ScrcpyServerLauncher(adb: adb, serial: serial, resources: resources)
      do {
        try await controller.session.start(launcher: launcher, options: options)
        guard !shuttingDown, mirrorWindows[serial] === controller else { throw CancellationError() }
        guard controller.session.state == .streaming else {
          throw DroidMirroringError.scrcpyProtocol("Mirror stream ended during launch")
        }
        if let shrunk = shrunkStream(device, controller), plan.retryShrunkenVideo(options) {
          log.notice("H.265 stream at \(shrunk, privacy: .public) — trying H.264")
          await controller.session.stop()
          continue
        }
        let video = MirrorLaunchPlan.Video(options)
        fallbackVideo[serial] = video == MirrorLaunchPlan.Video(requested) ? nil : video
        controller.bindControl()
        return
      } catch {
        guard !Task.isCancelled, lastOnlineSerials.contains(serial) else { throw error }
        switch error as? DroidMirroringError {
        case .audioUnavailable, .scrcpyProtocol: break
        default: throw error
        }
        // Changing codecs cannot make a missing display appear.
        let reason = error.localizedDescription
        if reason.contains("Display \(options.displayId) not found") {
          guard mirrorWindows[serial] === controller,
                activePanel[serial]?.fallbackToDefault(missing: options.displayId) == true else { throw error }
          log.notice("display \(options.displayId) unavailable, trying the default display")
          await controller.session.stop()
          requested.displayId = 0
          plan = MirrorLaunchPlan(requested: requested, remembered: fallbackVideo[serial])
          continue
        }
        log.warning("launch \(options.videoCodec), audio=\(options.audioEnabled) failed: \(reason, privacy: .private)")
        if reason.localizedCaseInsensitiveContains("encod") { plan.encoderFailed(sdk: device.androidSDK) }
        lastError = error
        await controller.session.stop()
      }
    }
    throw lastError ?? DroidMirroringError.scrcpyProtocol("launch failed")
  }

  /// "WxH on a WxH screen" when the stream's long side is under 75% of the
  /// requested size. A deliberately downscaled stream is not an encoder failure.
  private func shrunkStream(_ device: Device, _ controller: MirrorWindowController) -> String? {
    guard let selection = activePanel[device.id], selection.displayID == selection.observed.id else { return nil }
    let panel = selection.observed
    guard panel.width > 0, panel.height > 0 else { return nil }
    let stream = controller.session.dimensions
    let streamLong = Int(max(stream.width, stream.height))
    let panelLong = max(panel.width, panel.height)
    let expected = controller.lowDataActive ? min(1280, panelLong) : panelLong
    guard streamLong > 0, streamLong * 4 < expected * 3 else { return nil }
    return "\(stream.width)x\(stream.height) on a \(panel.width)x\(panel.height) screen"
  }

  // MARK: on-screen keyboard

  /// Held by the phone's open windows, so it starts over from the Mac's
  /// language once they have all closed.
  private let keyboardLanguages = NSMapTable<NSString, PhoneKeyboardLanguage>.strongToWeakObjects()

  private func keyboardLanguage(for serial: String) -> PhoneKeyboardLanguage {
    let key = (monitor?.phoneKey(serial) ?? serial) as NSString
    if let shared = keyboardLanguages.object(forKey: key) { return shared }
    let language = PhoneKeyboardLanguage()
    keyboardLanguages.setObject(language, forKey: key)
    return language
  }

  private lazy var phoneKeyboard: PhoneKeyboard = {
    let keyboard = PhoneKeyboard(adb: adb)
    keyboard.phoneID = { [weak self] serial in self?.monitor?.phoneKey(serial) }
    keyboard.onInputChanged = { [weak self] serial, input in
      self?.mirrorWindows[serial]?.eventView.macInput = input
    }
    return keyboard
  }()
  private var shuttingDown = false
  var showSoftwareKeyboard: Bool { UserDefaults.standard.bool(forKey: "mirror.showSoftwareKeyboard") }

  func setSoftwareKeyboardVisible(_ visible: Bool) {
    guard !shuttingDown else { return }
    UserDefaults.standard.set(visible, forKey: "mirror.showSoftwareKeyboard")
    for (serial, controller) in mirrorWindows where controller.connectionState != .disconnected {
      let change = phoneKeyboard.setVisible(visible, serial: serial)
      Task { [weak controller] in
        guard await !change.value, !shuttingDown, showSoftwareKeyboard == visible,
              let controller, mirrorWindows[serial] === controller,
              let window = controller.window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Couldn’t change the on-screen keyboard setting on this phone.")
        _ = await alert.beginSheetModal(for: window)
      }
    }
  }

  /// The monitor publishes at most one transport per known Android ID.
  private func onlineSerial(for id: String) -> String? {
    lastOnlineSerials.first { phoneKey($0) == id }
  }

  /// Serialize cleanup and relaunch across USB, Wi-Fi and mobile handoffs.
  /// If the phone disappears during a restore, retry only on that phone.
  private func restoreMirror(id: String, serial: String, after window: MirrorWindowController? = nil) {
    let keyboard = phoneKeyboard.setVisible(nil, serial: serial)
    closingMirrors[id] = Task {
      defer { closingMirrors[id] = nil }
      await window?.waitUntilStopped()
      if let mute = await window?.takePhoneMute() { pendingUnmute[id] = mute }
      _ = await keyboard.value
      var tried = Set<String>()
      while let current = onlineSerial(for: id), tried.insert(current).inserted {
        if current != serial, phoneKeyboard.hasSavedSettings(serial: current) {
          _ = await phoneKeyboard.setVisible(nil, serial: current).value
        }
        if let mute = pendingUnmute[id], await MediaVolume.unmute(mute, { [adb] in
          try await adb.shell($0, serial: current)
        }) { pendingUnmute[id] = nil }
      }
    }
  }

  /// Settings › Codec changed: forget fallbacks and restart with the new one.
  func codecSettingChanged() {
    fallbackVideo.removeAll()
    desktopCodec.removeAll()
    mirrorLaunchSettingsChanged()
  }

  /// scrcpy-server records the current `screen_off_timeout` and its CleanUp
  /// process restores it when the server dies. On a relaunch the previous
  /// server's value can still be in place (its CleanUp hasn't run yet, or was
  /// lost to a reboot), so the new server would record our own value and never
  /// restore. Remember the phone's real value and put it back before launching.
  private func prepareScreenOffTimeout(serial: String) async {
    // A leftover mostly means the phone restarted mid-mirror, which gives a
    // wireless phone a new port and so a new serial; its id stays the same.
    let legacyKey = "mirror.originalScreenOffTimeout.\(serial)"
    let key = monitor?.phoneKey(serial).map { "mirror.originalScreenOffTimeout.\($0)" } ?? legacyKey
    let raw = try? await adb.shell("settings get system screen_off_timeout", serial: serial)
    guard mirrorWindows[serial] != nil, !shuttingDown, !Task.isCancelled,
          let current = raw.flatMap({ Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) else { return }
    if current != Self.keepAwakeScreenOffTimeoutMs {
      UserDefaults.standard.set(current, forKey: key)
      return
    }
    let defaults = UserDefaults.standard
    let legacy = Self.isWireless(serial) ? nil : defaults.object(forKey: legacyKey)
    guard let original = (defaults.object(forKey: key) ?? legacy) as? Int,
          original >= 0, original != Self.keepAwakeScreenOffTimeoutMs else { return }
    log.notice("restoring leftover screen_off_timeout to \(original) before launch")
    _ = try? await adb.shell("settings put system screen_off_timeout \(original)", serial: serial)
  }

  /// Coalesce settings, manual refreshes and fold changes. At most one
  /// launcher may own the window, even while the main actor is suspended.
  private func restartMirror(for serial: String) async {
    guard !shuttingDown, let controller = mirrorWindows[serial] else { return }
    if startingMirrors[serial] != nil || controller.isRestarting || controller.connectionState == .reconnecting {
      controller.restartPending = true
      return
    }
    if await relaunchSession(for: serial, in: controller) == .failed {
      await reconnect(serial: serial, controller: controller)
    }
  }

  private func runPendingRestart(for serial: String) {
    guard let controller = mirrorWindows[serial], controller.restartPending,
          !controller.isRestarting, controller.connectionState == .connected else { return }
    controller.restartPending = false
    Task { [weak controller] in
      guard let controller, mirrorWindows[serial] === controller else { return }
      await restartMirror(for: serial)
    }
  }

  private enum RelaunchOutcome { case restarted, abandoned, failed }

  private func relaunchSession(for serial: String, in controller: MirrorWindowController) async -> RelaunchOutcome {
    guard !shuttingDown, !controller.isRestarting, mirrorWindows[serial] === controller else { return .abandoned }
    controller.isRestarting = true
    controller.restartPending = false
    defer {
      controller.isRestarting = false
      runPendingRestart(for: serial)
    }
    pollTasks.removeValue(forKey: serial)?.cancel()
    let device = monitor?.devices.first { $0.id == serial } ??
      Device(id: serial, model: controller.session.deviceName, state: .online)
    controller.unbindControl()
    await controller.session.stop()
    guard !shuttingDown, mirrorWindows[serial] === controller else { return .abandoned }

    do {
      try await launchWithFallbacks(for: device, into: controller)
      guard mirrorWindows[serial] === controller else { return .abandoned }
      controller.connectionState = .connected
      startActiveDisplayPolling(for: device)
      return .restarted
    } catch {
      guard !shuttingDown, mirrorWindows[serial] === controller else { return .abandoned }
      log.error("restart failed: \(error.localizedDescription, privacy: .private)")
      return .failed
    }
  }

  // MARK: reconnect

  /// The stream behind a Mirror window ended by itself (the server died, the
  /// picture couldn't recover) while the phone may still be connected.
  /// Reconnects into the same window; it shows that it's reconnecting.
  func mirrorSessionEnded(serial: String, controller: MirrorWindowController) async {
    guard !shuttingDown, mirrorWindows[serial] === controller, !controller.isRestarting,
          controller.connectionState == .connected, case .failed = controller.session.state else { return }
    pollTasks.removeValue(forKey: serial)?.cancel()
    controller.unbindControl()
    guard controller.recovery.shouldRetry() else {
      log.error("session keeps ending; waiting for a manual retry")
      await waitForRetry(serial: serial, controller: controller)
      return
    }
    await reconnect(serial: serial, controller: controller)
  }

  /// The window's Retry button, or the Mac waking with a disconnected window.
  func retryMirror(serial: String, controller: MirrorWindowController) async {
    guard mirrorWindows[serial] === controller, controller.connectionState == .disconnected else { return }
    controller.recovery = StreamRecovery()
    await reconnect(serial: serial, controller: controller)
  }

  private func reconnect(serial: String, controller: MirrorWindowController) async {
    guard !shuttingDown, mirrorWindows[serial] === controller, controller.connectionState != .reconnecting else { return }
    controller.connectionState = .reconnecting
    for (attempt, delay) in StreamRecovery.delays.enumerated() {
      try? await Task.sleep(for: delay)
      guard !shuttingDown, !Task.isCancelled, mirrorWindows[serial] === controller else { return }
      guard lastOnlineSerials.contains(serial) else { continue }
      log.notice("reconnecting, attempt \(attempt + 1)")
      switch await relaunchSession(for: serial, in: controller) {
      case .restarted:
        // A session that died while starting was reported during this loop
        // and ignored; it counts as a failed try.
        guard controller.session.state == .streaming else { continue }
        controller.connectionState = .connected
        return
      case .abandoned:
        return
      case .failed:
        continue
      }
    }
    guard mirrorWindows[serial] === controller else { return }
    log.error("couldn't reconnect")
    await waitForRetry(serial: serial, controller: controller)
  }

  private func waitForRetry(serial: String, controller: MirrorWindowController) async {
    controller.connectionState = .reconnecting
    pollTasks.removeValue(forKey: serial)?.cancel()
    controller.unbindControl()
    await controller.session.stop()
    guard mirrorWindows[serial] === controller else { return }
    controller.setPhoneMuted(false)
    _ = await phoneKeyboard.setVisible(nil, serial: serial).value
    guard mirrorWindows[serial] === controller else { return }
    controller.connectionState = .disconnected
  }

  // MARK: fold/unfold polling

  private func startActiveDisplayPolling(for device: Device) {
    pollTasks[device.id]?.cancel()
    guard let session = mirrorWindows[device.id]?.session else { return }
    let (events, signals) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(2))
    session.onVideoSession = { signals.yield(true) }
    pollTasks[device.id] = Task { [weak self] in
      // Keep checking the cellular data policy independently. Recheck the
      // physical panel periodically for folds that send no session header.
      let timer = Task {
        while !Task.isCancelled {
          do { try await Task.sleep(for: .seconds(1)) } catch { return }
          signals.yield(false)
        }
      }
      defer { timer.cancel(); signals.finish() }
      var nextPanelCheck = ContinuousClock.now.advanced(by: .seconds(8))
      for await reconfigured in events {
        guard let self, !Task.isCancelled else { break }
        let inspect = reconfigured || self.activePanel[device.id]?.needsFrequentChecks != false
          || ContinuousClock.now >= nextPanelCheck
        if inspect { nextPanelCheck = ContinuousClock.now.advanced(by: .seconds(8)) }
        await self.checkActiveDisplay(for: device, inspectPanel: inspect, reconfigured: reconfigured)
      }
    }
  }

  /// Manually trigger a re-pick — wired to Cmd+R from the mirror window. Also
  /// useful as a fallback if our poller fails to catch a fold/rotation event.
  func refreshActiveDisplay(for device: Device) async {
    log.notice("manual refresh")
    await checkActiveDisplay(for: device, force: true)
  }

  private func checkActiveDisplay(for device: Device, force: Bool = false,
                                  inspectPanel: Bool = true, reconfigured: Bool = false) async {
    guard let controller = mirrorWindows[device.id] else { return }
    // Reuse the display poll so network changes and display changes cannot
    // independently restart the same encoder. Toggle changes use this path too.
    if !force, MobileMirroring.shared.phone?.serial == device.id {
      let limit = await MobileMirroring.shared.shouldLimit(device.id, adb: adb)
      guard !Task.isCancelled, mirrorWindows[device.id] === controller, !controller.isRestarting else { return }
      if limit != controller.lowDataActive {
        // restartMirror cancels this poll task and starts a fresh one.
        Task {
          guard self.mirrorWindows[device.id] === controller else { return }
          await self.restartMirror(for: device.id)
        }
        return
      }
    }
    guard inspectPanel else { return }
    let displays: [DisplayInfo]
    do {
      displays = try await adb.physicalDisplays(serial: device.id)
    } catch {
      if !Task.isCancelled { log.error("display poll: \(error)") }
      return
    }
    guard !Task.isCancelled, mirrorWindows[device.id] === controller else { return }
    let previous = activePanel[device.id]
    guard let selection = MirrorPanel(displays: displays, previous: previous, force: force) else { return }
    let pick = selection.observed
    activePanel[device.id] = selection
    guard force || previous?.matches(pick) != true else { return }
    // The encoder has already adapted to this rotation. A physical panel
    // switch still needs a new capture target. Manual refresh always restarts.
    if reconfigured, !force, previous?.displayID == pick.id { return }
    log.notice("PANEL CHANGED -> id=\(pick.id) \(pick.width)x\(pick.height) rot=\(pick.rotation)")
    // Starting the replacement poll cancels this task. Keep the launch
    // independent, including any retries it needs.
    Task {
      guard self.mirrorWindows[device.id] === controller else { return }
      await self.restartMirror(for: device.id)
    }
  }

  func configureGalaxyUSB(for device: Device) {
    guard let window = mirrorWindows[device.id]?.window ?? connectController?.window else { return }
    window.makeKeyAndOrderFront(nil)
    checkGalaxyUSB(device, window: window, manual: true)
  }

  func canConfigureGalaxyUSB(for device: Device) -> Bool {
    device.isSamsung && device.transport == .wifi && (mirrorWindows[device.id] != nil || connectController != nil)
  }

  // MARK: troubleshooting

  /// Remove only our session artifacts on devices published by the monitor.
  func cleanupScrcpyServers() async throws {
    let online = monitor?.devices.filter { $0.state == .online } ?? []
    guard !online.isEmpty else {
      throw DroidMirroringError.deviceNotFound("No online devices found")
    }
    let sessionID = String(repeating: "[0-9a-f]", count: 8)
    let uuid = [8, 4, 4, 4, 12].map { String(repeating: "[0-9A-F]", count: $0) }.joined(separator: "-")
    let names = ["scrcpy-server-\(sessionID).jar", "scrcpy-server-applist-\(uuid).jar", "aphone-awake-\(uuid).dex"]
    let paths = names.map { "/data/local/tmp/" + $0 }.joined(separator: " ")
    for device in online {
      try await adb.runFileCommand("rm -f \(paths)", serial: device.id)
    }
  }
}
