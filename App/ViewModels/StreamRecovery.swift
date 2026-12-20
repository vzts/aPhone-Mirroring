import ADBKit

/// Each window gets a fresh budget. Use elapsed time so clock changes cannot
/// turn a server that dies immediately into an endless reconnect loop.
struct StreamRecovery {
  static let delays: [Duration] = [.milliseconds(500), .seconds(1), .seconds(2), .seconds(4), .seconds(8)]
  private var failures: [ContinuousClock.Instant] = []

  mutating func shouldRetry(at now: ContinuousClock.Instant = .now) -> Bool {
    failures.removeAll { $0.duration(to: now) >= .seconds(60) }
    guard failures.count < 4 else { return false }
    failures.append(now)
    return true
  }
}

/// A foldable can report a panel that its encoder cannot open. Remember both
/// the observed layout and the display that worked until the layout changes.
struct MirrorPanel {
  let observed: DisplayInfo
  private(set) var displayID: Int

  // Some foldables temporarily hide their inactive display. Keep the fast
  // check once we have seen a second panel or a nondefault internal ID.
  private var multiple = false
  var needsFrequentChecks: Bool { multiple || observed.id != 0 }

  init?(displays: [DisplayInfo], previous: MirrorPanel? = nil, force: Bool = false) {
    guard let panel = DisplayInfo.preferred(in: displays) else { return nil }
    self.init(panel)
    multiple = displays.count > 1 || previous?.needsFrequentChecks == true
    if !force, let previous, previous.matches(panel) {
      displayID = previous.displayID
    }
  }

  init(_ panel: DisplayInfo) {
    observed = panel
    displayID = panel.id
  }

  func matches(_ panel: DisplayInfo) -> Bool {
    observed.id == panel.id && observed.width == panel.width &&
      observed.height == panel.height && observed.rotation == panel.rotation
  }

  mutating func fallbackToDefault(missing id: Int) -> Bool {
    guard id != 0, displayID == id else { return false }
    displayID = 0
    return true
  }
}
