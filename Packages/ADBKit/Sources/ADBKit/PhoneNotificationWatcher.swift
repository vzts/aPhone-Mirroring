import Foundation

/// Follows one phone's notifications and reports what's new, updated or gone.
///
/// The phone logs every post, update and removal to its event log
/// (`notification_enqueue` / `notification_canceled`). A `logcat` stream of
/// those wakes the watcher, which compares update times and reads only what
/// changed; a slow check covers a stream that drops. What's already showing
/// when the watcher starts counts as seen, so connecting doesn't replay it.
///
/// A post is logged when it's enqueued and listed a few hundred ms later
/// (measured 200–500 ms on the Android 16 emulator), so an event schedules
/// reads shortly after it rather than at once.
public actor PhoneNotificationWatcher {
  public enum Change: Sendable {
    case posted(PhoneNotification, isUpdate: Bool)
    case removed(key: String)
  }

  /// System notifications (debugging connected, charging, …) are all ongoing
  /// anyway; skipping them saves a read each.
  static let ignoredPackages: Set<String> = ["android", "com.android.systemui"]
  static let eventsCommand = "logcat -b events -v raw -T 1 -s notification_enqueue notification_canceled"

  private let adb: ADBClient
  private let serial: String
  private let onChange: @Sendable (Change) async -> Void
  private var known: [String: String]?
  private var schedule: RefreshSchedule?
  private var sleeper: Task<Void, Never>?

  /// Keep the first pending read and the last event's follow-ups. A busy
  /// download cannot grow an unbounded queue or keep delaying the first read.
  struct RefreshSchedule {
    let interval: Duration
    var lastRead: ContinuousClock.Instant?
    private(set) var due: [ContinuousClock.Instant] = []

    var next: ContinuousClock.Instant? {
      guard let lastRead else { return nil }
      let regular = lastRead + max(interval, .seconds(1))
      guard let event = due.first else { return regular }
      return min(regular, max(event, lastRead + .seconds(1)))
    }

    mutating func event(at now: ContinuousClock.Instant) {
      let first = now + .milliseconds(600)
      due = [min(first, due.first ?? first), now + .seconds(2), now + .seconds(5)]
    }

    mutating func reading(at now: ContinuousClock.Instant) {
      due.removeAll { $0 <= now }
      lastRead = now
    }
  }

  public init(adb: ADBClient, serial: String, onChange: @escaping @Sendable (Change) async -> Void) {
    self.adb = adb
    self.serial = serial
    self.onChange = onChange
  }

  /// Runs until the task is cancelled.
  public func run(checkEvery interval: Duration = .seconds(20)) async {
    guard schedule == nil, !Task.isCancelled else { return }
    schedule = RefreshSchedule(interval: interval)
    known = nil
    let listener = Task { await listen() }
    while !Task.isCancelled {
      if let next = schedule?.next, next > .now {
        let sleep = Task<Void, Never> { try? await Task.sleep(until: next, clock: .continuous) }
        sleeper = sleep
        await withTaskCancellationHandler {
          await sleep.value
        } onCancel: {
          sleep.cancel()
        }
        sleeper = nil
      } else {
        schedule?.reading(at: .now)
        await refresh()
      }
    }
    listener.cancel()
    await listener.value
    schedule = nil
  }

  /// Any line from the event log means something changed; `refresh` finds what.
  private func listen() async {
    while !Task.isCancelled {
      if let conn = try? await adb.openShell(Self.eventsCommand, serial: serial) {
        defer { conn.close() }
        while !Task.isCancelled {
          guard let chunk = try? await conn.readAvailable(maxLength: 4096), !chunk.isEmpty else { break }
          let previous = schedule?.next
          schedule?.event(at: .now)
          if let previous, let next = schedule?.next, next < previous { sleeper?.cancel() }
        }
      }
      try? await Task.sleep(for: .seconds(5))
    }
  }

  private func refresh() async {
    guard let raw = try? await adb.shell(PhoneNotificationParser.signatureCommand, serial: serial),
          !Task.isCancelled, let current = PhoneNotificationParser.parseSignatures(raw)
    else { return }
    guard let previous = known else {
      known = current
      return
    }
    for key in previous.keys where current[key] == nil {
      guard !Task.isCancelled else { return }
      await onChange(.removed(key: key))
    }
    let changed = current.keys.filter {
      previous[$0] != current[$0]
        && !Self.ignoredPackages.contains(PhoneNotificationParser.packageName(ofKey: $0))
    }
    var next = current
    for keys in Self.batches(changed) {
      guard !Task.isCancelled else { return }
      guard let dump = try? await adb.shell(PhoneNotificationParser.recordsCommand(keys: keys), serial: serial),
            let records = PhoneNotificationParser.parseRecords(dump) else {
        // Keep old times only for failed batches. Successful ones must not
        // replay on the next check.
        for key in keys { next[key] = previous[key] }
        continue
      }
      var expected = Set(keys)
      for notification in records where expected.remove(notification.key) != nil {
        guard !Task.isCancelled else { return }
        let update = previous[notification.key] != nil
        if notification.isAlerting {
          await onChange(.posted(notification, isUpdate: update))
        } else if update {
          await onChange(.removed(key: notification.key))
        }
      }
      for key in expected { next[key] = previous[key] }
    }
    known = next
  }

  /// Leave space for the command and quoting on older adb transports.
  static func batches(_ keys: [String]) -> [[String]] {
    var groups: [[String]] = []
    var bytes = 0
    for key in keys {
      let size = ADBClient.shellArgument(key).utf8.count + 1
      if groups.isEmpty || bytes + size > 3500 {
        groups.append([])
        bytes = 0
      }
      groups[groups.count - 1].append(key)
      bytes += size
    }
    return groups
  }
}
