import SwiftUI
import AppKit
import UniformTypeIdentifiers
import ADBKit
import SharedModels

/// Free-standing files browser window. One per device.
@MainActor
final class FilesWindowController: NSWindowController, NSWindowDelegate {
  let viewModel: FilesViewModel
  var onClose: (() -> Void)?

  init(device: Device, phoneID: String?) {
    let vm = FilesViewModel(device: device, phoneID: phoneID)
    self.viewModel = vm
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered,
      defer: false
    )
    let title = device.displayName
    window.title = String(localized: "Files — \(title)")
    window.titlebarAppearsTransparent = true
    window.toolbarStyle = .unified
    window.contentView = NSHostingView(rootView: FilesView(viewModel: vm))
    window.center()
    super.init(window: window)
    window.delegate = self
  }

  func windowWillClose(_ notification: Notification) {
    viewModel.close()
    onClose?()
    onClose = nil
  }

  required init?(coder: NSCoder) { fatalError() }
}

// MARK: SwiftUI

struct FilesView: View {
  @ObservedObject var viewModel: FilesViewModel

  /// Finder-style: the window is titled after the folder you're in.
  private var folderTitle: String {
    let path = viewModel.currentPath
    if path == "/sdcard" || path == "/sdcard/" { return String(localized: "Internal Storage") }
    return path.split(separator: "/").last.map(String.init) ?? viewModel.device.displayName
  }
  @State private var selection: Set<SyncEntry.ID> = []
  @State private var selectedShortcut: String? = "/sdcard"
  @State private var renameTarget: SyncEntry?
  @State private var pendingDelete: (path: String, entries: [SyncEntry])?

  private var canChange: Bool {
    !viewModel.isBusy && FilesViewModel.allowsChanges(in: viewModel.currentPath)
  }

