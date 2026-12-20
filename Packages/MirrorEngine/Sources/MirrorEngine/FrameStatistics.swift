import CoreMedia
import Foundation
import QuartzCore
import ScrcpyClient
import os

// Opt-in diagnostics. Retain bounded timings only, never payloads, addresses,
// input contents or a device name. Each session has its own sample window.
private let framesLog = Logger(subsystem: "io.github.vzts.aphonemirroring", category: "frames")

struct FrameSamples {
  private var values = [Double]()
  mutating func add(_ seconds: Double) -> String? {
    guard seconds.isFinite, seconds >= 0 else { return nil }
    values.append(seconds * 1000)
    guard values.count == 120 else { return nil }
    values.sort()
    defer { values.removeAll(keepingCapacity: true) }
    return String(format: "%.2f/%.2f/%.2f", values[59], values[113], values[119])
  }
}

final class DecodeStatistics: @unchecked Sendable {
  private let lock = NSLock()
  private var pending = [Int64: Double]()
  private var previous: (pts: Double, arrival: Double)?
  private var jitter = FrameSamples()
  private var decode = FrameSamples()

  func received(_ frame: VideoFrame, pts: CMTime) {
    let now = CACurrentMediaTime()
    lock.withLock {
      guard !frame.isConfig else {
        pending.removeAll(keepingCapacity: true)
        previous = nil
        return
      }
      if pending.count >= 64 { pending.removeAll(keepingCapacity: true) }
      pending[pts.value] = now
      let stamp = pts.seconds
      if let previous, stamp > previous.pts, stamp - previous.pts <= 0.040,
         let ms = jitter.add(abs((now - previous.arrival) - (stamp - previous.pts))) {
        framesLog.info("arrival jitter ms p50/p95/max=\(ms, privacy: .public) adaptive lanes=\(frame.activeLanes ?? 0, privacy: .public)")
      }
      previous = (stamp, now)
    }
  }

  func decoded(_ pts: CMTime) {
    let now = CACurrentMediaTime()
    lock.withLock {
      if let start = pending.removeValue(forKey: pts.value), let ms = decode.add(now - start) {
        framesLog.info("receive-to-decode ms p50/p95/max=\(ms, privacy: .public)")
      }
    }
  }
}

final class PresentationStatistics: @unchecked Sendable {
  private let lock = NSLock()
  private var present = FrameSamples()
  private var gap = FrameSamples()
  private var previous: Double?

  func presented(decodedAt: Double, presentedAt: Double) {
    guard presentedAt > 0 else { return }
    lock.withLock {
      if let ms = present.add(presentedAt - decodedAt) {
        framesLog.info("decode-to-present ms p50/p95/max=\(ms, privacy: .public)")
      }
      if let previous, let ms = gap.add(presentedAt - previous) {
        framesLog.info("presentation gap ms p50/p95/max=\(ms, privacy: .public)")
      }
      previous = max(previous ?? 0, presentedAt)
    }
  }
}
