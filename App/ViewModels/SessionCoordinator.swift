import Foundation
import AppKit
import ADBKit
import DeviceDiscovery
import ScrcpyClient
import MirrorEngine
import FusionEngine
import SharedModels
import os

private let log = Logger(subsystem: "io.github.vzts.aphonemirroring", category: "coordinator")

/// Top-level glue between UI and engines. Owned by `APhoneMirroringApp`.
///
/// Per-device state machine:
///   1. User picks a device → `startMirror`
///   2. We pick the largest active physical display (folded outer / unfolded inner)
///      and launch a scrcpy session pinned to its display_id
///   3. A 1.5s poll watches for fold/unfold; on change we tear the session down and
///      relaunch on the new display_id. The mirror window stays open and just
///      re-receives the new size via `onDimensionsChanged` → auto-resize.
@MainActor
final class SessionCoordinator: ObservableObject {
  static let shared = SessionCoordinator()

  /// Best-effort synchronous cleanup invoked from the AppDelegate's
  /// `applicationShouldTerminate`. Stops every live mirror / fusion / files
  /// window in parallel so scrcpy-server's `cleanup=true` hook fires before we
  /// die, releasing any virtual displays on the device.
  func shutdownEverything() async {
    for serial in mirrorWindows.keys {
      await restoreOnScreenKeyboard(serial: serial)
    }
    await withTaskGroup(of: Void.self) { group in
      for (_, controller) in mirrorWindows {
        group.addTask { await controller.session.stop() }
      }
      for (_, controller) in fusionWindows {
        group.addTask {
          if let f = await controller.fusion { await f.mirrorSession.stop() }
        }
      }
      for (serial, token) in freeformTokens {
        if let activator = freeformActivators[serial] {
          group.addTask { await activator.deactivate(token) }
        }
      }
    }
    mirrorWindows.removeAll()
    fusionWindows.removeAll()
    freeformTokens.removeAll()
    freeformActivators.removeAll()
  }

  private let adb = ADBClient()
  private var mirrorWindows: [String: MirrorWindowController] = [:]
  private var filesWindows: [String: FilesWindowController] = [:]
  private var fusionWindows: [String: FusionAppWindowController] = [:]
  private var freeformActivators: [String: FreeformActivator] = [:]
  private var freeformTokens: [String: ActivationToken] = [:]
  private var activePanel: [String: (id: Int, width: Int, height: Int, rotation: Int)] = [:]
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

  private var trustedKey = "mirror.trustedDeviceSerials"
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

