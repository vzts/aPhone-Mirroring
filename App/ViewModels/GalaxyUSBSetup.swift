import AppKit
import DeviceDiscovery
import SharedModels
import ADBKit

extension SessionCoordinator {
  /// 같은 휴대폰에 새 IP나 포트가 생겨도 한 번만 묻습니다.
  func checkGalaxyUSB(_ device: Device, window: NSWindow?, manual: Bool = false) {
    guard device.isSamsung, device.androidSDK >= 30, device.state == .online, device.transport == .wifi, let window,
          let id = monitor?.phoneKey(device.id) else { return }
    let key = "wireless.usbPrompt.\(id)"
    guard manual || !UserDefaults.standard.bool(forKey: key) else { return }
    Task { [weak window] in
      let client = ADBClient()
      let status = try? await client.shell(GalaxyUSB.inspect, serial: device.id)
      guard let window, window.isVisible, window.attachedSheet == nil,
            monitor?.phoneKey(device.id) == id else { return }
      guard GalaxyUSB.canOffer(device, status: status ?? "") else {
        if manual { showUSBHelp(window) }
        return
      }
      let alert = NSAlert()
      alert.messageText = String(localized: "Keep Wi-Fi connected when this Galaxy locks?")
      alert.informativeText = device.displayName + "\n\n" + String(localized: "This changes Default USB configuration to Charging phone only. For cable transfers, select Transferring files / Android Auto when you plug in. If the connection drops now, turn Wireless debugging off and on once.")
      alert.addButton(withTitle: String(localized: "Use Charging phone only"))
      alert.addButton(withTitle: String(localized: "Cancel"))
      let choice = await alert.beginSheetModal(for: window)
      guard window.isVisible, monitor?.phoneKey(device.id) == id else { return }
      if choice == .alertSecondButtonReturn {
        UserDefaults.standard.set(true, forKey: key)
        return
      }
      guard choice == .alertFirstButtonReturn else { return }
      // 사용자가 선택하는 사이 케이블을 연결하거나 USB 모드를 바꿨을 수 있습니다.
      guard let latest = try? await client.shell(GalaxyUSB.inspect, serial: device.id),
            window.isVisible, monitor?.phoneKey(device.id) == id, GalaxyUSB.canOffer(device, status: latest) else {
        showUSBHelp(window)
        return
      }
      // 적용 직후 ADB 연결 자체가 끊길 수 있어 성공 여부는 다음 연결에서 다시 확인합니다.
      let response = try? await client.shell(GalaxyUSB.useCharging, serial: device.id)
      if let response, !response.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        showUSBHelp(window)
      }
    }
  }

  private func showUSBHelp(_ window: NSWindow) {
    guard window.isVisible, window.attachedSheet == nil else { return }
    let alert = NSAlert()
    alert.messageText = String(localized: "If your Galaxy disconnects when locked, select Charging phone only in Developer options › Default USB configuration.")
    alert.beginSheetModal(for: window, completionHandler: nil)
  }
}
