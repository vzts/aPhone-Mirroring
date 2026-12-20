import ADBKit
import Foundation

// Prints what PhoneNotificationWatcher reports for one phone, to check the
// notification bridge against a real phone or an emulator:
//   swift run notification-smoke <serial>
setvbuf(stdout, nil, _IOLBF, 0)
guard CommandLine.arguments.count == 2, let serial = CommandLine.arguments.last, !serial.isEmpty else {
  print("usage: notification-smoke <serial>")
  exit(2)
}
let adb = ADBClient()
do {
  _ = try await ADBClient.selectDevice(adb.listDevices(), serial: serial)
} catch {
  print("Cannot watch notifications: \(error.localizedDescription)")
  exit(1)
}
let watcher = PhoneNotificationWatcher(adb: adb, serial: serial) { change in
  switch change {
  case .posted(let n, let isUpdate):
    print("\(isUpdate ? "updated" : "posted") \(n.packageName) | \(n.title) | \(n.text.replacingOccurrences(of: "\n", with: "⏎"))")
  case .removed(let key):
    print("removed \(key)")
  }
}
print("watching \(serial)")
await watcher.run()
