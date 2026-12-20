import Foundation

extension ADBClient {
  /// scrcpy injects above the kernel input layer. Listen only to direct
  /// multitouch panels (the emulator's primary panel lacks INPUT_PROP_DIRECT).
  /// Filter on Android so neither coordinates nor key events cross ADB.
  /// A new tracking ID means contact; ffffffff is a lift.
  static let firstTouchCommand = #"""
    for panel in $(getevent -lp 2>/dev/null | awk '
      /^add device/ { path=$4; mt=0; direct=0 }
      /"virtio_input_multi_touch_1"|INPUT_PROP_DIRECT/ { direct=1 }
      /ABS_MT_TRACKING_ID/ { mt=1 }
      direct && mt && path ~ /^\/dev\/input\/event[0-9]+$/ { print path; path="" }
    '); do
      getevent -ql "$panel" 2>/dev/null | awk '
        $2=="ABS_MT_TRACKING_ID" && $3!="ffffffff" { print "T"; exit }
      ' &
    done
    wait
    """#

  /// One signal per handoff. Closing the shell also stops any other panels.
  func waitForPhoneTouch(serial: String) async -> Bool {
    guard !Task.isCancelled, let stream = try? await openShell(Self.firstTouchCommand, serial: serial)
    else { return false }
    defer { stream.close() }
    return (try? await stream.readExact(1)) == Data("T".utf8)
  }
}
