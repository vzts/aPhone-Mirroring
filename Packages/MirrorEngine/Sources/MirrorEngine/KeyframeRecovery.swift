import Foundation

/// Paces key-frame requests while the decoder can't continue, and decides
/// when only a new session will do.
///
/// The first request goes out at once: the encoder restarts and a key frame
/// usually follows within a frame or two. If pictures still don't decode,
/// it asks again every `retryInterval`, and after `requestsBeforeRestart`
/// unanswered requests it gives up on this session.
struct KeyframeRecovery {
  enum Action: Equatable { case wait, requestKeyframe, restartSession }

  var retryInterval: TimeInterval = 1
  var requestsBeforeRestart = 3

  private var requests = 0
  private var lastRequest: TimeInterval?

  var isRecovering: Bool { requests > 0 }

  /// The decoder needs, or is still waiting for, a key frame.
  mutating func stalled(now: TimeInterval) -> Action {
    if let lastRequest, now - lastRequest < retryInterval { return .wait }
    guard requests < requestsBeforeRestart else { return .restartSession }
    requests += 1
    lastRequest = now
    return .requestKeyframe
  }

  /// A picture decoded after the last request.
  mutating func recovered() {
    requests = 0
    lastRequest = nil
  }
}
