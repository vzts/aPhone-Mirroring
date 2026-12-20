import Foundation

/// Scoped to full mirrors. Android still handles typing with its selected IME.
@MainActor
public final class PhoneKeyboard {
  private static let key = "secure show_ime_with_hard_keyboard"
  private var adb: ADBClient?
  private enum AutomaticInput {
    case waitingForTouch(Task<Void, Never>)
    case phone
  }
  private var automatic: [String: AutomaticInput] = [:]
  private var activePhoneIDs: [String: String] = [:]
  private var verifiedHidden = Set<String>()
  private var sessions: [String: MacInputSession] = [:]
  private var lastClick: [String: ContinuousClock.Instant] = [:]
  public var onInputChanged: ((String, MacInputSession?) -> Void)?
  /// The phone behind a serial. A wireless serial changes with every
  /// connection, so a value saved under it would be lost after a drop and the
  /// next mirror would save our own setting as the phone's original.
  public var phoneID: ((String) -> String?)?
  private let defaults: UserDefaults
  private let shell: @MainActor (String, String) async throws -> String
  private var pending: [String: (id: UUID, task: Task<Bool, Never>)] = [:]

  public convenience init(adb: ADBClient, defaults: UserDefaults = .standard) {
    self.init(defaults: defaults) { command, serial in
      try await adb.shell(command, serial: serial)
    }
    self.adb = adb
  }

  init(defaults: UserDefaults, shell: @escaping @MainActor (String, String) async throws -> String) {
    self.defaults = defaults
    self.shell = shell
  }

  public var hasPendingChanges: Bool { !pending.isEmpty }

  /// An interrupted close may need to finish over a new connection.
  public func hasSavedSettings(serial: String) -> Bool {
    ["mirror.originalIME.", "mirror.originalShowIME."].contains { prefix in
      saved(keys(prefix, serial: serial)) != nil
    }
  }

  /// A stream restart (e.g. rotation or an encoder retry) is not Mac input.
  public func prepareMirror(showKeyboard: Bool, serial: String) async -> Bool {
    if !showKeyboard, case .phone = automatic[serial] {
      return await enqueue(true, serial: serial).value
    }
    return await setVisible(showKeyboard, serial: serial).value
  }

  /// An explicit preference or close supersedes any temporary phone override.
  @discardableResult
  public func setVisible(_ visible: Bool?, serial: String) -> Task<Bool, Never> {
    lastClick[serial] = nil
    if case .waitingForTouch(let task) = automatic.removeValue(forKey: serial) { task.cancel() }
    if visible == false {
      let task = Task { [weak self, adb] in
        guard let adb, await adb.waitForPhoneTouch(serial: serial), !Task.isCancelled else { return }
        self?.phoneTouched(serial: serial)
      }
      automatic[serial] = .waitingForTouch(task)
    }
    return enqueue(visible, serial: serial)
  }

  func phoneTouched(serial: String) {
    guard case .waitingForTouch(let task) = automatic[serial] else { return }
    task.cancel()
    automatic[serial] = .phone
    enqueue(true, serial: serial, onTouch: true)
  }

  /// The first click after a pause may precede the old IME's socket EOF.
  /// A nil automatic state means explicit Show or a closed mirror.
  @discardableResult
  public func macInteraction(serial: String, click: Bool = false) -> Task<Bool, Never>? {
    switch automatic[serial] {
    case nil: return nil
    case .phone: return setVisible(false, serial: serial)
    case .waitingForTouch:
      if let change = pending[serial] { return change.task }
      if !verifiedHidden.contains(serial) { return enqueue(false, serial: serial) }
      guard click, sessions[serial] != nil else { return nil }
      let now = ContinuousClock.now
      let previous = lastClick.updateValue(now, forKey: serial)
      if let previous, now - previous < .seconds(1) { return nil }
      return enqueue(false, serial: serial, checkInput: true)
    }
  }

  /// Serialize reads and writes per device, including restoration on close.
  /// Enqueue synchronously so a subsequent toggle or quit cannot overtake us.
  @discardableResult
  private func enqueue(_ visible: Bool?, serial: String, onTouch: Bool = false,
                       checkInput: Bool = false) -> Task<Bool, Never> {
    // The monitor may have removed the serial by the time a queued close
    // runs. Keep the identity captured while this mirror was connected.
    if activePhoneIDs[serial] == nil, let id = phoneID?(serial), !id.isEmpty {
      activePhoneIDs[serial] = id
    }
    let previous = pending[serial]?.task
    let id = UUID()
    let task = Task {
      _ = await previous?.value
      defer {
        if pending[serial]?.id == id {
          pending[serial] = nil
          if visible == nil { activePhoneIDs[serial] = nil }
        }
      }
      if let expected = activePhoneIDs[serial], let current = phoneID?(serial), expected != current {
        sessions.removeValue(forKey: serial)?.stop()
        verifiedHidden.remove(serial)
        return false
      }
      if checkInput, sessions[serial] != nil {
        // Android may keep the old service alive after selecting another IME.
        // Never tear down a working session on a failed or malformed read.
        guard let current = try? await shell(MacInputSession.current, serial)
          .trimmingCharacters(in: .whitespacesAndNewlines),
          MacInputSession.validIME(current), pending[serial]?.id == id else { return true }
        await stopInput(serial: serial)
      }
      if visible == nil { await stopInput(serial: serial) }
      // Keep the fallback IME hidden even if Mac Input disconnects. On
      // physical touch enable it *before* switching back, so it sees the tap.
      let wasHidden = verifiedHidden.remove(serial) != nil
      let success = (try? await apply(visible, serial: serial, wasHidden: onTouch && wasHidden)) == true
      if visible == false {
        if success { verifiedHidden.insert(serial) }
        if pending[serial]?.id == id { await startInput(serial: serial) }
      } else if visible == true {
        await stopInput(serial: serial)
      }
      return success
    }
    pending[serial] = (id, task)
    return task
  }

