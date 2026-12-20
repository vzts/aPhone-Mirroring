import Foundation
import AppKit
import ADBKit
import SharedModels

/// One device's files browser state. Holds the current directory listing,
/// breadcrumb path, transfer queue + progress, and the worker that talks ADB sync.
@MainActor
final class FilesViewModel: ObservableObject {
  @Published private(set) var currentPath: String
  @Published private(set) var entries: [SyncEntry] = []
  @Published var sortOrder = [KeyPathComparator(\SyncEntry.name)] {
    didSet { if oldValue != sortOrder { present(pendingEntries ?? entries) } }
  }
  @Published private(set) var isLoading = false
  @Published private(set) var isBusy = false
  @Published var lastError: String?
  @Published var transfer: TransferState?
  @Published var installState: InstallState?

  // MARK: install state

  struct InstallState: Equatable {
    var filename: String
    var phase: Phase
    enum Phase: Equatable {
      case installing
      case succeeded(packageName: String?)
      case failed(message: String)
    }
  }

  // MARK: transfer state

  typealias TransferState = FileTransferProgress

  let device: Device
  private let adb: ADBClient
  private let cache: SyncCache?
  private let refreshListings: Bool
  private let downloadID: String
  private var closed = false
  private var action: Task<Void, Never>?
  private var loadTask: Task<Void, Never>?
  private var sortTask: Task<Void, Never>?
  private var pendingEntries: [SyncEntry]?
  private var transferTask: Task<Void, Never>?
  private var installID = UUID()

  init(device: Device, initialPath: String = "/sdcard", adb: ADBClient = ADBClient(), cacheListings: Bool = true,
       phoneID: String? = nil) {
    self.device = device
    self.currentPath = initialPath
    self.adb = adb
    refreshListings = cacheListings
    // IP:port pairs can be reassigned. Never show another phone's listing
    // while the live request for a wireless phone is in progress.
    let cacheID = phoneID ?? (device.transport == .wifi ? nil : device.id)
    downloadID = device.transport == .wifi ? (cacheID ?? UUID().uuidString) : device.id
    self.cache = cacheListings ? cacheID.flatMap { try? SyncCache(url: SyncCache.defaultURL(forSerial: $0)) } : nil
  }

  /// Quick-jump shortcuts shown in the sidebar. Mirrors common Android paths.
  static let shortcuts: [Shortcut] = [
    Shortcut(name: "Internal Storage", path: "/sdcard", systemImage: "internaldrive"),
    Shortcut(name: "Pictures",         path: "/sdcard/Pictures", systemImage: "photo.on.rectangle"),
    Shortcut(name: "DCIM",             path: "/sdcard/DCIM", systemImage: "camera"),
    Shortcut(name: "Downloads",        path: "/sdcard/Download", systemImage: "arrow.down.circle"),
    Shortcut(name: "Movies",           path: "/sdcard/Movies", systemImage: "film"),
    Shortcut(name: "Music",            path: "/sdcard/Music", systemImage: "music.note"),
    Shortcut(name: "Documents",        path: "/sdcard/Documents", systemImage: "doc"),
  ]

  struct Shortcut: Identifiable, Hashable {
    let name: String
    let path: String
    let systemImage: String
    var id: String { path }
  }

  // MARK: paths

  /// Android can store two distinct folders with canonically equivalent names.
  func isCurrentPath(_ path: String) -> Bool {
    currentPath.utf8.elementsEqual(path.utf8)
  }

  var pathComponents: [String] {
    currentPath.split(separator: "/").map(String.init)
  }

  var localDownloadRoot: URL {
    let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
      ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
    return downloads.appendingPathComponent("aPhone Mirroring").appendingPathComponent(SyncCache.directoryName(forSerial: downloadID))
  }

  /// Reserve a file action before its first suspension, including while
  /// drag providers resolve. Navigation is independent of this queue.
  @discardableResult
  func perform(_ operation: @escaping @MainActor (String) async -> Void) -> Bool {
    guard !closed, !isBusy else { return false }
    isBusy = true
    let path = currentPath
    action = Task {
      defer { isBusy = false; action = nil }
      guard !Task.isCancelled else { return }
      await operation(path)
    }
    return true
  }

  func close() {
    closed = true
    action?.cancel()
    loadTask?.cancel()
    sortTask?.cancel()
    transferTask?.cancel()
    installID = UUID()
  }

  func waitUntilStopped() async {
    await action?.value
    await transferTask?.value
    await loadTask?.value
    await sortTask?.value
  }

  // MARK: navigation

