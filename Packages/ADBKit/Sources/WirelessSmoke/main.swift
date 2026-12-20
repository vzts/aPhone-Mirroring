import ADBKit
import Foundation

// Finds a phone's wireless debugging port without mDNS and connects to it,
// the way the app does when a paired phone doesn't announce itself:
//   swift run wireless-smoke <host> [--find-only] [--adb <path>]
// `--arp` prints the hardware address the Mac sees at <host> and stops (macOS
// may hide it from command-line tools; the app can read it).
setvbuf(stdout, nil, _IOLBF, 0)
let args = Array(CommandLine.arguments.dropFirst())
guard let host = args.first, !host.hasPrefix("-") else {
  print("usage: wireless-smoke <host> [--find-only | --arp] [--adb <path>]")
  exit(2)
}
if args.contains("--arp") {
  print("\(host) is at \(await ARPTable.hardwareAddress(of: host) ?? "nothing")")
  exit(0)
}
let findOnly = args.contains("--find-only")
var adbPath = "/Applications/aPhone Mirroring.app/Contents/Resources/adb"
if let i = args.firstIndex(of: "--adb"), i + 1 < args.count { adbPath = args[i + 1] }

let started = Date()
func elapsed() -> String { String(format: "%.1fs", Date().timeIntervalSince(started)) }

do {
  print("looking for adb on \(host)…")
  guard let match = try await ADBPortFinder.find(host: host) else {
    print("no adb port on \(host) (\(elapsed()))")
    exit(1)
  }
  print("found \(match.service) on \(host):\(match.port) (\(elapsed()))")
  if findOnly { exit(0) }
  let wireless = ADBWirelessClient(adbBinary: URL(fileURLWithPath: adbPath))
  let connector = UnannouncedConnector(
    findPort: { _ in match },
    connect: { try await wireless.connect(host: $0, port: $1) },
    disconnect: { try? await wireless.disconnect(host: $0, port: $1) },
    devices: { try await ADBClient().listDevices() }
  )
  let serial = try await connector.connect(host: host)
  print("online as \(serial) (\(elapsed()))")
  for device in try await ADBClient().listDevices() {
    print("  \(device.id)  \(device.state.rawValue)")
  }
} catch {
  print("failed: \(error) (\(elapsed()))")
  exit(1)
}
