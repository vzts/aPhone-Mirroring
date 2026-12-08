import Combine
import Foundation
import ADBKit
import DeviceDiscovery
import SharedModels

/// Wireless pairing flow behind the Connect window: QR pairing (auto), pairing
/// code, and manual IP. After a successful pair it waits for adb's mDNS
/// auto-connect, trusts the resulting serial so Mirror opens on its own, and
/// only falls back to an explicit `adb connect` if the phone never shows up —
/// at the port it announced, or, when it announced none, at the one
/// `ADBPortFinder` finds. While the window is open it also looks for phones
/// paired before that are on the network without announcing themselves.
@MainActor
final class PairingModel: ObservableObject {
  enum Phase: Equatable {
    case idle
    case working(String)
    case succeeded(String)
    case failed(String)

    var isWorking: Bool { if case .working = self { return true } else { return false } }
  }

  @Published private(set) var phase: Phase = .idle
  @Published private(set) var qrName = PairingModel.newQRName()
  @Published private(set) var qrPassword = PairingModel.newQRPassword()

  let browser = WirelessBrowser()
  private let wireless: ADBWirelessClient
  private let adb = ADBClient()
  private let connector: UnannouncedConnector
  /// Looks again and again while the window is open, so odd ports only.
  private let rescueConnector: UnannouncedConnector
  private let knownPhones = KnownWirelessPhones()
  /// Addresses whose hardware address was read this session.
  private var rememberedHosts: Set<String> = []
  private var rescue: WirelessRescue!
  /// Between start() and stop(): the Connect window is open.
  private var isActive = false
  private var browserSink: AnyCancellable?
  private var qrPairingStarted = false
  /// Paired, but the phone took no connection; it connects as soon as it
  /// announces itself (after Wireless debugging is turned off and on).
  private var pairedHostAwaitingPhone: String?

  init(wireless: ADBWirelessClient = ResourceLocator.wirelessClient()) {
    self.wireless = wireless
    connector = UnannouncedConnector(wireless: wireless, adb: adb)
    rescueConnector = UnannouncedConnector(wireless: wireless, adb: adb, options: .init(includeEvenPorts: false))
    rescue = WirelessRescue(environment: .init(
      phones: { [weak self] in self?.knownPhones.phones ?? [] },
      announcedHosts: { [weak self] in Set(self?.connectEndpoints.map(\.host) ?? []) },
      isBusy: { [weak self] in
        guard let self else { return true }
        if self.phase.isWorking { return true }
        return await self.onlineSerials().isEmpty == false
      },
      hardwareAddress: { await ARPTable.hardwareAddress(of: $0) },
      connect: { [weak self] host in
        guard let self else { throw CancellationError() }
        print("[wireless] looking for adb on \(host)")
        return try await self.rescueConnector.connect(host: host)
      }
    ))
    browserSink = browser.objectWillChange.sink { [weak self] _ in
      // WirelessBrowser publishes before it mutates; look at the new value next turn.
      DispatchQueue.main.async { self?.browserChanged() }
      self?.objectWillChange.send()
    }
  }

  /// Phones announcing where to connect. A debug build can be told to ignore
  /// them (`-DMIgnoreConnectService YES`) to try the paths taken without them.
  private var connectEndpoints: [WirelessEndpoint] {
    #if DEBUG
    if UserDefaults.standard.bool(forKey: "DMIgnoreConnectService") { return [] }
    #endif
    return browser.connectableDevices
  }

  /// Online adb serials (in that debug mode, leaving out the ones adb found over mDNS).
  private func onlineSerials() async -> [String] {
    var online = (try? await adb.listDevices())?.filter { $0.state == .online }.map(\.id) ?? []
    #if DEBUG
    if UserDefaults.standard.bool(forKey: "DMIgnoreConnectService") {
      online.removeAll { $0.hasSuffix("._adb-tls-connect._tcp") }
    }
    #endif
    return online
  }

  var qrPayload: String { "WIFI:T:ADB;S:\(qrName);P:\(qrPassword);;" }

  /// Phones currently showing "Pair device with pairing code".
  var codeCandidates: [WirelessEndpoint] {
    browser.pairingCandidates.filter { $0.serviceName != qrName }
  }

