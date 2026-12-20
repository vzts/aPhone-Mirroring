import AppKit
import ADBKit
import Carbon.HIToolbox
import ScrcpyClient
import MirrorEngine

/// Hold the first tap and following controls in order while Android switches
/// keyboards. Each binding owns its queue so a reconnect cannot replay input.
@MainActor
final class MirrorControlQueue {
  private let send: (ControlMessage) -> Void
  private var buffered: [ControlMessage] = []
  private var deadline: Task<Void, Never>?
  private var waiter: Task<Void, Never>?

  init(send: @escaping (ControlMessage) -> Void) { self.send = send }

  func enqueue(_ message: ControlMessage) {
    if waiter == nil { send(message) }
    else { buffered.append(message) }
  }

  func waitForKeyboard(_ change: Task<Bool, Never>) {
    guard waiter == nil else { return }
    // A slow or offline ADB service must not freeze the control channel.
    deadline = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
      self?.flush()
    }
    waiter = Task { [weak self] in
      _ = await change.value
      if !Task.isCancelled { self?.flush() }
    }
  }

  private func flush() {
    deadline?.cancel()
    deadline = nil
    waiter?.cancel()
    waiter = nil
    buffered.forEach(send)
    buffered.removeAll()
  }
}

final class MirrorEventView: NSView, @preconcurrency NSTextInputClient {
  private var controls: MirrorControlQueue?
  private var controlSink: ((ControlMessage) -> Void)?
  private var keyboardTask: Task<Void, Never>?

  /// A keyboard belongs to exactly one control socket. Never create it on a
  /// stale channel if the window closes or reconnects during the startup delay.
  func bindControl(_ writer: ControlSocketWriter?) {
    clearMirrorCursor()
    discardInjectedText()
    cancelInput()
    keyboardTask?.cancel()
    keyboardTask = nil
    uhidKeyboard?.destroy()
    uhidKeyboard = nil
    controls = writer.map { MirrorControlQueue(send: $0.enqueue) }
    controlSink = controls?.enqueue
    supportsPhoneCursor = !desktop && writer?.supportsPhoneCursor == true
    guard let controls else { return }
    keyboardTask = Task { [weak self, weak controls] in
      do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
      guard let self, let controls else { return }
      let keyboard = UHIDKeyboardManager(sink: controls.enqueue)
      self.uhidKeyboard = keyboard
      keyboard.create()
    }
  }
  /// Only a full phone mirror participates. A Fusion window handles clicks normally.
  var onMacInteraction: ((_ click: Bool) -> Task<Bool, Never>?)?

  private func beginMacInput(click: Bool) {
    if let change = onMacInteraction?(click) { controls?.waitForKeyboard(change) }
  }
  var wakeIfSleeping: (() -> Bool)?
  var deviceDimensions: CGSize = .zero {
    willSet {
      if newValue != deviceDimensions { cancelPointer() }
    }
    didSet {
      guard oldValue != deviceDimensions else { return }
      clearMirrorCursor()
      pointer = MirrorPointerInput(size: deviceDimensions, desktop: desktop)
    }
  }
  private var uhidKeyboard: UHIDKeyboardManager? { didSet { followMacLanguage() } }
  /// The phone's keyboard language, shared with its other windows.
  var keyboardLanguage = PhoneKeyboardLanguage() { didSet { followMacLanguage() } }

