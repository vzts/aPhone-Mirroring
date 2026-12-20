import XCTest
@testable import ADBKit

final class PhoneTouchTests: XCTestCase {
  /// Run the actual on-device filter with a touchpad, a proximity sensor and
  /// a touchscreen. Only the start of a contact may produce output.
  func testFirstTouchFilter() throws {
    let shell = Process()
    shell.executableURL = URL(fileURLWithPath: "/bin/sh")
    let inputs = #"""
    getevent() {
      case "$1" in
        -lp) cat <<'DEVICES'
    add device 1: /dev/input/event7
      name: "sec_touchpad"
      ABS_MT_TRACKING_ID
    add device 2: /dev/input/event8
      name: "sec_touchproximity"
      INPUT_PROP_DIRECT
    add device 3: /dev/input/event6
      name: "sec_touchscreen"
      ABS_MT_TRACKING_ID
      INPUT_PROP_DIRECT
    DEVICES
          ;;
        -ql)
          if [ "$2" = /dev/input/event6 ]; then
            echo "EV_ABS ABS_MT_POSITION_X 00000123"
            echo "EV_ABS ABS_MT_TRACKING_ID ffffffff"
            [ "$contact" = down ] || return
          fi
          echo "EV_ABS ABS_MT_TRACKING_ID 00000000"
          echo "EV_ABS ABS_MT_TRACKING_ID 00000001"
          ;;
      esac
    }
    """#
    shell.arguments = ["-c", inputs + "\nfor contact in up down; do\n" + ADBClient.firstTouchCommand + "\ndone"]
    let output = Pipe()
    shell.standardOutput = output
    try shell.run()
    let result = output.fileHandleForReading.readDataToEndOfFile()
    shell.waitUntilExit()
    XCTAssertEqual(shell.terminationStatus, 0)
    XCTAssertEqual(String(decoding: result, as: UTF8.self), "T\n")
  }
}