  func start() {
    isActive = true
    browser.start()
    #if DEBUG
    // `-DMSimulatePairedHost <ip>`: carry on as if that phone just paired.
    if let host = UserDefaults.standard.string(forKey: "DMSimulatePairedHost"), !phase.isWorking {
      run(pairHost: host, pair: {})
      return
    }
    #endif
    startRescue()
  }

  private func startRescue() {
    guard isActive else { return }
    rescue.start { [weak self] serial, host in self?.rescued(serial: serial, host: host) }
  }

  func stop() {
    isActive = false
    browser.stop()
    rescue.stop()
  }

  /// Phones were paired here before, so the idle line can say what to do
  /// when one doesn't come back.
  var hasPairedBefore: Bool { !knownPhones.phones.isEmpty }

  func regenerateQR() {
    qrName = Self.newQRName()
    qrPassword = Self.newQRPassword()
    qrPairingStarted = false
    pairedHostAwaitingPhone = nil
    if case .failed = phase { phase = .idle }
  }

  func clearStatus() {
    if !phase.isWorking { phase = .idle }
  }

  // MARK: flows

  func pair(_ endpoint: WirelessEndpoint, code: String) {
    guard !phase.isWorking else { return }
    run(pairHost: endpoint.host) {
      try await self.wireless.pair(host: endpoint.host, port: endpoint.port, code: code)
    }
  }

  func connectManually(host: String, port: Int, code: String) {
    guard !phase.isWorking else { return }
    if code.isEmpty {
      phase = .working(String(localized: "Connecting…"))
      Task {
        do {
          try await wireless.connect(host: host, port: port)
          SessionCoordinator.shared.trustDevice("\(host):\(port)")
          remember(host)
          phase = .succeeded(await SessionCoordinator.shared.phonePaired(serial: "\(host):\(port)"))
        } catch {
          phase = .failed(Self.describe(error))
        }
      }
    } else {
      run(pairHost: host) {
        try await self.wireless.pair(host: host, port: port, code: code)
      }
    }
  }

  private func browserChanged() {
    rememberAnnouncedPhones()
    if let host = pairedHostAwaitingPhone, !phase.isWorking,
       connectEndpoints.contains(where: { $0.host == host }) {
      // The phone that paired but took no connection is announcing itself now.
      pairedHostAwaitingPhone = nil
      run(pairHost: host, pair: nil)
      return
    }
    guard !qrPairingStarted, !phase.isWorking,
          let match = browser.pairingCandidates.first(where: { $0.serviceName == qrName })
    else { return }
    qrPairingStarted = true
    run(pairHost: match.host) {
      try await self.wireless.pair(host: match.host, port: match.port, code: self.qrPassword)
    }
  }

  /// Where trusted phones announce themselves, for when they someday don't.
  private func rememberAnnouncedPhones() {
    for endpoint in connectEndpoints where endpoint.kind == .tlsConnect
      && SessionCoordinator.shared.isTrusted("\(endpoint.serviceName)._adb-tls-connect._tcp")
      && !rememberedHosts.contains(endpoint.host) {
      rememberedHosts.insert(endpoint.host)
      remember(endpoint.host)
    }
  }

  /// Our phone is at `host` right now (it paired, connected, or announced
  /// itself): keep the address with the hardware address answering there.
  /// In the background: reading it can take a moment, and mirroring needn't wait.
  private func remember(_ host: String) {
    Task {
      let mac = await ARPTable.hardwareAddress(of: host)
      print("[wireless] remembering \(host) at \(mac ?? "an unknown hardware address")")
      knownPhones.record(host: host, hardwareAddress: mac)
    }
  }

  /// `pair` nil: already paired, just connect.
  private func run(pairHost: String, pair: (() async throws -> Void)?) {
    phase = .working(pair == nil ? String(localized: "Connecting…") : String(localized: "Pairing…"))
    rescue.stop()
    Task {
      do {
        if let pair {
          try await pair()
          phase = .working(String(localized: "Paired. Connecting…"))
        }
        pairedHostAwaitingPhone = nil
        let serial = try await finishPairing(host: pairHost)
        remember(pairHost)
        phase = .succeeded(await SessionCoordinator.shared.phonePaired(serial: serial))
      } catch {
        qrPairingStarted = false
        if (error as? ADBWirelessClient.WirelessError) == .notListening {
          pairedHostAwaitingPhone = pairHost
          remember(pairHost)
        }
        phase = .failed(Self.describe(error))
        startRescue()
      }
    }
  }

