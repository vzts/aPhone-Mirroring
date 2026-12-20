import Foundation

/// The phone's internet transport. Android often keeps a cellular network
/// connected for IMS and handoff while the VPN is actually using Wi-Fi.
public enum PhoneNetwork: Sendable, Equatable {
  case wifi, cellular, ethernet

  private static func transport(_ value: Substring) -> Self? {
    let names = value.split(separator: "|")
    // A VPN can advertise multiple transports during handoff. Let the
    // default network break that tie instead of assuming cellular.
    let matches = [("WIFI", Self.wifi), ("CELLULAR", .cellular), ("ETHERNET", .ethernet)]
      .filter { names.contains(Substring($0.0)) }
    return matches.count == 1 ? matches[0].1 : nil
  }

  static func parse(_ summary: String) -> Self? {
    var active: Int?
    var networks: [Int: Self] = [:]
    for line in summary.split(whereSeparator: \.isNewline) {
      let fields = line.split(whereSeparator: \.isWhitespace)
      guard fields.count == 2 else { continue }
      switch fields[0] {
      case "vpn":
        if let vpn = transport(fields[1]) { return vpn }
      case "default":
        active = Int(fields[1])
      case "dev":
        let name = fields[1]
        if name.hasPrefix("wlan") || name.hasPrefix("wifi") { return .wifi }
        if name.hasPrefix("eth") { return .ethernet }
        if ["rmnet", "ccmni", "pdp", "wwan", "v4-rmnet"].contains(where: name.hasPrefix) {
          return .cellular
        }
      default:
        if let id = Int(fields[0]) { networks[id] = transport(fields[1]) }
      }
    }
    return active.flatMap { networks[$0] }
  }
}

public extension ADBClient {
  func tailscaleNetwork(serial: String) async throws -> PhoneNetwork? {
    // Extract just network IDs and transport names on Android. Never move
    // the full connectivity dump (including SSIDs) through the tunnel.
    let filter = #"""
      sed -nE 's/^Active default network: ([0-9]+).*/default \1/p; /^ *NetworkAgentInfo/ { s/.*VPN:com\.tailscale\.ipn[} ].*Transports: ([A-Z_|]+).*/vpn \1/p; s/.*network\{([0-9]+)\}.*Transports: ([A-Z_|]+).*/\1 \2/p; }'
      """#
    // The focused dump includes VPN transports but may omit the default
    // network. Only request the full report on an ambiguous or missing VPN.
    let networks = try await shell("dumpsys connectivity networks | " + filter, serial: serial)
    if let network = PhoneNetwork.parse(networks) { return network }
    let summary = try await shell("dumpsys connectivity | " + filter, serial: serial)
    if let network = PhoneNetwork.parse(summary) { return network }
    // Older Android builds format the dump differently. Route lookups
    // consult the kernel locally and send no packets to the test addresses.
    let route = try await shell(#"""
      (ip -4 route get 192.0.2.1 uid 1000; ip -6 route get 2001:db8::1 uid 1000) 2>/dev/null | grep -oE 'dev [a-zA-Z0-9_-]+'
      """#, serial: serial)
    return PhoneNetwork.parse(route)
  }
}