  /// 주소만으로는 신뢰하지 않습니다. 이전 버전에서 저장한 주소는 MAC도 대조합니다.
  private func rememberWireless(_ serial: String) {
    guard let id = monitor?.phoneKey(serial) else { return }
    Task {
      let address: (host: String, port: Int)
      let parts = serial.split(separator: ":")
      if parts.count == 2, let port = Int(parts[1]) {
        address = (String(parts[0]), port)
      } else if let service = try? await ResourceLocator.wirelessClient().announcedAddress(for: serial) {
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
  var needsShutdown: Bool { hasActiveSession || !freeformTokens.isEmpty }

  /// Called from the App on every DeviceMonitor publish. Opens Mirror for the
  /// first online device we haven't already auto-mirrored this session,
  /// provided the user hasn't disabled the auto-mirror preference.
  /// Also tears down Mirror/Files for devices that just disappeared, and
  /// toggles the "no device connected" placeholder window.
  func autoMirrorIfNeeded(devices: [Device]) {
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
      rememberWireless(serial)
    }
    if lostLastPhone { connectController?.pairing.retry() }

    // Reap zombies — when USB is unplugged the device drops out of the publish
    // list, but our Mirror controller still holds a frozen frame. Close it so
    // the Waiting placeholder can take over.
    if !online.isEmpty, lostWirelessPhone != nil { lostWirelessPhone = nil }
    for serial in Array(mirrorWindows.keys) where !onlineSerials.contains(serial) {
      log.notice("device \(serial) gone — closing Mirror")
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

    let autoEnabled = UserDefaults.standard.object(forKey: "mirror.autoOnConnect") as? Bool ?? true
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

  /// Quality, sound, and keep-awake are scrcpy-server launch options, so open
  /// mirrors restart to pick them up. Debounced so dragging the bitrate slider
  /// restarts once, after it settles.
  func mirrorLaunchSettingsChanged(refreshAudio: Bool = false) {
    settingsRestart?.cancel()
    settingsRestart = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 700_000_000)
      guard !Task.isCancelled, let self else { return }
      for (serial, controller) in Array(self.mirrorWindows) {
        controller.isRestarting = true
        await self.restartMirror(for: serial)
        if refreshAudio { self.mirrorWindows[serial]?.refreshAudioOutput() }
      }
    }
  }

  /// Title-bar button and Device menu: flip the setting itself, then apply.
  func setPhoneScreenOff(_ on: Bool) {
    UserDefaults.standard.set(on, forKey: "mirror.autoScreenOff")
    phoneScreenOffChanged(on)
  }

  /// More menu and View menu: one setting for every mirror window.
  func setNavigationButtonsVisible(_ visible: Bool) {
    UserDefaults.standard.set(visible, forKey: "mirror.showNavigationButtons")
    mirrorWindows.values.forEach { $0.applyNavigationButtonsVisible(visible) }
  }

  func phoneScreenOffChanged(_ on: Bool) {
    mirrorWindows.values.forEach { $0.applyPhoneScreenOff(on) }
  }

  func clipboardSyncChanged(_ on: Bool) {
    mirrorWindows.values.forEach { $0.applyClipboardSync(on) }
  }

  // MARK: Connect window

  /// Show the Connect window whenever nothing is mirroring and no trusted
  /// phone is about to be; hide it as soon as a Mirror takes over.
  func syncConnectWindow(willMirror: Bool = false) {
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
      NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: wc.window, queue: .main) { [weak self, weak wc] _ in
        MainActor.assumeIsolated {
          // Still registered means the user closed it (we unregister before closing).
          guard let self, let wc, self.connectController === wc else { return }
          wc.pairing.stop()
          self.connectController = nil
          self.connectBaseline = nil
          self.connectDismissed = true
        }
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
    guard lastOnlineSerials.contains(device.id) else { return }
    if device.transport == .wifi { pausedPhones.remove(monitor?.phoneKey(device.id) ?? device.id) }
    trustDevice(device.id)
    if let existing = mirrorWindows[device.id] {
      existing.window?.makeKeyAndOrderFront(nil)
      return
    }
    guard startingMirrors[device.id] == nil else { return }
    let launch = UUID()
    startingMirrors[device.id] = launch
    defer {
      if startingMirrors[device.id] == launch { startingMirrors.removeValue(forKey: device.id) }
    }
    let pick = try? await adb.pickActiveDisplay(serial: device.id)
    guard startingMirrors[device.id] == launch, lastOnlineSerials.contains(device.id) else { return }
    let displayId = pick?.id ?? 0
    activePanel[device.id] = (
      id: displayId,
      width: pick?.width ?? 0,
      height: pick?.height ?? 0,
      rotation: pick?.rotation ?? 0
    )
    do {
      let c = try makeMirrorWindow(for: device)
      try await launchWithFallbacks(for: device, displayId: displayId, into: c)
      guard mirrorWindows[device.id] === c else { await c.session.stop(); return }
      startActiveDisplayPolling(for: device)
      checkGalaxyUSB(device, window: c.window)
    } catch {
      guard startingMirrors[device.id] == launch else { return }
      // A display the phone doesn't have stops the server right after it
      // connects; only the reason the launcher adds from the server's console
      // ("Display 5 not found") tells it apart from other failures. Other
      // displays (a foldable's cover) stay put: the main one may be off.
      if displayId != 0, lastOnlineSerials.contains(device.id),
         error.localizedDescription.range(of: #"Display \d+ not found"#, options: .regularExpression) != nil {
        log.error("launch failed for \(device.id) on display \(displayId): \(error.localizedDescription, privacy: .public). Retrying with displayId=0...")
        activePanel.removeValue(forKey: device.id)
        mirrorWindows.removeValue(forKey: device.id)?.close()
        do {
          let controller = try makeMirrorWindow(for: device)
          try await launchWithFallbacks(for: device, displayId: 0, into: controller)
          guard mirrorWindows[device.id] === controller else { await controller.session.stop(); return }
          startActiveDisplayPolling(for: device)
          checkGalaxyUSB(device, window: controller.window)
          return
        } catch {
          guard startingMirrors[device.id] == launch else { return }
        }
      }

      let name = device.displayName
      let detailMsg = String(localized: "If this keeps happening, open Settings › Advanced, choose Remove Leftover Mirroring Files, then reconnect the phone.")
        + "\n\n\(name) · \(androidVersionName(sdk: device.androidSDK)) · \(device.transport.rawValue)\n\(error.localizedDescription)"
      mirrorWindows.removeValue(forKey: device.id)?.close()
      syncConnectWindow()
      // The phone dropped off mid-launch (Wi-Fi blip): nothing to report —
      // the Connect window shows it, and Mirror reopens when it's back.
      guard lastOnlineSerials.contains(device.id) else {
        log.notice("launch failed because \(device.id) went away — waiting for it to return")
        return
      }
      let alert = NSAlert()
      alert.messageText = String(localized: "Couldn't start mirroring")
      alert.informativeText = detailMsg
      alert.addButton(withTitle: String(localized: "OK"))
      // A sheet, not runModal: a modal loop would stall auto-mirroring and
      // every other phone until someone clicks OK.
      if let window = connectController?.window, window.isVisible {
        alert.beginSheetModal(for: window, completionHandler: nil)
      } else {
        alert.runModal()
      }
    }
  }

  /// One place that creates, registers, and shows a Mirror window, so every
  /// path gets the same close handling and hands off from the Connect window.
  private func makeMirrorWindow(for device: Device) throws -> MirrorWindowController {
    let c = try MirrorWindowController(deviceName: device.displayName)
    c.deviceSerial = device.id
    mirrorWindows[device.id] = c
    let serial = device.id
    NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: c.window, queue: .main) { [weak self, weak c] _ in
      MainActor.assumeIsolated {
        // Programmatic closes unregister first, so a hit here is the user's red button.
        guard let self, let c, self.mirrorWindows[serial] === c else { return }
        self.mirrorWindows.removeValue(forKey: serial)
        self.pollTasks.removeValue(forKey: serial)?.cancel()
        self.activePanel.removeValue(forKey: serial)
        self.connectDismissed = true
      }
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
    let autoEnabled = UserDefaults.standard.object(forKey: "mirror.autoOnConnect") as? Bool ?? true
    guard autoEnabled else {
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
    trustDevice(device.id)
    if let existing = filesWindows[device.id] {
      existing.window?.makeKeyAndOrderFront(nil)
      return
    }
    let controller = FilesWindowController(device: device)
    filesWindows[device.id] = controller
    controller.showWindow(nil)
    NotificationCenter.default.addObserver(
      forName: NSWindow.willCloseNotification,
      object: controller.window,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.filesWindows.removeValue(forKey: device.id)
      }
    }
  }

  // MARK: fusion mode

  func appCatalog() -> AppCatalog {
    AppCatalog(adb: adb)
  }

  /// Open a single Android desktop on a virtual display, no specific app forced.
  /// Used by the "Desktop Mode" button — the device shows whatever its launcher
  /// (Samsung DeX / Pixel / AOSP) puts on a secondary display.
  func openDesktop(for device: Device, size: CGSize = CGSize(width: 2560, height: 1440), dpi: Int = 160) async {
    trustDevice(device.id)
    let pseudoApp = InstalledApp(packageName: "desktop", label: "Desktop", iconPNG: nil)
    let key = fusionKey(serial: device.id, packageName: pseudoApp.packageName)
    if let existing = fusionWindows[key] {
      existing.window?.makeKeyAndOrderFront(nil)
      return
    }
    do {
      let activator = freeformActivators[device.id] ?? FreeformActivator(adb: adb)
      freeformActivators[device.id] = activator
      if freeformTokens[device.id] == nil {
        freeformTokens[device.id] = try await activator.activate(serial: device.id)
      }

      let controller = try FusionAppWindowController(appLabel: String(localized: "Desktop — \(device.displayName)"))
      fusionWindows[key] = controller
      controller.showWindow(nil)

      let renderer = controller.renderer
      let resources = try ResourceLocator.scrcpyResources()
      let launcher = FusionLauncher(adb: adb, scrcpyResources: resources)
      let session = try await launcher.openDesktop(
        serial: device.id,
        size: size,
        dpi: dpi,
        frameSink: { pixelBuffer, _ in
          renderer.render(pixelBuffer: pixelBuffer)
        }
      )
      await controller.attach(session)

      NotificationCenter.default.addObserver(
        forName: NSWindow.willCloseNotification,
        object: controller.window,
        queue: .main
      ) { [weak self] _ in
        Task { @MainActor in
          await self?.fusionWindowDidClose(deviceSerial: device.id, packageName: pseudoApp.packageName)
        }
      }
    } catch {
      NSAlert(error: error).runModal()
      fusionWindows[key]?.close()
      fusionWindows[key] = nil
    }
  }

  /// Launch one Android app into its own borderless window. Activates the
  /// device-wide freeform settings on first launch per-session; the snapshot
  /// is restored when the last Fusion window for that device closes.
  func launchFusionApp(for device: Device, app: InstalledApp, size: CGSize = CGSize(width: 2560, height: 1440), dpi: Int = 160) async {
    trustDevice(device.id)
    let key = fusionKey(serial: device.id, packageName: app.packageName)
    if let existing = fusionWindows[key] {
      existing.window?.makeKeyAndOrderFront(nil)
      return
    }
    do {
      let activator = freeformActivators[device.id] ?? FreeformActivator(adb: adb)
      freeformActivators[device.id] = activator
      if freeformTokens[device.id] == nil {
        freeformTokens[device.id] = try await activator.activate(serial: device.id)
      }

      let controller = try FusionAppWindowController(appLabel: app.label)
      fusionWindows[key] = controller
      controller.showWindow(nil)

      let renderer = controller.renderer
      let resources = try ResourceLocator.scrcpyResources()
      let launcher = FusionLauncher(adb: adb, scrcpyResources: resources)
      let session = try await launcher.launch(
        packageName: app.packageName,
        serial: device.id,
        size: size,
        dpi: dpi,
        frameSink: { pixelBuffer, _ in
          renderer.render(pixelBuffer: pixelBuffer)
        }
      )
      await controller.attach(session)

      NotificationCenter.default.addObserver(
        forName: NSWindow.willCloseNotification,
        object: controller.window,
        queue: .main
      ) { [weak self] _ in
        Task { @MainActor in
          await self?.fusionWindowDidClose(deviceSerial: device.id, packageName: app.packageName)
        }
      }
    } catch {
      NSAlert(error: error).runModal()
      fusionWindows[key]?.close()
      fusionWindows[key] = nil
    }
  }

  private func fusionWindowDidClose(deviceSerial: String, packageName: String) async {
    let key = fusionKey(serial: deviceSerial, packageName: packageName)
    fusionWindows.removeValue(forKey: key)
    // When the last Fusion window for this device closes, restore the global settings.
    let stillOpen = fusionWindows.keys.contains { $0.hasPrefix(deviceSerial + "|") }
    if !stillOpen,
       let token = freeformTokens.removeValue(forKey: deviceSerial),
       let activator = freeformActivators[deviceSerial] {
      await activator.deactivate(token)
    }
  }

  private func fusionKey(serial: String, packageName: String) -> String {
    "\(serial)|\(packageName)"
  }

  func stopMirror(for device: Device) async {
    pollTasks[device.id]?.cancel(); pollTasks.removeValue(forKey: device.id); activePanel.removeValue(forKey: device.id)
    for key in fusionWindows.keys.filter({ $0.hasPrefix(device.id + "|") }) { fusionWindows[key]?.close(); fusionWindows[key] = nil }
    if let t = freeformTokens.removeValue(forKey: device.id), let a = freeformActivators[device.id] { await a.deactivate(t) }
    guard let controller = mirrorWindows.removeValue(forKey: device.id) else { return }
    await controller.session.stop(); controller.close()
  }

  func disconnectWirelessDevice(for device: Device) async {
    guard device.transport == .wifi else { return }
    pausedPhones.insert(monitor?.phoneKey(device.id) ?? device.id)
    startingMirrors.removeValue(forKey: device.id)
    connectDismissed = true
    closeConnectWindow()
    if let mc = mirrorWindows[device.id] {
      pollTasks[device.id]?.cancel(); pollTasks.removeValue(forKey: device.id); activePanel.removeValue(forKey: device.id)
      autoMirroredSerials.remove(device.id)
      mirrorWindows.removeValue(forKey: device.id)
      await mc.session.stop(); mc.close()
    }
    for key in fusionWindows.keys.filter({ $0.hasPrefix(device.id + "|") }) { fusionWindows[key]?.close(); fusionWindows[key] = nil }
    if let t = freeformTokens.removeValue(forKey: device.id), let a = freeformActivators[device.id] { await a.deactivate(t) }
    filesWindows[device.id]?.close(); filesWindows.removeValue(forKey: device.id); autoMirroredSerials.remove(device.id)
    let parts = device.id.split(separator: ":").map(String.init)
    if parts.count == 2, let p = Int(parts[1]) {
      do { try await ResourceLocator.wirelessClient().disconnect(host: parts[0], port: p); log.notice("disconnected \(device.id)") }
      catch { log.error("disconnect error: \(error)") }
    } else {
      let b = Bundle.main.url(forResource: "adb", withExtension: nil) ?? URL(fileURLWithPath: "/usr/local/bin/adb")
      let pr = Process(); pr.executableURL = b; pr.arguments = ["disconnect", device.id]
      let pp = Pipe(); pr.standardOutput = pp; pr.standardError = pp
      do { try pr.run(); pr.waitUntilExit(); log.notice("disconnected \(device.id)") }
      catch { log.error("disconnect error: \(error)") }
    }
  }

  // MARK: launch / relaunch

  private func launchSession(
    for device: Device,
    displayId: Int,
    into controller: MirrorWindowController,
    audioEnabled: Bool = true,
    codecOverride: String? = nil,
    encoder: String? = nil
  ) async throws {
    let resources = try ResourceLocator.scrcpyResources()
    let launcher = ScrcpyServerLauncher(adb: adb, serial: device.id, resources: resources)

    // Video knobs from Settings. Defaults: H.265 at 60 fps and 8 Mbps — the
    // phone's native resolution stays sharp in motion at that rate, and heat
    // depends far more on frame rate than on bitrate.
    let defaults = UserDefaults.standard
    let codec = codecOverride ?? defaults.string(forKey: "mirror.codec") ?? "h265"
    let bitrateMbps = (defaults.object(forKey: "mirror.bitrate") as? Int) ?? 8
    let maxFps = (defaults.object(forKey: "mirror.maxFps") as? Int) ?? 60
    let audioOutput = defaults.string(forKey: "mirror.audioOutput") ?? "mac"
    // 미러링 중에는 화면이 자동으로 꺼질 때까지 30분을 기다립니다.
    await prepareScreenOffTimeout(serial: device.id)
    await prepareOnScreenKeyboard(serial: device.id)

    let options = ScrcpyOptions(
      videoBitRate: bitrateMbps * 1_000_000,
      maxFps: maxFps,
      videoCodec: codec,
      videoEncoder: encoder,
      audioCodec: "opus",
      audioEnabled: audioEnabled && audioOutput == "mac",
      controlEnabled: true,
      displayId: displayId,
      screenOffTimeoutMs: Self.keepAwakeScreenOffTimeoutMs
    )
    try await controller.session.start(launcher: launcher, options: options)
    await controller.bindControl()
  }

  private static let keepAwakeScreenOffTimeoutMs = 30 * 60 * 1000

  /// Video a phone fell back to; kept until the codec setting changes so
  /// relaunches (rotation, settings) don't sit through the failing tries.
  private var fallbackVideo: [String: (codec: String, encoder: String?)] = [:]

  /// Launch, stepping down until something works: without audio (phones with
  /// no audio HAL), then H.264 (encoders that won't start), then — when the
  /// phone says its encoder failed — its software H.264 encoder. H.265 that
  /// only runs well under the screen's size gets one try at H.264 too. Used
  /// by every launch path — first start, settings restart, display change.
  private func launchWithFallbacks(for device: Device, displayId: Int, into controller: MirrorWindowController) async throws {
    let userCodec = UserDefaults.standard.string(forKey: "mirror.codec") ?? "h265"
    var steps: [(audio: Bool, codec: String?, encoder: String?)]
    if let remembered = fallbackVideo[device.id] {
      steps = [(true, remembered.codec, remembered.encoder), (false, remembered.codec, remembered.encoder)]
    } else {
      steps = [(true, nil, nil), (false, nil, nil)]
      if userCodec != "h264" { steps.append((false, "h264", nil)) }
    }
    var lastError: Error?
    var sizeChecked = false
    var index = 0
    while index < steps.count {
      let step = steps[index]
      if index > 0 { await controller.session.stop() }
      guard mirrorWindows[device.id] === controller else { throw CancellationError() }
      do {
        try await launchSession(for: device, displayId: displayId, into: controller,
                                audioEnabled: step.audio, codecOverride: step.codec, encoder: step.encoder)
        let codec = step.codec ?? userCodec
        // H.265 well under the screen's size: the phone's H.265 encoder can't
        // take it (a software one; the emulator's tops out at 512 px, giving
        // 230x512 for 1080x2400), so scrcpy shrank the stream to fit. H.264
        // next (with sound, then without), once; if that fails, the steps
        // after it still stand.
        if codec == "h265", step.encoder == nil, !sizeChecked, let shrunk = shrunkStream(device, controller) {
          sizeChecked = true
          log.notice("\(device.id) streams H.265 at \(shrunk, privacy: .public) — trying H.264")
          let h264: [(audio: Bool, codec: String?, encoder: String?)] =
            step.audio ? [(true, "h264", nil), (false, "h264", nil)] : [(false, "h264", nil)]
          steps.insert(contentsOf: h264, at: index + 1)
          index += 1
          continue
        }
        if codec != userCodec || step.encoder != nil, fallbackVideo[device.id] == nil {
          fallbackVideo[device.id] = (codec, step.encoder)
          log.notice("\(device.id) mirrors with \(codec) \(step.encoder ?? "") (fallback)")
        }
        return
      } catch {
        lastError = error
        log.warning("launch step \(index) (audio=\(step.audio), codec=\(step.codec ?? userCodec), encoder=\(step.encoder ?? "default")) failed for \(device.id): \(error.localizedDescription, privacy: .public)")
        let retryable: Bool = {
          switch error as? DroidMirroringError {
          case .audioUnavailable, .scrcpyProtocol: return true
          default: return false
          }
        }()
        if !retryable || !lastOnlineSerials.contains(device.id) { break }
        // Last planned step, and the phone blamed its encoder (the reason
        // the launcher adds from the server's console): its hardware encoder
        // won't run, so try the software one — slower, but on every phone.
        // Sound first: the encoder, not audio, is what failed.
        if index == steps.count - 1, step.encoder == nil,
           error.localizedDescription.localizedCaseInsensitiveContains("encod") {
          let software = Self.softwareH264Encoder(sdk: device.androidSDK)
          steps += [(true, "h264", software), (false, "h264", software)]
        }
      }
      index += 1
    }
    throw lastError ?? DroidMirroringError.scrcpyProtocol("launch failed")
  }

  /// "WxH on a WxH screen" when the stream's long side is under 75% of the
  /// screen's. Nothing here caps the size, so that much smaller means the
  /// encoder couldn't take it (scrcpy's own alignment trims a few pixels).
  private func shrunkStream(_ device: Device, _ controller: MirrorWindowController) -> String? {
    guard let panel = activePanel[device.id], panel.width > 0, panel.height > 0 else { return nil }
    let stream = controller.session.dimensions
    let streamLong = Int(max(stream.width, stream.height))
    guard streamLong > 0, streamLong * 4 < max(panel.width, panel.height) * 3 else { return nil }
    return "\(stream.width)x\(stream.height) on a \(panel.width)x\(panel.height) screen"
  }

  /// Android's own H.264 encoder: Codec2 since Android 10, OMX before.
  private static func softwareH264Encoder(sdk: Int) -> String {
    sdk == 0 || sdk >= 29 ? "c2.android.avc.encoder" : "OMX.google.h264.encoder"
  }

  // MARK: on-screen keyboard

  /// Mac typing goes through a UHID keyboard, and Android hides the on-screen
  /// keyboard whenever a hardware one is attached — so picking up the phone
  /// mid-mirror left no way to type on it. Keep the on-screen keyboard
  /// available while mirroring; the phone's own choice is saved per device and
  /// put back when the mirror ends (or at the end of the next one, if this
  /// session never got to).
  private static let showIMEKey = "show_ime_with_hard_keyboard"

  private func prepareOnScreenKeyboard(serial: String) async {
    let saved = "mirror.originalShowIME.\(serial)"
    let raw = try? await adb.shell("settings get secure \(Self.showIMEKey)", serial: serial)
    guard let current = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !current.isEmpty else { return }
    guard current != "1" else { return }
    UserDefaults.standard.set(current, forKey: saved)
    _ = try? await adb.shell("settings put secure \(Self.showIMEKey) 1", serial: serial)
  }

  /// `endedMirror` is the window that just closed. If a newer one already took
  /// the phone (the display-0 retry), that session still needs the keyboard.
  func restoreOnScreenKeyboard(serial: String, endedMirror: MirrorWindowController? = nil) async {
    if let ended = endedMirror, let current = mirrorWindows[serial], current !== ended { return }
    let saved = "mirror.originalShowIME.\(serial)"
    guard let original = UserDefaults.standard.string(forKey: saved) else { return }
    let command = original == "null"
      ? "settings delete secure \(Self.showIMEKey)"
      : "settings put secure \(Self.showIMEKey) \(original)"
    guard (try? await adb.shell(command, serial: serial)) != nil else { return }  // unreachable: retry next time
    UserDefaults.standard.removeObject(forKey: saved)
  }

  /// Settings › Codec changed: forget fallbacks and restart with the new one.
  func codecSettingChanged() {
    fallbackVideo.removeAll()
    mirrorLaunchSettingsChanged()
  }

  /// scrcpy-server records the current `screen_off_timeout` and its CleanUp
  /// process restores it when the server dies. On a relaunch the previous
  /// server's value can still be in place (its CleanUp hasn't run yet, or was
  /// lost to a reboot), so the new server would record our own value and never
  /// restore. Remember the phone's real value and put it back before launching.
  private func prepareScreenOffTimeout(serial: String) async {
    let key = "mirror.originalScreenOffTimeout.\(serial)"
    let raw = try? await adb.shell("settings get system screen_off_timeout", serial: serial)
    guard let current = raw.flatMap({ Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) else { return }
    if current != Self.keepAwakeScreenOffTimeoutMs {
      UserDefaults.standard.set(current, forKey: key)
      return
    }
    guard let original = UserDefaults.standard.object(forKey: key) as? Int else { return }
    log.notice("restoring leftover screen_off_timeout to \(original) before launch")
    _ = try? await adb.shell("settings put system screen_off_timeout \(original)", serial: serial)
  }

  /// Tear down and re-launch the scrcpy session for `serial` without closing
  /// the mirror window.  Used when a runtime setting (audio output mode)
  /// changes and requires a new server-side configuration.  The controller's
  /// `isRestarting` flag is set by the caller so `bindControl()` can skip
  /// one-shot initialisation (auto-screen-off, audio mute, clipboard reset).
  func restartMirror(for serial: String) async {
    guard let controller = mirrorWindows[serial] else { return }
    pollTasks[serial]?.cancel()
    pollTasks[serial] = nil
    let displayId = activePanel[serial]?.id ?? 0

    let device = Device(
      id: serial,
      model: await controller.session.deviceName,
      state: .online
    )

    await controller.session.stop()

    do {
      try await launchWithFallbacks(for: device, displayId: displayId, into: controller)
      startActiveDisplayPolling(for: device)
      log.notice("session restarted for \(serial)")
    } catch {
      log.error("restart failed for \(serial): \(error.localizedDescription, privacy: .public)")
      controller.isRestarting = false
      mirrorWindows.removeValue(forKey: serial)
      activePanel.removeValue(forKey: serial)
      controller.close()
      syncConnectWindow()
    }
  }

  // MARK: fold/unfold polling

  private func startActiveDisplayPolling(for device: Device) {
    pollTasks[device.id]?.cancel()
    log.notice("starting display poll for \(device.id)")
    pollTasks[device.id] = Task { [weak self] in
      guard let self else { return }
      var tick = 0
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        guard !Task.isCancelled else { return }
        tick += 1
        await self.checkActiveDisplay(for: device, tick: tick)
      }
      log.notice("poll task ended for \(device.id)")
    }
  }

  /// Manually trigger a re-pick — wired to Cmd+R from the mirror window. Also
  /// useful as a fallback if our poller fails to catch a fold/rotation event.
  func refreshActiveDisplay(for device: Device) async {
    log.notice("manual refresh for \(device.id)")
    await checkActiveDisplay(for: device, tick: -1, force: true)
  }

  private func checkActiveDisplay(for device: Device, tick: Int, force: Bool = false) async {
    guard let controller = mirrorWindows[device.id] else {
      log.notice("tick \(tick): no controller — stopping poll")
      return
    }
    let displays: [DisplayInfo]
    do {
      displays = try await adb.physicalDisplays(serial: device.id)
    } catch {
      log.error("tick \(tick): physicalDisplays error: \(error)")
      return
    }
    let ranked = displays.sorted { a, b in
      if a.state.rank != b.state.rank { return a.state.rank > b.state.rank }
      return a.area > b.area
    }
    let current = activePanel[device.id]
    guard let pick = ranked.first else { return }

    // Trigger a relaunch when ANY of (id, width, height, rotation) changes:
    // - id/dims: fold/unfold on foldables, external display attach
    // - rotation: portrait↔landscape within the same physical panel
    let changed = force
      || current == nil
      || current?.id != pick.id
      || current?.width != pick.width
      || current?.height != pick.height
      || current?.rotation != pick.rotation
    guard changed else { return }
    log.notice("PANEL CHANGED -> id=\(pick.id) \(pick.width)x\(pick.height) rot=\(pick.rotation)")
    activePanel[device.id] = (id: pick.id, width: pick.width, height: pick.height, rotation: pick.rotation)
    await controller.session.stop()
    do {
      try await launchWithFallbacks(for: device, displayId: pick.id, into: controller)
      log.notice("relaunch OK id=\(pick.id) \(pick.width)x\(pick.height)")
    } catch {
      log.error("relaunch failed: \(error)")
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

  /// Force-remove leftover scrcpy-server jars from all connected devices.
  func cleanupScrcpyServers() async throws {
    let devices = try await adb.listDevices()
    let online = devices.filter { $0.state == .online }
    guard !online.isEmpty else {
      throw DroidMirroringError.deviceNotFound("No online devices found")
    }
    for device in online {
      try await adb.shell("rm -f /data/local/tmp/scrcpy-server*.jar", serial: device.id)
      log.notice("cleaned scrcpy-server on \(device.id)")
    }
  }
}

enum ResourceLocator {
  static func scrcpyResources() throws -> ScrcpyServerLauncher.Resources {
    let bundle = Bundle.main
    guard let jar = bundle.url(forResource: "scrcpy-server", withExtension: "jar")
            ?? bundle.url(forResource: "scrcpy-server-v\(ScrcpyServerVersion.current)", withExtension: "jar")
    else {
      throw DroidMirroringError.scrcpyProtocol("scrcpy-server.jar not bundled — run scripts/fetch-scrcpy-server.sh")
    }
    let adb = bundle.url(forResource: "adb", withExtension: nil) ?? URL(fileURLWithPath: "/usr/local/bin/adb")
    return .init(serverJar: jar, adbBinary: adb)
  }

  static func wirelessClient() -> ADBWirelessClient {
    let adb = Bundle.main.url(forResource: "adb", withExtension: nil) ?? URL(fileURLWithPath: "/usr/local/bin/adb")
    return ADBWirelessClient(adbBinary: adb)
  }
}
