import Foundation
import CoreGraphics

public enum ControlMessageType: UInt8, Sendable {
  case injectKeycode = 0, injectText = 1, injectTouchEvent = 2, injectScrollEvent = 3
  case backOrScreenOn = 4, expandNotificationPanel = 5, expandSettingsPanel = 6
  case collapsePanels = 7, getClipboard = 8, setClipboard = 9, setScreenPowerMode = 10
  case rotateDevice = 11, uhidCreate = 12, uhidInput = 13, uhidDestroy = 14
  case openHardKeyboardSettings = 15, startApp = 16, resetVideo = 17
  case cameraSetTorch = 18, cameraZoomIn = 19, cameraZoomOut = 20
  case resizeDisplay = 21, scanFile = 22
  case phoneCursor = 112
}

public enum KeyEventAction: UInt8, Sendable { case down = 0, up = 1 }

public enum TouchAction: UInt8, Sendable {
  case down = 0, up = 1, move = 2, cancel = 3, outside = 4, pointerDown = 5
  case pointerUp = 6, hoverMove = 7, scroll = 8, hoverEnter = 9, hoverExit = 10
  case buttonPress = 11, buttonRelease = 12
}

public struct MotionButton: OptionSet, Sendable {
  public let rawValue: UInt32
  public init(rawValue: UInt32) { self.rawValue = rawValue }
  public static let primary = MotionButton(rawValue: 1 << 0)
  public static let secondary = MotionButton(rawValue: 1 << 1)
  public static let tertiary = MotionButton(rawValue: 1 << 2)
  public static let back = MotionButton(rawValue: 1 << 3)
  public static let forward = MotionButton(rawValue: 1 << 4)
}

public struct ControlMessage: Sendable {
  public let type: ControlMessageType
  public let payload: Data

  public func serialize() -> Data {
    var packet = Data(capacity: payload.count + 1)
    packet.append(type.rawValue)
    packet.append(payload)
    return packet
  }
}

public extension ControlMessage {
  enum CursorMode: UInt8, Sendable { case hide = 0, follow, gesture, press }

  /// A visual-only hint in normalized, top-left video coordinates. Motion
  /// after entry piggybacks on the regular touch and hover packets.
  static func phoneCursor(_ mode: CursorMode, at start: CGPoint = .zero, to end: CGPoint? = nil,
                          duration: TimeInterval = 0, reduceMotion: Bool = false) -> ControlMessage {
    var p = Data([mode.rawValue | (reduceMotion ? 0x80 : 0)])
    for point in [start, end ?? start] {
      for value in [point.x, point.y] {
        let normalized = value.isFinite ? max(0, min(1, value)) : 0
        p.appendBE(UInt16((normalized * CGFloat(UInt16.max)).rounded()))
      }
    }
    let seconds = duration.isFinite ? max(0, min(10, duration)) : 0
    p.appendBE(UInt16((seconds * 1000).rounded()))
    return ControlMessage(type: .phoneCursor, payload: p)
  }

  static func touch(action: TouchAction, x: Int32, y: Int32, screenWidth: UInt16, screenHeight: UInt16,
                    pressure: Double = 1, pointerId: UInt64 = .max,
                    actionButton: MotionButton = .primary, buttons: MotionButton = []) -> ControlMessage {
    var p = Data(capacity: 31)
    p.append(action.rawValue)
    p.appendBE(pointerId)
    p.appendPosition(x, y, screenWidth, screenHeight)
    p.appendBE(UInt16(max(0, min(1, pressure)) * Double(UInt16.max)))
    p.appendBE(actionButton.rawValue)
    p.appendBE(buttons.rawValue)
    return ControlMessage(type: .injectTouchEvent, payload: p)
  }

  /// The pinned server treats finger ID -4's unused action button as a
  /// wrapping millisecond clock. Stock scrcpy ignores it.
  static func finger(action: TouchAction, x: Int32, y: Int32, screenWidth: UInt16, screenHeight: UInt16,
                     timestamp: TimeInterval) -> ControlMessage {
    let down = action == .down || action == .move
    let millis = UInt32(truncatingIfNeeded: Int64(exactly: (timestamp * 1000).rounded()) ?? 0)
    return .touch(action: action, x: x, y: y, screenWidth: screenWidth, screenHeight: screenHeight,
                  pressure: down ? 1 : 0, pointerId: UInt64.max - 3,
                  actionButton: MotionButton(rawValue: millis), buttons: down ? .primary : [])
  }