  public func drain() async {
    while let task = pending.values.first?.task { _ = await task.value }
  }

  /// Where to save a phone's original value, then older keys to read it back
  /// from: values saved before the phone's ID was known went under the serial.
  private func keys(_ prefix: String, serial: String) -> [String] {
    let legacy = prefix + serial
    guard let id = activePhoneIDs[serial] ?? phoneID?(serial), !id.isEmpty, id != serial else { return [legacy] }
    // Another phone can inherit a wireless IP and port.
    return serial.contains(":") ? [prefix + id] : [prefix + id, legacy]
  }

  private func saved(_ keys: [String]) -> String? {
    keys.lazy.compactMap { self.defaults.string(forKey: $0) }.first
  }

  private func startInput(serial: String) async {
    if let existing = sessions[serial], existing.connected {
      onInputChanged?(serial, existing)
      return
    }
    guard let adb, await MacInputSession.installed(adb: adb, serial: serial) else { return }
    let keys = keys("mirror.originalIME.", serial: serial)
    if saved(keys) != nil { await stopInput(serial: serial) }
    guard let original = try? await shell(MacInputSession.current, serial).trimmingCharacters(in: .whitespacesAndNewlines),
          MacInputSession.validIME(original) else { return }
    defaults.set(original, forKey: keys[0])
    guard let input = try? await MacInputSession.connect(adb: adb, serial: serial, previous: original) else {
      await stopInput(serial: serial)
      return
    }
    sessions[serial] = input
    input.onDisconnect = { [weak self, weak input] in
      guard let self, self.sessions[serial] === input else { return }
      self.sessions[serial] = nil
      // Revalidate and reconnect on the next Mac interaction, never in a
      // loop and never while the user is typing directly on the phone.
      self.verifiedHidden.remove(serial)
      self.onInputChanged?(serial, nil)
    }
    onInputChanged?(serial, input)
  }

  private func stopInput(serial: String) async {
    let keys = keys("mirror.originalIME.", serial: serial)
    if let session = sessions.removeValue(forKey: serial) {
      session.stop()
      onInputChanged?(serial, nil)
    }
    guard let original = saved(keys), MacInputSession.validIME(original) else { return }
    // Respect a keyboard the user selected manually. The service also
    // switches itself back on EOF or a missed heartbeat.
    let ime = MacInputSession.component
    let cmd = "if [ \"$(\(MacInputSession.current))\" = '\(ime)' ]; then ime set '\(original)' >/dev/null; fi; \(MacInputSession.current)"
    guard let selected = try? await shell(cmd, serial).trimmingCharacters(in: .whitespacesAndNewlines),
          MacInputSession.validIME(selected) else { return }
    _ = try? await shell("ime disable \(ime)", serial)
    keys.forEach(defaults.removeObject)
  }

  private func apply(_ visible: Bool?, serial: String, wasHidden: Bool) async throws -> Bool {
    let keys = keys("mirror.originalShowIME.", serial: serial)
    let original = saved(keys)
    let get = "settings get \(Self.key)"
    let target: String
    if let visible {
      target = visible ? "1" : "0"
      // Start the write on touch-down, before the editor requests the IME on
      // touch-up. We already verified zero when we hid the keyboard.
      let current = wasHidden ? "0"
        : try await shell(get, serial).trimmingCharacters(in: .whitespacesAndNewlines)
      guard ["0", "1", "null"].contains(current) else { return false }
      if current == target { return true }
      // Preserve the first value through toggles, reconnects and encoder retries.
      if original == nil { defaults.set(current, forKey: keys[0]) }
    } else {
      guard let original else { return true }
      guard ["0", "1", "null"].contains(original) else { return false }
      target = original
    }
    let write = target == "null" ? "settings delete \(Self.key)" : "settings put \(Self.key) \(target)"
    // The legacy ADB shell returns text even on failure. Verify the actual value.
    let actual = try await shell("\(write) >/dev/null && \(get)", serial)
    guard actual.trimmingCharacters(in: .whitespacesAndNewlines) == target else { return false }
    if visible == nil { keys.forEach(defaults.removeObject) }
    return true
  }
}
