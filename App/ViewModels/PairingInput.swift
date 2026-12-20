import DeviceDiscovery
import Foundation

/// A pairing code belongs to a single advertisement, including its address
/// and short-lived port. Never carry a partially typed code to another phone.
struct PairingInput {
  private(set) var selected: WirelessEndpoint?
  var code = ""

  mutating func update(_ endpoints: [WirelessEndpoint]) {
    if let selected, endpoints.contains(selected) { return }
    select(endpoints.count == 1 ? endpoints.first : nil)
  }

  mutating func select(_ endpoint: WirelessEndpoint?) {
    guard selected != endpoint else { return }
    code = ""
    selected = endpoint
  }

  /// Convert decimal digits from localized keyboards to the ASCII format adb accepts.
  static func digits(_ text: String) -> String {
    text.unicodeScalars.compactMap { scalar in
      guard scalar.properties.numericType == .decimal, let value = Character(scalar).wholeNumberValue else { return nil }
      return String(value)
    }.joined()
  }
}
