import AppKit
import ScrcpyClient

/// Keep draining control replies even when sharing is disabled. Only observe
/// the Mac pasteboard while sharing is active.
@MainActor
final class ClipboardBridge {
  // Desktop windows send explicit pastes via MirrorEventView. Only the
  // main mirror needs to watch for local copies in the background.
  private let writer: ControlSocketWriter?
  // Every window shares the same Mac pasteboard. Suppress phone writes
  // across bridges too, so a copy is never relayed to another phone.
  private static var lastPhoneCopy: (board: NSPasteboard.Name, change: Int)?
  private let reader: DeviceMessageReader
  private let pasteboard: NSPasteboard
  private var pollTimer: Timer?
  private var lastChange = 0
  private var deviceListener: Task<Void, Never>?

  var enabled = true {
    didSet {
      if enabled != oldValue { updatePolling() }
    }
  }

  init(writer: ControlSocketWriter? = nil, reader: DeviceMessageReader, pasteboard: NSPasteboard = .general) {
    self.writer = writer
    self.reader = reader
    self.pasteboard = pasteboard
  }

  func start() {
    guard deviceListener == nil else { return }
    deviceListener = Task { [weak self, reader] in
      for await message in reader.messages() {
        guard !Task.isCancelled, let self else { return }
        if case .clipboard(let text) = message { self.receive(text) }
      }
      if !Task.isCancelled { self?.stop() }
    }
    updatePolling()
  }

  func stop() {
    deviceListener?.cancel()
    deviceListener = nil
    updatePolling()
  }

  private func updatePolling() {
    pollTimer?.invalidate()
    pollTimer = nil
    guard enabled, writer != nil, deviceListener != nil else { return }
    // A value copied before opt-in must stay on the Mac.
    lastChange = pasteboard.changeCount
    pollTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.poll() }
    }
  }

  func poll() {
    guard enabled, let writer, deviceListener != nil else { return }
    let change = pasteboard.changeCount
    guard change != lastChange else { return }
    lastChange = change
    if let copy = Self.lastPhoneCopy, copy.board == pasteboard.name, copy.change == change { return }
    guard let text = pasteboard.string(forType: .string), !text.isEmpty else { return }
    // Sequence zero requests no acknowledgement. The change count already
    // distinguishes a local copy from the write made by receive().
    writer.enqueue(.setClipboard(text: text))
  }

  private func receive(_ text: String) {
    guard enabled, pasteboard.string(forType: .string) != text else { return }
    pasteboard.clearContents()
    pasteboard.setString(text, forType: .string)
    lastChange = pasteboard.changeCount
    Self.lastPhoneCopy = (pasteboard.name, lastChange)
  }
}