  /// A window typing as a hardware keyboard keeps the phone's language in
  /// step with the Mac's input source, starting from the current one.
  private func followMacLanguage() {
    if uhidKeyboard != nil, keyboardLanguage.relay == nil {
      keyboardLanguage.relay = KeyboardLanguageRelay(language: Self.macLanguage)
    }
  }
  var macInput: MacInputSession? {
    willSet {
      guard macInput !== newValue else { return }
      finishComposition()
      macInput?.onEditorChanged = nil
      keyboardLanguage.relay = KeyboardLanguageRelay(language: Self.macLanguage)
    }
    didSet {
      macInput?.onEditorChanged = { [weak self] in self?.discardComposition() }
    }
  }
  private var korean = TwoSetKorean()
  private static var usesTwoSetKorean: Bool {
    guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
          let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return false }
    return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String == "com.apple.inputmethod.Korean.2SetKorean"
  }

  private var resettingComposition = false
  private var wakeKeys = Set<UInt16>()
  private var forwardedKeys: [UInt16: Int32] = [:]
  private static let sourceChanged = Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String)
  private static var macLanguage: String? {
    guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
          let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceLanguages) else { return nil }
    return (Unmanaged<CFArray>.fromOpaque(raw).takeUnretainedValue() as? [String])?.first
  }

  @objc private func inputSourceChanged(_ notification: Notification) {
    if macInput != nil { finishComposition() }
    else { forwardLanguageChange() }
  }

  private func forwardLanguageChange() {
    guard macInput == nil, uhidKeyboard != nil, window?.isKeyWindow == true, window?.firstResponder === self,
          let controlSink else { return }
    let messages = keyboardLanguage.relay?.update(language: Self.macLanguage) ?? []
    messages.forEach(controlSink)
  }

  func switchPhoneLanguage() {
    flushInjectedText()
    if macInput != nil {
      guard let context = inputContext, let sources = context.keyboardInputSources,
            !sources.isEmpty, let selected = context.selectedKeyboardInputSource,
            let i = sources.firstIndex(of: selected) else { return }
      context.selectedKeyboardInputSource = sources[(i + 1) % sources.count]
      return
    }
    guard let controlSink else { return }
    // Manual correction establishes a new baseline even if the Mac input
    // source changed while another window was active.
    keyboardLanguage.relay = KeyboardLanguageRelay(language: Self.macLanguage)
    KeyboardLanguageRelay.switchKey.forEach(controlSink)
  }

  private var markedText = ""
  private var selection = NSRange()
  func selectedRange() -> NSRange { selection }
  func markedRange() -> NSRange {
    NSRange(location: markedText.isEmpty ? NSNotFound : 0, length: markedText.utf16.count)
  }
  func hasMarkedText() -> Bool { !markedText.isEmpty }
  func attributedSubstring(forProposedRange r: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
    guard let range = Range(r, in: markedText) else { return nil }
    actualRange?.pointee = r
    return NSAttributedString(string: String(markedText[range]))
  }
  func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
  func firstRect(forCharacterRange r: NSRange, actualRange: NSRangePointer?) -> NSRect {
    window?.convertToScreen(convert(.zero as NSRect, to: nil)) ?? .zero
  }
  func characterIndex(for p: NSPoint) -> Int { NSNotFound }

  private func clearMark() {
    markedText = ""
    selection = NSRange()
  }

  private func sendCommittedText(_ text: String) {
    guard !text.isEmpty else { return }
    // Physical keys already travel via UHID. An IME commit can contain
    // capitals, symbols or whole syllables with no single HID equivalent.
    if text.utf8.count <= 300, text.utf8.allSatisfy({ (32...126).contains($0) }) {
      controlSink?(.text(text))
    } else {
      controlSink?(.setClipboard(text: text, paste: true))
    }
  }

  // Automation often sends one event per character. Separate clipboard
  // writes can replace each other before Android processes the paste key.
  private var injectedText = ""
  private var pasteTask: Task<Void, Never>?
  private var injectedKeys: [UInt16: Int64] = [:]

  private func acceptInjectedText(_ text: String) {
    if injectedText.isEmpty { finishComposition() }
    // Keep each burst inside the companion frame or scrcpy clipboard limit.
    let limit = macInput?.editing == true ? 16_384 : 262_130
    if injectedText.utf8.count + text.utf8.count > limit { flushInjectedText() }
    injectedText += text
    pasteTask?.cancel()
    pasteTask = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(35)) } catch { return }
      self?.flushInjectedText()
    }
  }

  private func discardInjectedText() {
    pasteTask?.cancel()
    pasteTask = nil
    injectedText = ""
  }

  private func flushInjectedText() {
    guard !injectedText.isEmpty else { return }
    if let macInput, macInput.editing {
      macInput.send(.commit, injectedText)
    } else {
      // Even ASCII INJECT_TEXT becomes keys interpreted by the phone's IME.
      controlSink?(.setClipboard(text: injectedText, paste: true))
    }
    discardInjectedText()
  }

  func insertText(_ string: Any, replacementRange: NSRange) {
    guard !resettingComposition,
          let text = (string as? NSAttributedString)?.string ?? string as? String else { return }
    if let macInput, macInput.editing {
      if !text.isEmpty || hasMarkedText() { macInput.send(.commit, text) }
    } else {
      sendCommittedText(text)
    }
    clearMark()
  }

  func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
    guard !resettingComposition,
          let text = (string as? NSAttributedString)?.string ?? string as? String else { return }
    if text.isEmpty && !hasMarkedText() { return }
    markedText = text
    selection = selectedRange
    if let macInput, macInput.editing { macInput.send(text.isEmpty ? .commit : .mark, text) }
  }

  func unmarkText() {
    if !resettingComposition, hasMarkedText() {
      if let macInput, macInput.editing { macInput.send(.finish) }
      else { sendCommittedText(markedText) }
    }
    clearMark()
  }

  private func discardComposition() {
    discardInjectedText()
    korean.reset()
    guard hasMarkedText() else { return }
    resettingComposition = true
    unmarkText()
    inputContext?.discardMarkedText()
    resettingComposition = false
  }

  private func finishComposition() {
    flushInjectedText()
    if !korean.isEmpty {
      korean.reset()
      macInput?.send(.finish)
    }
    guard hasMarkedText(), !resettingComposition else { return }
    unmarkText()
    resettingComposition = true
    inputContext?.discardMarkedText()
    resettingComposition = false
  }

  private var pointer = MirrorPointerInput()
  private let desktop: Bool
  private var timer: DispatchSourceTimer?
  private var scheduled: TimeInterval?
  private var rightPressed = false
  /// Desktop: where the secondary button went down, while it's held.
  private var rightClickPoint: CGPoint?
  private var trackingArea: NSTrackingArea?
  private lazy var mirrorCursor = MirrorCursor()
  var useCustomCursor = UserDefaults.standard.object(forKey: "mirror.useCustomCursor") as? Bool ?? true {
    didSet { if !useCustomCursor { clearMirrorCursor() } }
  }
  // Let AppKit restore the system pointer outside this view. Never hide
  // the cursor globally or leave a transparent cursor over a lost stream.
  private static let transparentCursor = NSCursor(
    image: NSImage(size: NSSize(width: 16, height: 16), flipped: false) { _ in true },
    hotSpot: .zero)

  override func resetCursorRects() {
    super.resetCursorRects()
    if mirrorCursor.isFollowing {
      addCursorRect(visibleRect, cursor: Self.transparentCursor)
    }
  }

  private var supportsPhoneCursor = false
  private var sentPhoneCursor = false
  private var lastBackDrag: TimeInterval = 0

  private func phoneCursor(_ mode: ControlMessage.CursorMode, at point: CGPoint, to end: CGPoint? = nil,
                           duration: TimeInterval = 0) {
    guard supportsPhoneCursor, let controlSink, !bounds.isEmpty else { return }
    func normalized(_ p: CGPoint) -> CGPoint {
      CGPoint(x: (p.x - bounds.minX) / bounds.width, y: (bounds.maxY - p.y) / bounds.height)
    }
    controlSink(.phoneCursor(mode, at: normalized(point), to: end.map(normalized), duration: duration,
                             reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion))
    sentPhoneCursor = true
  }

  private func clearMirrorCursor() {
    if sentPhoneCursor {
      controlSink?(.phoneCursor(.hide))
      sentPhoneCursor = false
    }
    let following = mirrorCursor.isFollowing
    mirrorCursor.hide()
    if following { window?.invalidateCursorRects(for: self) }
  }

  private func followPointer(_ event: NSEvent, at point: CGPoint) {
    guard useCustomCursor, controlSink != nil, let layer, let window else { return }
    // AppKit can deliver scroll events to an inactive window or keep
    // delivering momentum at the old location after the pointer has left.
    // Keep routing those deltas to Android without moving the Mac cursor.
    if event.type == .scrollWheel, !window.isKeyWindow || !event.momentumPhase.isEmpty { return }
    if event.type == .magnify, !window.isKeyWindow { return }
    guard bounds.contains(point) else {
      if mirrorCursor.isFollowing { clearMirrorCursor() }
      return
    }
    let wasFollowing = mirrorCursor.isFollowing
    let press = event.type == .leftMouseDown || event.type == .rightMouseDown ||
      ((event.type == .magnify || event.type == .scrollWheel) && event.phase.contains(.began))
    let drag = event.type == .leftMouseDragged || event.type == .rightMouseDragged
    mirrorCursor.follow(on: layer, at: point, press: press, drag: drag)
    if !wasFollowing && mirrorCursor.isFollowing {
      window.invalidateCursorRects(for: self)
      phoneCursor(press ? .press : .follow, at: point)
    } else if !desktop {
      // Normal movement, presses and drags already carry position. Back
      // has no coordinates and pinch events carry two separate contacts.
      if event.type == .rightMouseDown || (event.type == .magnify && press) {
        phoneCursor(.press, at: point)
      } else if event.type == .rightMouseDragged, event.timestamp - lastBackDrag >= 1.0 / 60 {
        lastBackDrag = event.timestamp
        phoneCursor(.follow, at: point)
      }
    }
  }

  override func mouseEntered(with event: NSEvent) {
    followPointer(event, at: convert(event.locationInWindow, from: nil))
  }

  override func mouseExited(with event: NSEvent) {
    if mirrorCursor.isFollowing { clearMirrorCursor() }
  }

  private var agentGestures: AgentGestureObserver?

  /// ADB bypasses AppKit. Only the main phone window subscribes to hints
  /// from the skill. Look up the current panel at delivery, including folds.
  func observeAgentGestures(serial: String, panel: @escaping () -> MirrorPanel?) {
    guard !desktop else { return }
    agentGestures = AgentGestureObserver(serial: serial) { [weak self] geometry in
      guard let self, useCustomCursor, controlSink != nil, window != nil, let layer,
            let gesture = AgentGesture(geometry: geometry, panel: panel(),
                                       stream: deviceDimensions, bounds: bounds) else { return }
      if mirrorCursor.isFollowing { clearMirrorCursor() }
      phoneCursor(.gesture, at: gesture.start, to: gesture.end, duration: gesture.duration)
      mirrorCursor.show(on: layer, at: gesture.start, to: gesture.end, duration: gesture.duration)
    }
  }

  override func setFrameSize(_ newSize: NSSize) {
    if frame.size != newSize { clearMirrorCursor() }
    super.setFrameSize(newSize)
  }

  init(layer hostedLayer: CALayer, desktop: Bool = false) {
    self.desktop = desktop
    super.init(frame: .zero)
    wantsLayer = true
    layer = hostedLayer
  }

  required init?(coder: NSCoder) { fatalError() }
  override var acceptsFirstResponder: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override var mouseDownCanMoveWindow: Bool { false }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let trackingArea { removeTrackingArea(trackingArea) }
    let area = NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited,
                                                   .enabledDuringMouseDrag, .inVisibleRect],
                              owner: self, userInfo: nil)
    trackingArea = area
    addTrackingArea(area)
  }

  override func viewWillMove(toWindow newWindow: NSWindow?) {
    if let window {
      clearMirrorCursor()
      DistributedNotificationCenter.default().removeObserver(self, name: Self.sourceChanged, object: nil)
      NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
      cancelInput()
    }
    super.viewWillMove(toWindow: newWindow)
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    guard let window else { return }
    window.acceptsMouseMovedEvents = true
    window.makeFirstResponder(self)
    DistributedNotificationCenter.default().addObserver(self, selector: #selector(inputSourceChanged(_:)),
                                                         name: Self.sourceChanged, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(windowResignedKey(_:)),
                                           name: NSWindow.didResignKeyNotification, object: window)
  }

  @objc private func windowResignedKey(_ notification: Notification) {
    clearMirrorCursor()
    cancelInput()
  }

  func cancelInput() {
    finishComposition()
    injectedKeys.removeAll()
    wakeKeys.removeAll()
    for key in forwardedKeys.values { controlSink?(.keycode(key, action: .up)) }
    forwardedKeys.removeAll()
    uhidKeyboard?.releaseAll()
    cancelPointer()
  }

  private func cancelPointer() {
    route(.cancel)
    if let point = rightClickPoint {
      rightClickPoint = nil
      controlSink?(secondaryButton(.up, at: point))
    }
    if rightPressed {
      rightPressed = false
      controlSink?(.backOrScreenOn(action: .up))
    }
  }

  var onPointerActivity: (() -> Void)?

  private func route(_ event: MirrorPointerInput.Event, timestamp: TimeInterval? = nil) {
    switch event {
    case .down, .drag, .up, .scroll, .pinch: onPointerActivity?()
    case .hover, .cancel, .timer: break
    }
    let now = ProcessInfo.processInfo.systemUptime
    for message in pointer.handle(event, at: now, timestamp: timestamp) { controlSink?(message) }
    let deadline = pointer.nextDeadline
    guard scheduled != deadline else { return }
    scheduled = deadline
    guard let deadline else {
      timer?.schedule(deadline: .distantFuture)
      return
    }
    if timer == nil {
      let source = DispatchSource.makeTimerSource(queue: .main)
      source.setEventHandler { [weak self] in
        MainActor.assumeIsolated {
          self?.scheduled = nil
          self?.route(.timer)
        }
      }
      source.activate()
      timer = source
    }
    timer?.schedule(deadline: .now() + max(0, deadline - now), leeway: .milliseconds(1))
  }

  override func mouseDown(with event: NSEvent) {
    guard let point = devicePoint(for: event) else { return }
    // The whole wake gesture stays on the Mac, even if the phone wakes mid-drag.
    if wakeIfSleeping?() == true { route(.cancel); return }
    beginMacInput(click: true)
    finishComposition()
    route(.down(point), timestamp: event.timestamp)
  }

  override func mouseDragged(with event: NSEvent) {
    if let point = devicePoint(for: event) { route(.drag(point), timestamp: event.timestamp) }
  }

  override func mouseUp(with event: NSEvent) {
    guard let point = devicePoint(for: event) else { route(.cancel); return }
    route(.up(point), timestamp: event.timestamp)
  }

  override func mouseMoved(with event: NSEvent) {
    if let point = devicePoint(for: event) { route(.hover(point)) }
  }

  /// Phone: Back, as scrcpy does. Desktop: a real right click, which apps
  /// answer with their context menu; Back stays on Esc and window buttons.
  override func rightMouseDown(with event: NSEvent) {
    flushInjectedText()
    route(.cancel)
    if desktop {
      guard let point = devicePoint(for: event) else { return }
      rightClickPoint = point
      controlSink?(secondaryButton(.down, at: point))
      return
    }
    followPointer(event, at: convert(event.locationInWindow, from: nil))
    rightPressed = true
    controlSink?(.backOrScreenOn(action: .down))
  }

  override func rightMouseDragged(with event: NSEvent) {
    if rightPressed { followPointer(event, at: convert(event.locationInWindow, from: nil)) }
    guard desktop, rightClickPoint != nil, let point = devicePoint(for: event) else { return }
    rightClickPoint = point
    controlSink?(secondaryButton(.move, at: point))
  }

  override func rightMouseUp(with event: NSEvent) {
    if let pressedAt = rightClickPoint {
      rightClickPoint = nil
      controlSink?(secondaryButton(.up, at: devicePoint(for: event) ?? pressedAt))
      return
    }
    guard rightPressed else { return }
    rightPressed = false
    controlSink?(.backOrScreenOn(action: .up))
  }

  /// A mouse (pointer -1) event with the secondary button, the sequence
  /// scrcpy's own client sends when right clicks are forwarded. The server
  /// injects it as SOURCE_MOUSE with BUTTON_PRESS/RELEASE.
  private func secondaryButton(_ action: TouchAction, at point: CGPoint) -> ControlMessage {
    .touch(action: action, x: Int32(point.x), y: Int32(point.y),
           screenWidth: UInt16(deviceDimensions.width), screenHeight: UInt16(deviceDimensions.height),
           pressure: action == .up ? 0 : 1, actionButton: action == .move ? [] : .secondary,
           buttons: action == .up ? [] : .secondary)
  }

  /// Trackpad pinch: two fingers on the phone around the pointer.
  override func magnify(with event: NSEvent) {
    let phase: MirrorPointerInput.Phase
    if event.phase.contains(.began) { phase = .began }
    else if event.phase.contains(.cancelled) { phase = .cancelled }
    else if event.phase.contains(.ended) { phase = .ended }
    else { phase = .changed }
    guard let point = devicePoint(for: event) else {
      if phase == .ended || phase == .cancelled { route(.pinch(at: .zero, magnification: 0, phase: phase)) }
      return
    }
    route(.pinch(at: point, magnification: event.magnification, phase: phase), timestamp: event.timestamp)
  }

  override func scrollWheel(with event: NSEvent) {
    guard let point = devicePoint(for: event) else { route(.cancel); return }
    let phase: MirrorPointerInput.Phase
    if event.phase.contains(.cancelled) || event.momentumPhase.contains(.cancelled) { phase = .cancelled }
    else if event.momentumPhase.contains(.ended) { phase = .momentumEnded }
    else if !event.momentumPhase.isEmpty { phase = .momentum }
    else if event.phase.contains(.ended) { phase = .ended }
    else if event.phase.contains(.began) || event.phase.contains(.mayBegin) { phase = .began }
    else if event.phase.isEmpty { phase = .unphased }
    else { phase = .changed }
    route(.scroll(at: point, delta: CGPoint(x: event.scrollingDeltaX, y: event.scrollingDeltaY),
                  phase: phase, precise: event.hasPreciseScrollingDeltas,
                  fine: event.modifierFlags.contains(.option), scale: deviceDimensions.width / bounds.width),
          timestamp: event.timestamp)
  }

  private func devicePoint(for event: NSEvent) -> CGPoint? {
    let size = deviceDimensions
    guard size.width >= 1, size.height >= 1, size.width <= CGFloat(UInt16.max), size.height <= CGFloat(UInt16.max),
          bounds.width > 0, bounds.height > 0 else { return nil }
    let p = convert(event.locationInWindow, from: nil)
    followPointer(event, at: p)
    return CGPoint(
      x: max(0, min(size.width - 1, floor((p.x - bounds.minX) * size.width / bounds.width))),
      y: max(0, min(size.height - 1, floor((bounds.maxY - p.y) * size.height / bounds.height)))
    )
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if event.keyCode == kVK_ANSI_A,
       event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command {
      selectAll(nil)
      return true
    }
    return super.performKeyEquivalent(with: event)
  }

  private func interpretOnMac(_ e: NSEvent, input: MacInputSession) -> Bool {
    if !e.modifierFlags.intersection([.control, .command]).isEmpty {
      finishComposition()
      return false
    }
    if Self.usesTwoSetKorean, !e.modifierFlags.contains(.option) {
      if e.keyCode == kVK_Delete, !korean.isEmpty {
        korean.backspace()
        input.send(korean.isEmpty ? .commit : .mark, korean.marked)
        return true
      }
      if let committed = korean.type(key: e.keyCode, shift: e.modifierFlags.contains(.shift)) {
        if !committed.isEmpty { input.send(.commit, committed) }
        input.send(.mark, korean.marked)
        return true
      }
    }
    if !korean.isEmpty { finishComposition() }
    switch Int(e.keyCode) {
    case kVK_Delete where !hasMarkedText():
      input.send(.delete)
    case kVK_Return, kVK_ANSI_KeypadEnter:
      if hasMarkedText() { interpretKeyEvents([e]) }
      else { input.send(.enter) }
    default:
      if e.keyCode != kVK_Space && e.keyCode != kVK_Delete &&
         (MirrorKeyMap.androidKeycode(for: e) != nil || e.modifierFlags.contains(.function)) {
        finishComposition()
        return false
      }
      interpretKeyEvents([e])
    }
    return true
  }

  override func keyDown(with e: NSEvent) {
    // ⌘ belongs to the Mac: its shortcuts are handled by the menus (the Edit
    // menu's land below). Anything left would reach the phone as a Meta combo
    // and set off an Android system shortcut — one opened Settings in testing.
    guard controlSink != nil, !e.modifierFlags.contains(.command) else { return }
    // Like a click, a key only wakes a sleeping phone. Typed text would land
    // on a dark lock screen; the Mac input companion couldn't wake it at all.
    if wakeKeys.contains(e.keyCode) { return }
    if wakeIfSleeping?() == true {
      wakeKeys.insert(e.keyCode)
      return
    }
    if !e.isARepeat { beginMacInput(click: false) }
    if let text = MirrorKeyMap.injectedText(for: e) {
      injectedKeys[e.keyCode] = e.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID)
      acceptInjectedText(text)
      return
    }
    flushInjectedText()
    if let macInput, macInput.editing, interpretOnMac(e, input: macInput) { return }
    // Cover a quick first letter before the notification and a language
    // change while another app had focus. Never send keys to a background mirror.
    if !e.isARepeat { forwardLanguageChange() }
    let wasMarked = hasMarkedText()
    if wasMarked, inputContext?.handleEvent(e) == true { return }
    if uhidKeyboard?.handleKeyDown(with: e) == true { return }
    if let key = MirrorKeyMap.androidKeycode(for: e) {
      finishComposition()
      forwardedKeys[e.keyCode] = key
      controlSink?(.keycode(key, action: .down, metaState: MirrorKeyMap.metaState(for: e)))
      return
    }
    // handleEvent may call insertText synchronously. Only fall back when
    // AppKit declined the event, otherwise a single key can be pasted twice.
    if wasMarked || inputContext?.handleEvent(e) != true, let text = e.characters {
      sendCommittedText(text)
    }
  }

  override func keyUp(with e: NSEvent) {
    if let source = injectedKeys[e.keyCode], source == e.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID) {
      injectedKeys.removeValue(forKey: e.keyCode)
      return
    }
    if let key = forwardedKeys.removeValue(forKey: e.keyCode) {
      controlSink?(.keycode(key, action: .up, metaState: MirrorKeyMap.metaState(for: e)))
    } else if wakeKeys.remove(e.keyCode) == nil {
      _ = uhidKeyboard?.handleKeyUp(with: e)
    }
  }

  override func flagsChanged(with e: NSEvent) { uhidKeyboard?.handleFlagsChanged(with: e) }

  override func doCommand(by selector: Selector) {
    switch selector {
    case #selector(deleteBackward(_:)):
      if let macInput, macInput.editing {
        finishComposition()
        macInput.send(.delete)
      } else if hasMarkedText() {
        markedText.removeLast()
        selection = NSRange(location: markedText.utf16.count, length: 0)
      } else { sendEditKey(67) }
    case #selector(insertNewline(_:)):
      if let macInput, macInput.editing {
        finishComposition()
        macInput.send(.enter)
      } else { sendEditKey(66) }
    case #selector(insertTab(_:)): sendEditKey(61)
    case #selector(cancelOperation(_:)):
      if macInput != nil { finishComposition() }
      else { discardComposition() }
    default: super.doCommand(by: selector)
    }
  }

  // MARK: Edit menu — ⌘X / ⌘C / ⌘V / ⌘A / ⌘Z
  // ⌘ never reaches the phone (see keyDown), and Android edits with Ctrl or its
  // own clipboard keys, so the Mac's editing shortcuts are translated here.
  // Until these existed the Edit menu was greyed out over a mirror.

  @objc func paste(_ sender: Any?) {
    finishComposition()
    // Settings › Share clipboard with phone: paste the Mac's clipboard as it is
    // right now (the phone sets it, then pastes); otherwise the phone's own.
    let shared = UserDefaults.standard.object(forKey: "mirror.clipboardSync") as? Bool ?? true
    if shared, let text = NSPasteboard.general.string(forType: .string), !text.isEmpty {
      controlSink?(.setClipboard(text: text, paste: true))
    } else {
      sendEditKey(279)  // KEYCODE_PASTE
    }
  }
  @objc func copy(_ sender: Any?) { sendEditKey(278) }  // KEYCODE_COPY; the clipboard bridge brings it back
  @objc func cut(_ sender: Any?) { sendEditKey(277) }   // KEYCODE_CUT
  override func selectAll(_ sender: Any?) {
    finishComposition()
    guard controlSink != nil else { return }
    if let macInput, macInput.editing { macInput.send(.selectAll); return }
    // Some IMEs keep composing through UHID Ctrl+A or a lone A with
    // META_CTRL_ON. Send the complete virtual-keyboard chord in order.
    uhidKeyboard?.releaseAll()
    let ctrl = MirrorKeyMap.Meta.ctrl.rawValue | 0x2000 // META_CTRL_LEFT_ON
    controlSink?(.keycode(113, action: .down))
    controlSink?(.keycode(29, action: .down, metaState: ctrl))
    controlSink?(.keycode(29, action: .up, metaState: ctrl))
    controlSink?(.keycode(113, action: .up))
  }
  @objc func undo(_ sender: Any?) { sendEditKey(54, meta: MirrorKeyMap.Meta.ctrl.rawValue) }       // Ctrl+Z
  @objc func redo(_ sender: Any?) {
    sendEditKey(54, meta: MirrorKeyMap.Meta.ctrl.rawValue | MirrorKeyMap.Meta.shift.rawValue)       // Ctrl+Shift+Z
  }

  private func sendEditKey(_ keycode: Int32, meta: UInt32 = 0) {
    finishComposition()
    controlSink?(.keycode(keycode, action: .down, metaState: meta))
    controlSink?(.keycode(keycode, action: .up, metaState: meta))
  }
}

/// A phone's keyboard language is one setting, however many of its windows
/// type into it. They share the language last forwarded so one window's
/// switch isn't repeated, and undone, by another.
@MainActor
final class PhoneKeyboardLanguage {
  var relay: KeyboardLanguageRelay?
}
