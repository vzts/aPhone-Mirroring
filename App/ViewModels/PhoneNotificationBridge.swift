import AppKit
import ADBKit
import ScrcpyClient
import SharedModels
import UserNotifications
import os

private let log = Logger(subsystem: "io.github.vzts.aphonemirroring", category: "notifications")

/// Shows a connected phone's notifications in the Mac's Notification Center
/// (Settings › General › Show phone notifications on this Mac).
///
/// Nothing is installed on the phone: adb's shell may list and read its
/// notifications (`PhoneNotificationWatcher`). New ones appear here, updates
/// replace them, and dismissing one on the phone removes it here too.
/// Clicking one opens the app on the phone and its mirror.
@MainActor
final class PhoneNotificationBridge: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
  static let shared = PhoneNotificationBridge()
  static let enabledKey = "notifications.forward"
  @Published private(set) var authorization: UNAuthorizationStatus = .notDetermined
  private let adb = ADBClient()
  private var center: UNUserNotificationCenter { .current() }
  private var devices: [Device] = []
  private struct Watch {
    let phone: String
    let task: Task<Void, Never>
  }
  private var watchers: [String: Watch] = [:]
  private var permissionCheck: Task<Void, Never>?
  private var labelReads: [String: Task<Void, Never>] = [:]
  private struct AppNames {
    let names: [String: String]
    let readAt: ContinuousClock.Instant
  }
  private var labels: [String: AppNames] = [:]

  private var enabled: Bool { UserDefaults.standard.bool(forKey: Self.enabledKey) }
  private var permitted: Bool { enabled && (authorization == .authorized || authorization == .provisional) }

  private override init() {
    super.init()
    // Formerly one persistent list of installed apps was shared by all phones.
    UserDefaults.standard.removeObject(forKey: "notifications.appLabels")
  }

  /// A wireless address can be reused. Without an Android ID a notification
  /// belongs only to the current connection, never a future occupant of it.
  private func identity(_ device: Device) -> String {
    if let id = SessionCoordinator.shared.monitor?.phoneKey(device.id) { return "phone:\(id)" }
    if device.transport == .usb { return "usb:\(device.id)" }
    if let previous = watchers[device.id]?.phone, previous.hasPrefix("session:") { return previous }
    return "session:\(UUID())"
  }

  func sync(devices: [Device]) {
    self.devices = devices
    var wanted: [String: String] = [:]
    if permitted {
      for device in devices where device.state == .online { wanted[device.id] = identity(device) }
    }
    for (serial, watch) in watchers where wanted[serial] != watch.phone {
      watch.task.cancel()
      watchers[serial] = nil
      labelReads.removeValue(forKey: serial)?.cancel()
    }
    labels = labels.filter { permitted && $0.value.readAt.duration(to: .now) < .seconds(600) }
    for (serial, phone) in wanted where watchers[serial] == nil {
      let watcher = PhoneNotificationWatcher(adb: adb, serial: serial) { [weak self] change in
        await self?.handle(change, serial: serial, phone: phone)
      }
      watchers[serial] = Watch(phone: phone, task: Task { await watcher.run() })
      requestLabels(serial: serial, phone: phone)
    }
  }

  /// Re-check on activation. The user can change the system permission
  /// without toggling the in-app preference.
  func refreshPermission(ask: Bool = false) {
    permissionCheck?.cancel()
    guard enabled else {
      sync(devices: devices)
      return
    }
    permissionCheck = Task {
      if ask {
        do { _ = try await center.requestAuthorization(options: [.alert, .sound]) }
        catch { log.error("notification permission request failed: \(error.localizedDescription, privacy: .private)") }
      }
      let status = await center.notificationSettings().authorizationStatus
      guard !Task.isCancelled else { return }
      authorization = status
      sync(devices: devices)
    }
  }

  private func watching(_ serial: String, phone: String) -> Bool {
    !Task.isCancelled && permitted && watchers[serial]?.phone == phone
  }

  private func handle(_ change: PhoneNotificationWatcher.Change, serial: String, phone: String) async {
    guard watching(serial, phone: phone) else { return }
    switch change {
    case .posted(let notification, let isUpdate):
      await post(notification, serial: serial, phone: phone, isUpdate: isUpdate)
    case .removed(let key):
      center.removeDeliveredNotifications(withIdentifiers: [Self.identifier(phone, key)])
    }
  }

  private func post(_ notification: PhoneNotification, serial: String, phone: String, isUpdate: Bool) async {
    let package = notification.packageName
    if labels[phone]?.names[package] == nil { requestLabels(serial: serial, phone: phone) }
    let app = labels[phone]?.names[package] ?? package
    let content = UNMutableNotificationContent()
    if notification.title.isEmpty {
      content.title = app
    } else {
      content.title = notification.title
      content.subtitle = app
    }
    // With more than one phone connected, say which one.
    if watchers.count > 1, let device = devices.first(where: { $0.id == serial }) {
      content.subtitle = [content.subtitle, device.displayName].filter { !$0.isEmpty }.joined(separator: " · ")
    }
    content.body = notification.text
    content.threadIdentifier = "\(phone)|\(package)"
    content.userInfo = ["phone": phone, "package": package]
    // An update the app asked not to alert again for replaces the old one quietly.
    if !(isUpdate && notification.flags.contains("ONLY_ALERT_ONCE")) { content.sound = .default }
    let request = UNNotificationRequest(identifier: Self.identifier(phone, notification.key), content: content, trigger: nil)
    do {
      try await center.add(request)
      if !watching(serial, phone: phone) {
        center.removeDeliveredNotifications(withIdentifiers: [request.identifier])
      }
    } catch {
      log.error("couldn't show a notification: \(error.localizedDescription, privacy: .private)")
    }
  }

  private static func identifier(_ phone: String, _ key: String) -> String { "\(phone)|\(key)" }

  /// Fetch app names once per phone. Never hold up delivery for a slow
  /// app list and never persist another phone's app names to preferences.
  private func requestLabels(serial: String, phone: String) {
    guard labelReads[serial] == nil else { return }
    if let last = labels[phone], last.readAt.duration(to: .now) < .seconds(600) { return }
    labelReads[serial] = Task {
      let found = await readLabels(serial: serial)
      guard watching(serial, phone: phone) else { return }
      labelReads[serial] = nil
      labels[phone] = AppNames(names: found, readAt: .now)
    }
  }

  private func readLabels(serial: String) async -> [String: String] {
    guard let resources = try? ResourceLocator.scrcpyResources() else { return [:] }
    let remote = "/data/local/tmp/scrcpy-server-applist-\(UUID()).jar"
    let command = "CLASSPATH=\(remote) app_process / com.genymobile.scrcpy.Server "
      + "\(ScrcpyServerVersion.current) list_apps=true log_level=info; rm -f \(remote)"
    do {
      try await adb.push(localPath: resources.serverJar, remotePath: remote, serial: serial, mode: 0o444)
      let output = try await adb.shell(command, serial: serial)
      return PhoneNotificationParser.parseAppList(output)
    } catch {
      _ = await Task { try? await adb.shell("rm -f \(remote)", serial: serial) }.value
      return [:]
    }
  }

  nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
    guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
    let info = response.notification.request.content.userInfo
    guard let phone = info["phone"] as? String, let package = info["package"] as? String else { return }
    await open(package: package, phone: phone)
  }

  nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
      willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
    guard let phone = notification.request.content.userInfo["phone"] as? String,
          await connectedDevice(phone: phone) != nil else { return [] }
    return [.banner, .list, .sound]
  }

  private func connectedDevice(phone: String) -> Device? {
    guard permitted else { return nil }
    return devices.first { $0.state == .online && watchers[$0.id]?.phone == phone }
  }

  private func open(package: String, phone: String) async {
    guard AndroidPackage.isValidName(package), let device = connectedDevice(phone: phone) else { return }
    _ = try? await adb.shell("am start -a android.intent.action.MAIN -c android.intent.category.LAUNCHER -p \(package)",
                             serial: device.id)
    guard watching(device.id, phone: phone) else { return }
    NSApp.activate()
    await SessionCoordinator.shared.startMirror(for: device)
  }
}