  func load() async {
    guard !closed, !Task.isCancelled else { return }
    loadTask?.cancel()
    let path = currentPath
    isLoading = true
    lastError = nil
    let task = Task {
      // Start the live request while the cache is loading and sorting.
      async let listing = adb.withSyncSession(serial: device.id) { try await $0.list(path) }
      let snapshot = await cache?.snapshot(forDirectory: path)
      guard !Task.isCancelled else { return }
      if let snapshot {
        present(snapshot.entries)
        await sortTask?.value
        guard !Task.isCancelled else { return }
        isLoading = false
      }
      do {
        let raw = try await listing
        if let snapshot, await snapshot.matches(raw) { return }
        guard !Task.isCancelled else { return }
        present(raw)
        await sortTask?.value
        guard !Task.isCancelled else { return }
        await cache?.replace(directory: path, with: raw)
      } catch {
        if !Task.isCancelled { lastError = error.localizedDescription }
      }
    }
    loadTask = task
    await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    if loadTask == task {
      isLoading = false
      loadTask = nil
    }
  }

  private func present(_ raw: [SyncEntry]) {
    sortTask?.cancel()
    pendingEntries = raw
    let order = sortOrder
    sortTask = Task {
      let result = await Self.sorted(raw, by: order)
      guard !Task.isCancelled else { return }
      pendingEntries = nil
      if entries != result { entries = result }
    }
  }

  /// Large camera rolls can take hundreds of milliseconds to sort.
  private nonisolated static func sorted(
    _ raw: [SyncEntry], by order: [KeyPathComparator<SyncEntry>]
  ) async -> [SyncEntry] {
    guard !Task.isCancelled else { return [] }
    return raw.sorted { lhs, rhs in
      if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
      for comparator in order {
        let result = comparator.compare(lhs, rhs)
        if result != .orderedSame { return result == .orderedAscending }
      }
      let names = lhs.name.localizedStandardCompare(rhs.name)
      if names != .orderedSame { return names == .orderedAscending }
      return lhs.name.utf8.lexicographicallyPrecedes(rhs.name.utf8)
    }
  }

  private func refresh(_ path: String) async {
    await cache?.invalidate(directory: path)
    if !closed, isCurrentPath(path) { await load() }
  }

  func enter(_ entry: SyncEntry) async {
    guard entry.isDirectory, let path = try? ADBClient.childPath(entry.name, in: currentPath) else { return }
    await go(to: path)
  }

  func goUp() async {
    guard currentPath != "/" else { return }
    await go(to: (currentPath as NSString).deletingLastPathComponent)
  }

  func go(to absolutePath: String) async {
    let path = absolutePath.isEmpty ? "/" : absolutePath
    guard !closed, !Task.isCancelled, !isCurrentPath(path) else { return }
    sortTask?.cancel()
    pendingEntries = nil
    currentPath = path
    entries = []
    await load()
  }

  // MARK: batch transfer

  func download(_ entries: [SyncEntry], from path: String) async {
    guard !closed, !Task.isCancelled, !entries.isEmpty else { return }
    await runTransfer(.download) { progress in
      let first = try await self.adb.download(entries, from: path, to: self.localDownloadRoot,
                                               serial: self.device.id, progress: progress)
      try Task.checkCancellation()
      if let first { NSWorkspace.shared.activateFileViewerSelecting([first]) }
    }
  }

  func upload(localURLs: [URL], to destination: String? = nil) async {
    let path = destination ?? currentPath
    guard !closed, !Task.isCancelled, !localURLs.isEmpty, transferTask == nil,
          Self.allowsChanges(in: path) else { return }
    await runTransfer(.upload) { progress in
      try await self.adb.upload(localURLs, to: path, serial: self.device.id, progress: progress)
    }
    // Even cancelled or failed batches may have written some files.
    let failure = lastError
    if refreshListings { await refresh(path) }
    if !closed, let failure { lastError = failure }
  }

  private func runTransfer(_ kind: TransferState.Kind,
                           operation: @escaping @MainActor (@escaping FileTransferObserver) async throws -> Void) async {
    guard transferTask == nil else { return }
    lastError = nil
    transfer = TransferState(kind: kind)
    let task = Task {
      // Bound UI work independently of USB throughput. Intermediate samples
      // can be dropped and never outlive the batch that produced them.
      let (updates, sender) = AsyncStream<TransferState>.makeStream(bufferingPolicy: .bufferingNewest(1))
      let observer = Task {
        for await state in updates {
          guard !Task.isCancelled else { break }
          transfer = state
          do { try await Task.sleep(for: .milliseconds(50)) } catch { break }
        }
      }
      defer {
        sender.finish()
        observer.cancel()
        transfer = nil
        transferTask = nil
      }
      do {
        try await operation { sender.yield($0) }
      } catch {
        if !Task.isCancelled { lastError = error.localizedDescription }
      }
    }
    transferTask = task
    await withTaskCancellationHandler {
      await task.value
    } onCancel: {
      task.cancel()
    }
  }

