import AppKit
import SharedModels
import SwiftUI
import os

private let log = Logger(subsystem: "io.github.vzts.aphonemirroring", category: "updates")

/// Daily checks wait for the app to become active before showing a new
/// release. A user-initiated check always answers, even for a skipped version.
@MainActor
final class UpdateChecker: NSObject, ObservableObject, NSWindowDelegate {
  typealias Fetch = @Sendable (AppVersion) async -> [AppRelease]?
  static let shared = UpdateChecker(defaults: .standard, current: installedVersion, fetch: fetchReleases)
  static let notifyKey = "updates.notify"
  private static let lastCheckKey = "updates.lastCheck"
  private static let skippedKey = "updates.skippedVersion"
  private static let interval: TimeInterval = 24 * 60 * 60
  private nonisolated static let releasesAPI = URL(string: "https://api.github.com/repos/vzts/aPhone-Mirroring/releases?per_page=20")!

  enum State {
    case idle
    case checking
    case upToDate
    case available([AppRelease])
    case failed
  }

  @Published private(set) var state: State = .idle
  /// A newer release the user hasn't skipped; the menu bar menu offers it.
  @Published private(set) var pending: AppRelease?
  /// On unless the user turned update notices off.
  @Published private(set) var notify: Bool
  let current: AppVersion
  private let defaults: UserDefaults
  private let fetch: Fetch

  private var window: NSWindow?
  private var scheduleTask: Task<Void, Never>?
  private var checkTask: Task<Void, Never>?
  private var manual = false
  /// A check found an update while the user was in another app.
  private var alertWhenActive = false

  /// This build's version.
  private static let installedVersion: AppVersion = {
    #if DEBUG
    // Lets a debug build pretend to be older to see the update window.
    if let pretend = ProcessInfo.processInfo.environment["APHONE_PRETEND_VERSION"], let v = AppVersion(pretend) { return v }
    #endif
    let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
    return short.flatMap(AppVersion.init) ?? AppVersion("0")!
  }()

  init(defaults: UserDefaults, current: AppVersion, fetch: @escaping Fetch) {
    self.defaults = defaults
    self.current = current
    self.fetch = fetch
    notify = defaults.object(forKey: Self.notifyKey) as? Bool ?? true
    super.init()
    NotificationCenter.default.addObserver(self, selector: #selector(didBecomeActive),
      name: NSApplication.didBecomeActiveNotification, object: nil)
  }

  @objc private func didBecomeActive(_ notification: Notification) {
    guard alertWhenActive, notify, pending != nil else { return }
    showWindow(activate: false)
  }

  func appLaunched() {
    // 2.2.0 asked first. That answer and its launch count no longer apply.
    for key in ["updates.automaticChecks", "updates.launches"] { defaults.removeObject(forKey: key) }
    schedule()
  }

  func setNotify(_ on: Bool) {
    guard on != notify else { return }
    notify = on
    defaults.set(on, forKey: Self.notifyKey)
    if !on {
      alertWhenActive = false
      pending = nil
      if !manual, let checkTask {
        checkTask.cancel()
        self.checkTask = nil
        state = .idle
      }
    }
    schedule()
  }

  private func schedule() {
    scheduleTask?.cancel()
    scheduleTask = nil
    guard notify else { return }
    scheduleTask = Task { [weak self] in
      do {
        try await Task.sleep(for: .seconds(3))
        while !Task.isCancelled, self != nil {
          self?.beginCheck(manual: false)
          try await Task.sleep(for: .seconds(3600))
        }
      } catch {}
    }
  }

  func checkNow() {
    beginCheck(manual: true)
    showWindow(activate: true)
  }

