import Darwin
import Foundation

/// The Mac's ARP table: which hardware (MAC) address answers for an IPv4
/// address on the local network. A remembered address can later belong to
/// another device (DHCP hands it out again), so a phone is looked for there
/// only while its hardware address is still the one seen before. Android
/// randomizes the MAC per Wi-Fi network but keeps it for that network
/// (persistent randomization, the default for saved WPA networks).
public enum ARPTable {
  /// The hardware address at `host` right now ("06:4d:65:d7:ea:da"), after a
  /// quick knock so the table entry is fresh; nil when nothing answers or the
  /// address isn't on this network.
  public static func hardwareAddress(of host: String) async -> String? {
    guard let address = try? ADBPortFinder.ipv4Address(host),
          await ADBPortFinder.isReachable(address)
    else { return nil }
    let ip = ipString(address.sin_addr)
    // macOS 27 hands an empty table to processes it doesn't trust with
    // neighbors' hardware addresses (command-line tools built here, even arp(8)
    // run by them). The app reads it. Empty means nil: not verified, not swept.
    let found = entries()[ip]
    print("[wireless] \(ip) is at \(found ?? "a hardware address this process can't read")")
    return found
  }

  /// IPv4 address → hardware address, for every complete entry.
  static func entries() -> [String: String] {
    var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_FLAGS, RTF_LLINFO]
    var size = 0
    guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return [:] }
    var buffer = [UInt8](repeating: 0, count: size)
    guard sysctl(&mib, UInt32(mib.count), &buffer, &size, nil, 0) == 0 else { return [:] }
    return parse(Array(buffer.prefix(size)))
  }

  /// Parses a `NET_RT_FLAGS`/`RTF_LLINFO` dump: each message is an
  /// `rt_msghdr`, then a `sockaddr_inarp`, then a `sockaddr_dl` (as arp(8)).
  static func parse(_ buffer: [UInt8]) -> [String: String] {
    let headerSize = MemoryLayout<rt_msghdr>.size
    var result: [String: String] = [:]
    var offset = 0
    while offset + headerSize <= buffer.count {
      let length = Int(buffer[offset]) | Int(buffer[offset + 1]) << 8   // rtm_msglen
      guard length >= headerSize, offset + length <= buffer.count else { break }
      let end = offset + length
      let inet = offset + headerSize
      if inet + 8 <= end, buffer[inet + 1] == UInt8(AF_INET) {
        let ip = "\(buffer[inet + 4]).\(buffer[inet + 5]).\(buffer[inet + 6]).\(buffer[inet + 7])"
        let link = inet + roundUp(Int(buffer[inet]))
        // sockaddr_dl: len, family, index (2), type, nlen, alen, slen, data.
        if link + 8 <= end, buffer[link + 1] == UInt8(AF_LINK) {
          let nameLength = Int(buffer[link + 5]), addressLength = Int(buffer[link + 6])
          let start = link + 8 + nameLength
          if addressLength == 6, start + 6 <= end {
            result[ip] = format(Array(buffer[start..<start + 6]))
          }
        }
      }
      offset = end
    }
    return result
  }

  /// "06:4d:65:d7:ea:da"; lower case, two digits each, so addresses compare as strings.
  public static func format(_ bytes: [UInt8]) -> String {
    bytes.map { String(format: "%02x", $0) }.joined(separator: ":")
  }

  /// Socket addresses in routing messages are padded to 4 bytes.
  private static func roundUp(_ length: Int) -> Int {
    length > 0 ? 1 + ((length - 1) | 3) : 4
  }

  private static func ipString(_ address: in_addr) -> String {
    withUnsafeBytes(of: address.s_addr) { $0.map(String.init).joined(separator: ".") }   // network order
  }
}