  var body: some View {
    NavigationSplitView(columnVisibility: .constant(.all)) {
      sidebar
        .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 260)
    } detail: {
      detail
        .overlay(alignment: .top) {
          installBanner
            .padding(.top, 12)
            .allowsHitTesting(false)
            .animation(.easeInOut(duration: 0.2), value: viewModel.installState)
        }
    }
    .navigationTitle(folderTitle)
    .task { await viewModel.load() }
    .onChange(of: Array(viewModel.currentPath.utf8)) {
      selection.removeAll()
      selectedShortcut = FilesViewModel.shortcuts.first(where: { viewModel.isCurrentPath($0.path) })?.path
    }
    .onChange(of: viewModel.entries) { _, entries in
      if !selection.isEmpty { selection.formIntersection(entries.lazy.map(\.id)) }
    }
    .onDrop(of: [.fileURL], isTargeted: nil) { providers in
      handleDrop(providers: providers)
    }
    .confirmationDialog("Permanently delete the selected items from your phone?", isPresented: Binding(
      get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }
    ), titleVisibility: .visible, presenting: pendingDelete) { target in
      Button("Delete", role: .destructive) {
        viewModel.perform { _ in await viewModel.delete(target.entries, in: target.path) }
      }
      Button("Cancel", role: .cancel) {}
    } message: { target in
      Text(verbatim: target.entries.prefix(5).map(\.name).joined(separator: "\n") +
        (target.entries.count > 5 ? "\n…" : ""))
    }
    .sheet(item: $renameTarget) { entry in
      let path = viewModel.currentPath
      RenameSheet(
        initial: entry.name,
        isDirectory: entry.isDirectory,
        onCommit: { newName in
          viewModel.perform { _ in await viewModel.rename(entry, in: path, to: newName) }
          renameTarget = nil
        },
        onCancel: {
          renameTarget = nil
        }
      )
    }
  }

  // MARK: install banner

  @ViewBuilder
  private var installBanner: some View {
    if let state = viewModel.installState {
      HStack(spacing: 8) {
        switch state.phase {
        case .installing:
          ProgressView().controlSize(.small)
          Text(String(localized: "Installing \(state.filename)…"))
        case .succeeded(let pkg):
          Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
          Text(String(localized: "Installed \(pkg ?? state.filename)"))
        case .failed(let message):
          Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
          Text(String(localized: "Install failed: \(message)"))
            .lineLimit(2)
            .truncationMode(.middle)
        }
      }
      .font(.callout)
      .padding(.horizontal, 14)
      .padding(.vertical, 8)
      .background(
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .fill(.regularMaterial)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .strokeBorder(borderColor(for: state.phase), lineWidth: 1)
      )
      .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
      .transition(.move(edge: .top).combined(with: .opacity))
    }
  }

  private func borderColor(for phase: FilesViewModel.InstallState.Phase) -> Color {
    switch phase {
    case .installing:  return .secondary.opacity(0.3)
    case .succeeded:   return .green.opacity(0.6)
    case .failed:      return .red.opacity(0.6)
    }
  }

  // MARK: sidebar

  private var sidebar: some View {
    List(selection: $selectedShortcut) {
      Section("Device") {
        HStack(spacing: 8) {
          Image(systemName: "iphone.gen3")
            .font(.title3)
            .foregroundStyle(.tint)
          VStack(alignment: .leading, spacing: 1) {
            Text(viewModel.device.displayName)
              .font(.callout.weight(.medium))
              .lineLimit(1)
            Text(verbatim: "\(viewModel.device.transport == .usb ? "USB" : "Wi-Fi") · \(androidVersionName(sdk: viewModel.device.androidSDK))")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }
        .padding(.vertical, 4)
      }
      Section("Favorites") {
        ForEach(FilesViewModel.shortcuts) { sc in
          Label(LocalizedStringKey(sc.name), systemImage: sc.systemImage)
            .tag(sc.path)
        }
      }
    }
    .listStyle(.sidebar)
    .onChange(of: selectedShortcut) { _, new in
      guard let new, !viewModel.isCurrentPath(new) else { return }
      Task { await viewModel.go(to: new) }
    }
  }

  // MARK: detail

  private var detail: some View {
    VStack(spacing: 0) {
      pathBar
      Divider().opacity(0.3)
      table
      Divider().opacity(0.3)
      statusBar
    }
    .background(.background)
    .toolbar {
      ToolbarItemGroup(placement: .navigation) {
        Button { Task { await viewModel.goUp() } } label: {
          Image(systemName: "chevron.up")
        }
        .disabled(viewModel.currentPath == "/" || viewModel.isLoading)
        .help("Up one directory")
      }
      ToolbarItem(placement: .primaryAction) {
        Button { Task { await viewModel.load() } } label: {
          Image(systemName: "arrow.clockwise")
        }
        .disabled(viewModel.isLoading)
        .help("Reload")
      }
      ToolbarItem(placement: .primaryAction) {
        Button {
          viewModel.perform { path in
            renameTarget = await viewModel.makeDirectory(in: path)
          }
        } label: {
          Label("New Folder", systemImage: "folder.badge.plus")
        }
        .disabled(viewModel.isLoading || !canChange)
        .help("New Folder")
      }
      ToolbarItem(placement: .primaryAction) {
        Button {
          let panel = NSOpenPanel()
          panel.canChooseFiles = true
          panel.canChooseDirectories = true
          panel.allowsMultipleSelection = true
          guard panel.runModal() == .OK else { return }
          let urls = panel.urls
          viewModel.perform { path in await viewModel.upload(localURLs: urls, to: path) }
        } label: {
          Label("Upload", systemImage: "arrow.up.circle")
        }
        .disabled(viewModel.isLoading || !canChange)
      }
      ToolbarItem(placement: .primaryAction) {
        Button {
          let chosen = viewModel.entries.filter { selection.contains($0.id) }
          viewModel.perform { path in await viewModel.download(chosen, from: path) }
        } label: {
          Label("Download", systemImage: "arrow.down.circle")
        }
        .disabled(selection.isEmpty || viewModel.isBusy)
      }
    }
  }

  // MARK: path bar

  private var pathBar: some View {
    HStack(spacing: 4) {
      Button { Task { await viewModel.go(to: "/") } } label: {
        Image(systemName: "macwindow")
          .font(.callout)
      }
      .buttonStyle(.plain)
      .foregroundStyle(.secondary)
      .help("Root")

      ForEach(Array(viewModel.pathComponents.enumerated()), id: \.offset) { index, comp in
        Image(systemName: "chevron.right")
          .font(.caption2.weight(.semibold))
          .foregroundStyle(.tertiary)
        Button(comp) {
          let path = "/" + viewModel.pathComponents.prefix(index + 1).joined(separator: "/")
          Task { await viewModel.go(to: path) }
        }
        .buttonStyle(.plain)
        .fontWeight(index == viewModel.pathComponents.count - 1 ? .semibold : .regular)
        .foregroundStyle(
          index == viewModel.pathComponents.count - 1 ? Color.primary : Color.secondary
        )
      }
      Spacer()
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 10)
    .font(.callout)
  }

  // MARK: table

  private var table: some View {
    ZStack {
      Table(viewModel.entries, selection: $selection, sortOrder: $viewModel.sortOrder) {
        TableColumn("Name", value: \.name) { entry in
          HStack(spacing: 10) {
            FileIcon(entry: entry).frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 1) {
              Text(entry.name)
                .lineLimit(1)
                .truncationMode(.middle)
              if !entry.isDirectory {
                Text(formatBytes(entry.size))
                  .font(.caption.monospacedDigit())
                  .foregroundStyle(.secondary)
              }
            }
          }
          .padding(.vertical, 4)
        }

        TableColumn("Size", value: \.size) { entry in
          Text(entry.isDirectory ? "—" : formatBytes(entry.size))
            .font(.callout.monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .width(min: 80, ideal: 100)

        TableColumn("Modified", value: \.mtime) { entry in
          Text(Date(timeIntervalSince1970: TimeInterval(entry.mtime))
                .formatted(.relative(presentation: .named)))
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        .width(min: 120, ideal: 160)
      }
      .contextMenu(forSelectionType: SyncEntry.ID.self) { items in
        if items.count == 1, let id = items.first,
           let entry = viewModel.entries.first(where: { $0.id == id }) {
          Button("Rename…") {
            renameTarget = entry
          }
          .disabled(!canChange)
          Divider()
        }
        Button("Download") {
          let chosen = viewModel.entries.filter { items.contains($0.id) }
          viewModel.perform { path in await viewModel.download(chosen, from: path) }
        }
        .disabled(viewModel.isBusy)
        Divider()
        Button("Delete", role: .destructive) {
          let chosen = viewModel.entries.filter { items.contains($0.id) }
          if !chosen.isEmpty { pendingDelete = (viewModel.currentPath, chosen) }
        }
        .disabled(!canChange || items.isEmpty)
      } primaryAction: { items in
        guard let id = items.first,
              let entry = viewModel.entries.first(where: { $0.id == id }) else { return }
        if entry.isDirectory { Task { await viewModel.enter(entry) } }
        else { viewModel.perform { path in await viewModel.download([entry], from: path) } }
      }

      if viewModel.isLoading {
        VStack(spacing: 8) {
          ProgressView().controlSize(.regular)
          Text("Loading…").font(.callout).foregroundStyle(.secondary)
        }
      } else if viewModel.entries.isEmpty {
        ContentUnavailableView(
          "Empty Folder",
          systemImage: "tray",
          description: Text("Drag files here to upload, or pick a different folder.")
        )
      }
    }
  }

  // MARK: status / transfer panel

  @ViewBuilder
  private var statusBar: some View {
    if let xfer = viewModel.transfer {
      TransferPanel(xfer: xfer, cancel: { viewModel.cancelTransfer() })
    } else {
      idleStatusBar
    }
  }

  private var idleStatusBar: some View {
    HStack(spacing: 10) {
      Group {
        if let err = viewModel.lastError {
          Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(.orange)
          Text(err).foregroundStyle(.secondary).lineLimit(1)
        } else {
          if viewModel.entries.count == 1 {
            Text("1 item")
              .foregroundStyle(.secondary)
          } else {
            Text(LocalizedStringKey("\(viewModel.entries.count) items"))
              .foregroundStyle(.secondary)
          }
          if !selection.isEmpty {
            Text("·").foregroundStyle(.tertiary)
            Text(LocalizedStringKey("\(selection.count) selected")).foregroundStyle(.secondary)
          }
        }
      }
      .font(.callout)

      Spacer()

      Text(viewModel.currentPath)
        .font(.caption.monospaced())
        .foregroundStyle(.tertiary)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(.background.secondary, in: Capsule())
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 8)
    .background(.background)
  }

  // MARK: drop handling

  private func handleDrop(providers: [NSItemProvider]) -> Bool {
    guard canChange else { return false }
    let providers = providers.filter { $0.canLoadObject(ofClass: URL.self) }
    guard !providers.isEmpty else { return false }
    return viewModel.perform { destination in
      let drop = await MirrorDrop.load(providers)
      for app in drop.apps {
        guard !Task.isCancelled else { return }
        await viewModel.installAPK(app)
      }
      await viewModel.upload(localURLs: drop.files, to: destination)
    }
  }

  // MARK: format helpers

  private func formatBytes(_ bytes: UInt32) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
  }
}

// MARK: progress panel

private struct TransferPanel: View {
  let xfer: FilesViewModel.TransferState
  let cancel: () -> Void

  private var verb: String {
    xfer.kind == .download
      ? String(localized: "Downloading")
      : String(localized: "Uploading")
  }
  private var icon: String { xfer.kind == .download ? "arrow.down.circle.fill" : "arrow.up.circle.fill" }

  var body: some View {
    HStack(spacing: 12) {
      Image(systemName: icon)
        .font(.title3)
        .foregroundStyle(.tint)

      VStack(alignment: .leading, spacing: 4) {
        HStack {
          Text(verb).font(.callout.weight(.medium))
          if !xfer.currentName.isEmpty {
            Text(xfer.currentName)
              .font(.callout)
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.middle)
          }
          Spacer()
          if xfer.fileCount > 0 {
            Text(LocalizedStringKey("\(xfer.currentIndex + 1) of \(xfer.fileCount)"))
              .font(.caption.monospacedDigit())
              .foregroundStyle(.secondary)
          }
        }
        ProgressView(value: xfer.batchFraction)
          .progressViewStyle(.linear)
        HStack {
          if xfer.currentTotal > 0 {
            Text(format(bytes: xfer.currentBytes)) +
            Text(" / ") +
            Text(format(bytes: xfer.currentTotal))
          }
          Spacer()
          Text("\(Int(xfer.batchFraction * 100))%")
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.tertiary)
      }

      Button("Cancel", action: cancel)
        .controlSize(.small)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 10)
    .background(.background.secondary)
  }

  private func format(bytes: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
  }
}