  /// A manual request can join an automatic one. Exactly one result is
  /// published and a cancelled automatic check can never reopen its window.
  @discardableResult
  func beginCheck(manual requested: Bool) -> Task<Void, Never>? {
    if let checkTask {
      if requested { manual = true }
      return checkTask
    }
    if !requested {
      guard notify else { return nil }
      if let last = defaults.object(forKey: Self.lastCheckKey) as? Date,
         (0..<Self.interval).contains(Date().timeIntervalSince(last)) { return nil }
    }
    manual = requested
    alertWhenActive = false
    pending = nil
    state = .checking
    checkTask = Task { [weak self, fetch, current] in
      let result = await fetch(current)
      guard let self, !Task.isCancelled else { return }
      self.checkTask = nil
      self.finish(result)
    }
    return checkTask
  }

  private func finish(_ releases: [AppRelease]?) {
    guard let releases else {
      state = .failed
      log.notice("couldn't check for updates")
      return
    }
    defaults.set(Date(), forKey: Self.lastCheckKey)
    let newer = AppRelease.newer(than: current, in: releases)
    guard let newest = newer.first else {
      state = .upToDate
      return
    }
    state = .available(newer)
    let skipped = defaults.string(forKey: Self.skippedKey).flatMap(AppVersion.init)
    guard notify, manual || newest.version != skipped else { return }
    pending = newest
    guard !manual else { return }
    if NSApp?.isActive == true { showWindow(activate: false) } else { alertWhenActive = true }
  }

  func download() {
    guard case .available(let releases) = state, let newest = releases.first else { return }
    NSWorkspace.shared.open(newest.download ?? newest.page)
    closeWindow()
  }

  /// Comes back at the next daily check; the menu keeps offering it meanwhile.
  func remindLater() { closeWindow() }

  func skipThisVersion() {
    if case .available(let releases) = state, let newest = releases.first?.version {
      defaults.set(newest.description, forKey: Self.skippedKey)
    }
    pending = nil
    closeWindow()
  }

  /// The menu bar menu's "Update to …" item.
  func showPending() {
    guard pending != nil else { return }
    showWindow(activate: true)
  }

  func openReleasesPage() {
    NSWorkspace.shared.open(AppInfo.repository.appendingPathComponent("releases"))
    closeWindow()
  }

  func closeWindow() { window?.close() }

  // MARK: GitHub releases

  private nonisolated static func fetchReleases(current: AppVersion) async -> [AppRelease]? {
    var request = URLRequest(url: releasesAPI, timeoutInterval: 10)
    request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
    request.setValue("aPhoneMirroring/\(current)", forHTTPHeaderField: "User-Agent")
    if let (data, response) = try? await URLSession.shared.data(for: request),
       (response as? HTTPURLResponse)?.statusCode == 200,
       let releases = try? JSONDecoder().decode([AppRelease].self, from: data) {
      return releases
    }

    // If the API is unavailable or rate-limited, the latest release redirects
    // to a tag page. Use it for the version only.
    guard !Task.isCancelled else { return nil }
    var latest = URLRequest(url: AppInfo.repository.appendingPathComponent("releases/latest"), timeoutInterval: 10)
    latest.httpMethod = "HEAD"
    guard let (_, response) = try? await URLSession.shared.data(for: latest),
          (response as? HTTPURLResponse)?.statusCode == 200, let page = response.url,
          let tag = AppRelease.tag(fromLatestPage: page) else { return nil }
    return [AppRelease(tag: tag, notes: "", page: page, download: nil)]
  }

  // MARK: window

  /// `activate` only for what the user asked for; a scheduled notice appears
  /// without pulling the app in front.
  func windowWillClose(_ notification: Notification) {
    guard notification.object as? NSWindow === window else { return }
    window = nil
  }

  private func showWindow(activate: Bool) {
    alertWhenActive = false
    if window == nil {
      log.notice("showing the Software Update window")
      let hosting = NSHostingController(rootView: UpdateView(checker: self))
      let window = NSWindow(contentViewController: hosting)
      window.title = String(localized: "Software Update")
      window.styleMask = [.titled, .closable]
      window.isReleasedWhenClosed = false
      window.center()
      window.delegate = self
      self.window = window
    }
    if activate {
      window?.makeKeyAndOrderFront(nil)
      NSApp.activate()
    } else {
      window?.orderFront(nil)
    }
  }
}
