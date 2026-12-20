import Foundation
import SharedModels

/// 갤럭시에서 잠금 때 파일 전송을 끄면 무선 디버깅도 함께 멈출 수 있습니다.
/// USB를 쓰고 있거나 상태를 읽지 못한 경우에는 변경을 제안하지 않습니다.
public enum GalaxyUSB {
  public static let inspect = """
    settings get global adb_wifi_enabled
    getprop sys.usb.config
    dumpsys usb | sed -n '/^    handler={/,/^    }/p'
    """
  public static let useCharging = "svc usb setScreenUnlockedFunctions"

  public static func canOffer(_ device: Device, status: String) -> Bool {
    guard device.isSamsung, device.transport == .wifi, device.state == .online,
          device.androidSDK >= 30 else { return false }
    let lines = status.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
    guard lines.count > 2, lines[0] == "1", lines[2] == "handler={", lines.last == "}",
          !lines.contains("screen_locked=true"), !lines.contains("connected=true"),
          !lines.contains("host_connected=true"), !lines.contains("current_functions_applied=false"),
          lines.contains("screen_locked=false"), lines.contains("connected=false"),
          lines.contains("host_connected=false"), lines.contains("current_functions_applied=true"),
          let start = lines.firstIndex(of: "screen_unlocked_functions=["),
          let end = lines[start...].firstIndex(of: "]") else { return false }
    let defaults = Set(lines[(start + 1)..<end])
    let current = Set(lines[1].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
    guard current.isSubset(of: ["mtp", "ptp", "conn_gadget", "adb"]),
          defaults.isSubset(of: ["MTP", "PTP", "0x400000"]) else { return false }
    return (defaults.contains("MTP") && current.contains("mtp"))
      || (defaults.contains("PTP") && current.contains("ptp"))
  }
}