// MARK: per-row icon

/// Uses NSWorkspace.icon to fetch the same icon Finder shows for a file type,
/// rather than a flat SF Symbol. Folders fall back to the system folder icon.
private struct FileIcon: View {
  let entry: SyncEntry

  var body: some View {
    Image(nsImage: NSWorkspace.shared.icon(for: type)).resizable()
  }

  private var type: UTType {
    if entry.isDirectory { return .folder }
    if entry.isSymlink { return .symbolicLink }
    return UTType(filenameExtension: (entry.name as NSString).pathExtension) ?? .data
  }
}

// MARK: rename sheet

private struct RenameSheet: View {
  let initial: String
  let isDirectory: Bool
  let onCommit: (String) -> Void
  let onCancel: () -> Void

  @State private var name: String
  @FocusState private var focused: Bool

  init(initial: String, isDirectory: Bool, onCommit: @escaping (String) -> Void, onCancel: @escaping () -> Void) {
    self.initial = initial
    self.isDirectory = isDirectory
    self.onCommit = onCommit
    self.onCancel = onCancel
    self._name = State(initialValue: initial)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 10) {
        Image(systemName: isDirectory ? "folder.fill" : "doc.fill")
          .foregroundStyle(.tint)
          .font(.title2)
        Text(isDirectory ? "Rename Folder" : "Rename File")
          .font(.headline)
      }
      TextField("New name", text: $name)
        .textFieldStyle(.roundedBorder)
        .focused($focused)
        .onSubmit { submit() }
      HStack {
        Spacer()
        Button("Cancel") { onCancel() }
          .keyboardShortcut(.cancelAction)
        Button("Rename") { submit() }
          .keyboardShortcut(.defaultAction)
          .disabled(disabledByContent)
      }
    }
    .padding(20)
    .frame(width: 360)
    .task { focused = true }
  }

  private var disabledByContent: Bool {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.utf8.elementsEqual(initial.utf8) || !SyncEntry.validName(trimmed)
  }

  private func submit() {
    guard !disabledByContent else { return }
    onCommit(name.trimmingCharacters(in: .whitespacesAndNewlines))
  }
}
