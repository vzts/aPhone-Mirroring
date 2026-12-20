import Foundation
import Network
import SharedModels

public typealias VideoFrame = MediaFrame

/// Compare arrival spacing with the phone's own cadence. A single stall or
/// an idle screen should not switch lanes. Require three calm windows to shrink.
struct VideoLanePolicy {
  private var previous: (pts: UInt64, arrival: Double)?
  private var samples = 0
  private var irregular = 0
  private var calmWindows = 0
  private var requested: Int?

  mutating func observe(pts: UInt64, arrival: Double, active: Int) -> Int? {
    defer { previous = (pts, arrival) }
    if let requested {
      guard requested == active else { return nil }
      self.requested = nil
      return nil
    }
    guard let previous, pts > previous.pts, pts - previous.pts <= 40_000 else {
      samples = 0
      irregular = 0
      calmWindows = 0
      return nil
    }
    let interval = Double(pts - previous.pts) / 1e6
    if abs(arrival - previous.arrival - interval) > interval * 0.55 { irregular += 1 }
    samples += 1
    guard samples == 60 else { return nil }
    defer { samples = 0; irregular = 0 }
    calmWindows = irregular == 0 ? calmWindows + 1 : 0
    if irregular >= 6 && active < 4 {
      requested = active + 1
    } else if calmWindows >= 3 && active > 2 {
      requested = active - 1
      calmWindows = 0
    }
    return requested
  }
}

public actor VideoStream {
  private let lanes: [NWConnection]
  private let adaptive: Bool
  private let onSession: (@Sendable () -> Void)?
  private var nextLane = 0
  private var policy = VideoLanePolicy()
  private var reading = false

  public init(connection: NWConnection, additional: [NWConnection] = [], adaptive: Bool = false,
              onSession: (@Sendable () -> Void)? = nil) {
    lanes = [connection] + additional
    self.adaptive = adaptive
    self.onSession = onSession
  }

  /// Only the server advances the cursor. It confirms the number of lanes
  /// in every packet, even for configuration data after a rotation.
  public func nextFrame() async throws -> VideoFrame {
    guard !reading else { throw DroidMirroringError.scrcpyProtocol("concurrent video reads") }
    reading = true
    defer { reading = false }
    do {
      let frame = try await lanes[nextLane].readMediaFrame(video: true, adaptive: adaptive, onSession: onSession)
      let active = frame.activeLanes ?? lanes.count
      guard active <= lanes.count else { throw DroidMirroringError.scrcpyProtocol("missing video lane") }
      nextLane = (nextLane + 1) % active
      if adaptive, !frame.isConfig,
         let count = policy.observe(pts: frame.pts, arrival: ProcessInfo.processInfo.systemUptime, active: active) {
        lanes[0].send(content: Data([UInt8(count)]), completion: .contentProcessed { _ in })
      }
      return frame
    } catch {
      close()
      throw error
    }
  }

  public func close() { lanes.forEach { $0.cancel() } }
}
