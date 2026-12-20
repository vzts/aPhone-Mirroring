import AppKit
import CryptoKit

/// A hint about an input sent separately by the skill. Never turn notifications
/// into phone input. In particular, a failed action must not be replayed here.
struct AgentGesture: Equatable {
  let start: CGPoint
  let end: CGPoint
  let duration: TimeInterval

  init?(geometry: String, panel: MirrorPanel?, stream: CGSize, bounds: CGRect) {
    guard geometry.utf8.count <= 32, panel?.displayID ?? 0 == 0,
          stream.width > 0, stream.height > 0, !bounds.isEmpty else { return nil }
    let fields = geometry.split(separator: " ")
    guard fields.count == 2 || fields.count == 5 else { return nil }
    let values = fields.compactMap { UInt16($0) }
    guard values.count == fields.count else { return nil }

    // ADB uses display pixels. scrcpy may downscale or round the encoder
    // dimensions, and the panel poll can be one frame behind a rotation.
    var size = stream
    if let display = panel?.observed, display.id == 0, display.width > 0, display.height > 0 {
      size = CGSize(width: display.width, height: display.height)
      if (size.width > size.height) != (stream.width > stream.height) {
        size = CGSize(width: size.height, height: size.width)
      }
    }
    func point(_ index: Int) -> CGPoint? {
      let x = CGFloat(values[index]), y = CGFloat(values[index + 1])
      guard x < size.width, y < size.height else { return nil }
      return CGPoint(x: bounds.minX + (x + 0.5) * bounds.width / size.width,
                     y: bounds.maxY - (y + 0.5) * bounds.height / size.height)
    }
    guard let first = point(0), let last = point(values.count == 2 ? 0 : 2) else { return nil }
    start = first
    end = last
    duration = values.count == 2 ? 0 : max(0.08, Double(values[4]) / 1000)
  }
}

/// Listen only for the exact transport associated with this main display.
/// The local notification carries a digest instead of the phone serial.
@MainActor
final class AgentGestureObserver: NSObject {
  private let receive: (String) -> Void

  init(serial: String, receive: @escaping (String) -> Void) {
    self.receive = receive
    super.init()
    let key = SHA256.hash(data: Data(serial.utf8)).map { String(format: "%02x", $0) }.joined()
    DistributedNotificationCenter.default().addObserver(
      self, selector: #selector(gesture(_:)),
      name: Notification.Name("io.github.vzts.aphonemirroring.gesture"), object: key, suspensionBehavior: .drop)
  }

  deinit { DistributedNotificationCenter.default().removeObserver(self) }

  @objc private func gesture(_ note: Notification) {
    if let geometry = note.userInfo?["geometry"] as? String { receive(geometry) }
  }
}