  static func scroll(x: Int32, y: Int32, screenWidth: UInt16, screenHeight: UInt16,
                     hscroll: Double, vscroll: Double, buttons: MotionButton = []) -> ControlMessage {
    var p = Data(capacity: 20)
    p.appendPosition(x, y, screenWidth, screenHeight)
    p.appendBE(scrollFixedPoint(hscroll))
    p.appendBE(scrollFixedPoint(vscroll))
    p.appendBE(buttons.rawValue)
    return ControlMessage(type: .injectScrollEvent, payload: p)
  }

  /// The server divides by 32768 then multiplies by 16.
  static func scrollFixedPoint(_ value: Double) -> Int16 {
    guard value.isFinite else { return 0 }
    return Int16(clamping: Int((max(-16, min(16, value)) * 2048).rounded()))
  }

  static func keycode(_ keycode: Int32, action: KeyEventAction, repeatCount: UInt32 = 0,
                      metaState: UInt32 = 0) -> ControlMessage {
    var p = Data([action.rawValue])
    p.appendBE(keycode)
    p.appendBE(repeatCount)
    p.appendBE(metaState)
    return ControlMessage(type: .injectKeycode, payload: p)
  }

  static func text(_ string: String) -> ControlMessage {
    var p = Data()
    p.appendUTF8(string, limit: 300)
    return ControlMessage(type: .injectText, payload: p)
  }

  static func backOrScreenOn(action: KeyEventAction) -> ControlMessage {
    ControlMessage(type: .backOrScreenOn, payload: Data([action.rawValue]))
  }

  static func getClipboard(copyKey: UInt8 = 0) -> ControlMessage {
    ControlMessage(type: .getClipboard, payload: Data([copyKey]))
  }

  static func setClipboard(text: String, sequence: UInt64 = 0, paste: Bool = false) -> ControlMessage {
    var p = Data()
    p.appendBE(sequence)
    p.append(paste ? 1 : 0)
    // 256 KiB total minus type, sequence, paste and length.
    p.appendUTF8(text, limit: 262_130)
    return ControlMessage(type: .setClipboard, payload: p)
  }

  static func rotateDevice() -> ControlMessage { ControlMessage(type: .rotateDevice, payload: Data()) }
  static func resetVideo() -> ControlMessage { ControlMessage(type: .resetVideo, payload: Data()) }

  static func resizeDisplay(width: UInt16, height: UInt16) -> ControlMessage {
    var p = Data()
    p.appendBE(width)
    p.appendBE(height)
    return ControlMessage(type: .resizeDisplay, payload: p)
  }

  static func scanFile(path: String) -> ControlMessage {
    var p = Data()
    p.appendUTF8(path, limit: 262_139)
    return ControlMessage(type: .scanFile, payload: p)
  }

  static func setScreenPowerMode(_ mode: UInt8) -> ControlMessage {
    ControlMessage(type: .setScreenPowerMode, payload: Data([mode]))
  }

  static func uhidCreate(id: UInt16, descriptor: Data) -> ControlMessage {
    var p = Data()
    p.appendBE(id)
    p.appendBE(UInt16(0)) // vendor
    p.appendBE(UInt16(0)) // product
    p.append(0)           // name length
    p.appendHIDData(descriptor)
    return ControlMessage(type: .uhidCreate, payload: p)
  }

  static func uhidInput(id: UInt16, data: Data) -> ControlMessage {
    var p = Data()
    p.appendBE(id)
    p.appendHIDData(data)
    return ControlMessage(type: .uhidInput, payload: p)
  }

  static func uhidDestroy(id: UInt16) -> ControlMessage {
    var p = Data()
    p.appendBE(id)
    return ControlMessage(type: .uhidDestroy, payload: p)
  }
}

private extension Data {
  mutating func appendBE<T: FixedWidthInteger>(_ value: T) {
    Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
  }

  mutating func appendPosition(_ x: Int32, _ y: Int32, _ width: UInt16, _ height: UInt16) {
    appendBE(x)
    appendBE(y)
    appendBE(width)
    appendBE(height)
  }

  mutating func appendUTF8(_ string: String, limit: Int) {
    let bytes = string.utf8
    var end = bytes.index(bytes.startIndex, offsetBy: limit, limitedBy: bytes.endIndex) ?? bytes.endIndex
    // Never split a multibyte character at a protocol byte limit.
    while end != bytes.endIndex, bytes[end] & 0xc0 == 0x80 { bytes.formIndex(before: &end) }
    let prefix = bytes[..<end]
    appendBE(UInt32(prefix.count))
    append(contentsOf: prefix)
  }

  mutating func appendHIDData(_ data: Data) {
    let size = UInt16(clamping: data.count)
    appendBE(size)
    append(data.prefix(Int(size)))
  }
}
