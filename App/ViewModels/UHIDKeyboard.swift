import Foundation
import AppKit
import Carbon.HIToolbox
import ScrcpyClient

enum HIDKeyboard {
  static let descriptor: Data = Data([
    0x05, 0x01, 0x09, 0x06, 0xA1, 0x01,
    0x05, 0x07,
    0x19, 0xE0, 0x29, 0xE7, 0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x08, 0x81, 0x02,
    0x95, 0x01, 0x75, 0x08, 0x81, 0x03,
    0x95, 0x06, 0x75, 0x08, 0x15, 0x00, 0x25, 0x65, 0x05, 0x07, 0x19, 0x00, 0x29, 0x65, 0x81, 0x00,
    0xC0
  ])

  static func hidKeycode(macKeyCode: UInt16) -> UInt8? {
    switch Int(macKeyCode) {
    case kVK_ANSI_A: return 0x04
    case kVK_ANSI_B: return 0x05
    case kVK_ANSI_C: return 0x06
    case kVK_ANSI_D: return 0x07
    case kVK_ANSI_E: return 0x08
    case kVK_ANSI_F: return 0x09
    case kVK_ANSI_G: return 0x0A
    case kVK_ANSI_H: return 0x0B
    case kVK_ANSI_I: return 0x0C
    case kVK_ANSI_J: return 0x0D
    case kVK_ANSI_K: return 0x0E
    case kVK_ANSI_L: return 0x0F
    case kVK_ANSI_M: return 0x10
    case kVK_ANSI_N: return 0x11
    case kVK_ANSI_O: return 0x12
    case kVK_ANSI_P: return 0x13
    case kVK_ANSI_Q: return 0x14
    case kVK_ANSI_R: return 0x15
    case kVK_ANSI_S: return 0x16
    case kVK_ANSI_T: return 0x17
    case kVK_ANSI_U: return 0x18
    case kVK_ANSI_V: return 0x19
    case kVK_ANSI_W: return 0x1A
    case kVK_ANSI_X: return 0x1B
    case kVK_ANSI_Y: return 0x1C
    case kVK_ANSI_Z: return 0x1D
    case kVK_ANSI_1: return 0x1E
    case kVK_ANSI_2: return 0x1F
    case kVK_ANSI_3: return 0x20
    case kVK_ANSI_4: return 0x21
    case kVK_ANSI_5: return 0x22
    case kVK_ANSI_6: return 0x23
    case kVK_ANSI_7: return 0x24
    case kVK_ANSI_8: return 0x25
    case kVK_ANSI_9: return 0x26
    case kVK_ANSI_0: return 0x27
    case kVK_Return: return 0x28
    case kVK_Escape: return 0x29
    case kVK_Delete: return 0x2A
    case kVK_Tab: return 0x2B
    case kVK_Space: return 0x2C
    case kVK_ANSI_Minus: return 0x2D
    case kVK_ANSI_Equal: return 0x2E
    case kVK_ANSI_LeftBracket: return 0x2F
    case kVK_ANSI_RightBracket: return 0x30
    case kVK_ANSI_Backslash: return 0x31
    case kVK_ANSI_Semicolon: return 0x33
    case kVK_ANSI_Quote: return 0x34
    case kVK_ANSI_Grave: return 0x35
    case kVK_ANSI_Comma: return 0x36
    case kVK_ANSI_Period: return 0x37
    case kVK_ANSI_Slash: return 0x38
    case kVK_CapsLock: return 0x39
    case kVK_F1: return 0x3A
    case kVK_F2: return 0x3B
    case kVK_F3: return 0x3C
    case kVK_F4: return 0x3D
    case kVK_F5: return 0x3E
    case kVK_F6: return 0x3F
    case kVK_F7: return 0x40
    case kVK_F8: return 0x41
    case kVK_F9: return 0x42
    case kVK_F10: return 0x43
    case kVK_F11: return 0x44
    case kVK_F12: return 0x45
    case kVK_Home: return 0x4A
    case kVK_PageUp: return 0x4B
    case kVK_End: return 0x4D
    case kVK_PageDown: return 0x4E
    case kVK_ANSI_KeypadEnter: return 0x58
    case kVK_ForwardDelete: return 0x4C
    case kVK_RightArrow: return 0x4F
    case kVK_LeftArrow: return 0x50
    case kVK_DownArrow: return 0x51
    case kVK_UpArrow: return 0x52
    default: return nil
    }
  }

  static func makeReport(modifiers: UInt8, keycodes: [UInt8]) -> Data {
    var report = Data(count: 8)
    report[0] = modifiers
    for (index, key) in keycodes.prefix(6).enumerated() { report[index + 2] = key }
    return report
  }
}

@MainActor
final class UHIDKeyboardManager {
  private let sink: (ControlMessage) -> Void
  private let deviceID: UInt16 = 42
  private var pressedKeys: [UInt8] = []
  private var modifiers: UInt8 = 0
  private var created = false

  init(sink: @escaping (ControlMessage) -> Void) { self.sink = sink }

  func create() {
    guard !created else { return }
    created = true
    sink(.uhidCreate(id: deviceID, descriptor: HIDKeyboard.descriptor))
  }

  func releaseAll() {
    guard created, !pressedKeys.isEmpty || modifiers != 0 else { return }
    pressedKeys.removeAll()
    modifiers = 0
    flush()
  }

  func destroy() {
    guard created else { return }
    releaseAll()
    created = false
    sink(.uhidDestroy(id: deviceID))
  }

  func handleKeyDown(with event: NSEvent) -> Bool {
    guard created, let key = HIDKeyboard.hidKeycode(macKeyCode: event.keyCode) else { return false }
    // Android repeats held HID keys. Replaying the same report changes nothing.
    guard !pressedKeys.contains(key) else { return true }
    pressedKeys.append(key)
    modifiers = Self.modifiers(for: event)
    flush()
    return true
  }

  func handleKeyUp(with event: NSEvent) -> Bool {
    guard created, let key = HIDKeyboard.hidKeycode(macKeyCode: event.keyCode),
          let index = pressedKeys.firstIndex(of: key) else { return false }
    pressedKeys.remove(at: index)
    modifiers = Self.modifiers(for: event)
    flush()
    return true
  }

  func handleFlagsChanged(with event: NSEvent) {
    let next = Self.modifiers(for: event)
    guard created, next != modifiers else { return }
    // Injectors can wrap each literal character in Option or Shift. Wait
    // for a real key down to carry those modifiers, but still send releases.
    if modifiers == 0, pressedKeys.isEmpty, !event.modifierFlags.contains(.control),
       let cg = event.cgEvent, cg.getIntegerValueField(.eventSourceUnixProcessID) > 0 { return }
    modifiers = next
    flush()
  }

  private static func modifiers(for event: NSEvent) -> UInt8 {
    // Command stays on the Mac.
    var result: UInt8 = 0
    let flags = event.modifierFlags
    if flags.contains(.control) { result |= 0x01 }
    if flags.contains(.shift) { result |= 0x02 }
    if flags.contains(.option) { result |= 0x04 }
    return result
  }

  private func flush() {
    sink(.uhidInput(id: deviceID, data: HIDKeyboard.makeReport(modifiers: modifiers, keycodes: pressedKeys)))
  }
}