  /// A phone paired before turned up without announcing itself.
  private func rescued(serial: String, host: String) {
    trust(serial)
    // Its hardware address was just matched; this moves it to the front.
    knownPhones.record(host: host, hardwareAddress: nil)
    Task { phase = .succeeded(await SessionCoordinator.shared.phonePaired(serial: serial)) }
  }

  private func trust(_ serial: String) {
    SessionCoordinator.shared.trustDevice(serial)
  }

  /// adb auto-connects freshly paired phones over mDNS within a second or two.
  /// Trust whatever serial that produces; connect by hand only if it doesn't.
  /// Waits 4 s: a phone that hasn't announced itself by then (Android 16, see
  /// ADBPortFinder) usually never will. Returns the serial it came online as.
  private func finishPairing(host: String) async throws -> String {
    for _ in 0..<8 {
      if let endpoint = connectEndpoints.first(where: { $0.host == host }) {
        let mdnsSerial = "\(endpoint.serviceName)._adb-tls-connect._tcp"
        let ipSerial = "\(endpoint.host):\(endpoint.port)"
        SessionCoordinator.shared.trustDevice(mdnsSerial)
        SessionCoordinator.shared.trustDevice(ipSerial)
        let online = (try? await adb.listDevices())?.filter { $0.state == .online }.map(\.id) ?? []
        if online.contains(mdnsSerial) { return mdnsSerial }
        if online.contains(ipSerial) { return ipSerial }
        if let other = online.first(where: { $0.hasPrefix(endpoint.serviceName) }) { return other }
      }
      try await Task.sleep(nanoseconds: 500_000_000)
    }
    if let endpoint = connectEndpoints.first(where: { $0.host == host }) {
      try await wireless.connect(host: endpoint.host, port: endpoint.port)
      return "\(endpoint.host):\(endpoint.port)"
    }
    // Paired, but the phone never announced where to connect (Android 16's
    // adbd can fail to; see ADBPortFinder). Find the port ourselves.
    print("[wireless] \(host) paired but announced no connect port — looking for it")
    phase = .working(String(localized: "Paired. Looking for your phone on this network…"))
    let serial = try await connector.connect(host: host)
    trust(serial)
    return serial
  }

  // MARK: helpers

  private static func newQRName() -> String { "aPhone-\(Int.random(in: 1000...9999))" }
  private static func newQRPassword() -> String { String(format: "%06d", Int.random(in: 0..<1_000_000)) }

  static func describe(_ error: Error) -> String {
    guard let err = error as? ADBWirelessClient.WirelessError else { return error.localizedDescription }
    switch err {
    case .missingMDNS: return String(localized: "No wireless ADB service found on this network.")
    case .pairingTimeout: return String(localized: "Pairing timed out — keep the pair screen open on the device.")
    case .pairingInvalidCode: return String(localized: "Wrong pairing code — try again.")
    case .pairingSwitchFailed: return String(localized: "Device rejected the pairing.")
    case .connectUnverified: return String(localized: "Device is not authorized — accept the prompt on Android.")
    case .unreachable: return String(localized: "Couldn't reach the phone — check the IP address and port on its Wireless debugging screen.")
    case .notListening: return String(localized: "Your phone isn't taking connections. On your phone, turn Wireless debugging off and on again.")
    case .addressInvalid(let s): return String(localized: "Invalid address: \(s)")
    case .adbMissing: return String(localized: "Bundled adb is missing — reinstall \(AppInfo.name).")
    case .adb(let s): return s.isEmpty ? String(localized: "adb returned an unknown error.") : s
    }
  }
}

extension WirelessEndpoint {
  /// "adb-R3CW607FSQR-JIrYSJ" → "R3CW607FSQR"; anything else unchanged.
  var deviceSerialHint: String {
    let parts = serviceName.split(separator: "-")
    if parts.count >= 3, parts.first == "adb" { return String(parts[1]) }
    return serviceName
  }
}