  func cancelTransfer() {
    transferTask?.cancel()
  }

  // MARK: file operations

  /// Mount points are navigable. Deleting or renaming them could affect
  /// the entire storage volume, including files outside the selection.
  static func allowsChanges(in path: String) -> Bool {
    guard path.hasPrefix("/"), !path.hasSuffix("/"),
          path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy({ SyncEntry.validName(String($0)) }) else { return false }
    return !["/storage", "/storage/emulated", "/storage/self", "/mnt", "/mnt/media_rw"].contains(path)
  }

  func makeDirectory(in path: String) async -> SyncEntry? {
    guard !closed, !Task.isCancelled, isCurrentPath(path), Self.allowsChanges(in: path) else { return nil }
    let name = uniqueFolderName()
    do {
      let remote = try ADBClient.childPath(name, in: path)
      try await adb.runFileCommand("mkdir \(ADBClient.shellArgument(remote))", serial: device.id)
      await refresh(path)
      guard isCurrentPath(path) else { return nil }
      return entries.first { $0.name == name && $0.isDirectory }
    } catch {
      lastError = error.localizedDescription
      return nil
    }
  }

  private func uniqueFolderName() -> String {
    let existing = Set(entries.map(\.name))
    let base = "untitled folder"
    var name = base
    var n = 2
    while existing.contains(name) {
      name = "\(base) \(n)"
      n += 1
    }
    return name
  }

  func rename(_ entry: SyncEntry, in path: String, to newName: String) async {
    guard !closed, !Task.isCancelled, Self.allowsChanges(in: path) else { return }
    let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.utf8.elementsEqual(entry.name.utf8) else { return }
    do {
      let source = try ADBClient.childPath(entry.name, in: path)
      let destination = try ADBClient.childPath(trimmed, in: path)
      let dst = ADBClient.shellArgument(destination)
      let command = "[ ! -e \(dst) ] && [ ! -L \(dst) ] && mv \(ADBClient.shellArgument(source)) \(dst)"
      try await adb.runFileCommand(command, serial: device.id)
      await refresh(path)
    } catch {
      lastError = error.localizedDescription
    }
  }

  func delete(_ entries: [SyncEntry], in path: String) async {
    guard !closed, !Task.isCancelled, !entries.isEmpty, Self.allowsChanges(in: path) else { return }
    var failure: String?
    for entry in entries {
      do {
        try Task.checkCancellation()
        let remote = try ADBClient.childPath(entry.name, in: path)
        let command = entry.isDirectory ? "rm -r" : "rm"
        try await adb.runFileCommand("\(command) \(ADBClient.shellArgument(remote))", serial: device.id)
      } catch {
        failure = error.localizedDescription
        if Task.isCancelled { break }
      }
    }
    await refresh(path)
    if let failure { lastError = failure }
  }

  // MARK: install (APK / XAPK)

  /// Installs an APK (or XAPK split bundle) onto the connected device via
  /// `adb install`. UI state transitions through `installState`; the toast
  /// auto-dismisses ~3s after a terminal state.
  func installAPK(_ localURL: URL) async {
    guard !closed, !Task.isCancelled else { return }
    let id = UUID()
    installID = id
    let filename = localURL.lastPathComponent
    installState = InstallState(filename: filename, phase: .installing)

    let phase: InstallState.Phase
    do {
      let pkg = try await ResourceLocator.installer.install(localURL: localURL, serial: device.id, replace: true)
      phase = .succeeded(packageName: pkg)
    } catch let err as ADBInstaller.InstallError {
      phase = .failed(message: humanInstallError(err))
    } catch {
      phase = .failed(message: error.localizedDescription)
    }

    guard installID == id, !Task.isCancelled else { return }
    installState = InstallState(filename: filename, phase: phase)
    Task { [weak self] in
      try? await Task.sleep(for: .seconds(3))
      guard let self, self.installID == id else { return }
      self.installState = nil
    }
  }

  private func humanInstallError(_ err: ADBInstaller.InstallError) -> String {
    switch err {
    case .adbMissing:                 return String(localized: "Bundled adb is missing — reinstall \(AppInfo.name).")
    case .unsupportedFileType(let s): return "Unsupported file type: .\(s)"
    case .alreadyInstalled:           return "App already installed"
    case .versionDowngrade:           return "Newer version already on device"
    case .incompatible(let code):     return "Install rejected: \(code)"
    case .adbStderr(let s):           return s.isEmpty ? "adb error" : s
    }
  }
}
