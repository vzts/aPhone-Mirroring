import Combine
import AppKit
import Network
import Foundation
import ADBKit
import DeviceDiscovery
import SharedModels

/// 연결 창에서 새 휴대폰을 등록하고 이미 등록한 휴대폰을 다시 찾습니다.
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
  private struct QR {
    let name = "aPhone-" + UUID().uuidString.prefix(12)
    let password = String(format: "%06d", Int.random(in: 0..<1_000_000))
  }
  @Published private var qr = QR()

  private let browser = WirelessBrowser()
  private let wireless: ADBWirelessClient
  private let adb = ADBClient()
  private let connector: UnannouncedConnector
  /// Looks again and again while the window is open, so odd ports only.
  private let rescueConnector: UnannouncedConnector
  private let knownPhones = KnownWirelessPhones()
  private var announced = Set<WirelessEndpoint>()
  private var wakeObserver: AnyCancellable?
  private var pathMonitor: NWPathMonitor?
  private var lastPath: NWPath?
  private var refreshTask: Task<Void, Never>?
  private var pairingTask: Task<Void, Never>?
  /// Between start() and stop(): the Connect window is open.
  private var isActive = false
  private var browserSink: AnyCancellable?
  private var qrPairingStarted = false
  /// Paired, but the phone took no connection; it connects as soon as it
  /// announces itself (after Wireless debugging is turned off and on).
  private var pairedHostAwaitingPhone: String?

  init(wireless: ADBWirelessClient = ResourceLocator.wireless) {
    self.wireless = wireless
    connector = UnannouncedConnector(wireless: wireless, adb: adb)
    rescueConnector = UnannouncedConnector(wireless: wireless, adb: adb, options: .init(includeEvenPorts: false))
    browserSink = browser.$endpoints.dropFirst().removeDuplicates().sink { [weak self] _ in
      // WirelessBrowser publishes before it mutates; look at the new value next turn.
      DispatchQueue.main.async { self?.browserChanged() }
      self?.objectWillChange.send()
    }
  }

  private lazy var rescue = makeRescue()

  private func makeRescue() -> WirelessRescue {
    WirelessRescue(environment: .init(
      phones: { [weak self] in self?.knownPhones.phones ?? [] },
      // adb는 무선 디버깅 주소에만 스스로 연결합니다. TCP 디버깅(`_adb._tcp`) 주소는 직접 연결합니다.
      announcedHosts: { [weak self] in
        Set(self?.connectEndpoints.filter { $0.kind == .tlsConnect }.map(\.host) ?? [])
      },
      isBusy: { [weak self] in
        guard let self else { return true }
        if !self.isActive || self.phase.isWorking { return true }
        if SessionCoordinator.shared.monitor?.waitingForInitialDiscovery == true { return true }
        return await self.onlineSerials()?.isEmpty != true
      },
      hardwareAddress: { await ARPTable.hardwareAddress(of: $0) },
      connect: { [weak self] host in
        guard let self else { throw CancellationError() }
        return try await self.rescueConnector.connect(host: host)
      },
      endpoints: { [weak self] in self?.connectEndpoints ?? [] },
      trusted: { SessionCoordinator.shared.isTrusted($0) },
      direct: { [weak self] host, port, serial in
        guard let self, self.isActive, !self.phase.isWorking else { throw CancellationError() }
        return try await self.connector.connectOnline(host: host, port: port, announcedSerial: serial)
      }
    ))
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
  private func onlineSerials() async -> [String]? {
    guard let devices = try? await adb.listDevices(), !Task.isCancelled else { return nil }
    var online = devices.filter { $0.state == .online }.map(\.id)
    // A saved VPN transport can remain in adb after relaunch, awaiting
    // verification. It must not block recovery of a local Wi-Fi connection.
    if let mobile = MobileMirroring.shared.phone,
       SessionCoordinator.shared.monitor?.devices.contains(where: { $0.id == mobile.serial && $0.state == .online }) != true {
      online.removeAll { $0 == mobile.serial }
    }
    #if DEBUG
    if UserDefaults.standard.bool(forKey: "DMIgnoreConnectService") {
      online.removeAll { $0.hasSuffix("._adb-tls-connect._tcp") }
    }
    #endif
    return online
  }

  var qrPayload: String { "WIFI:T:ADB;S:\(qr.name);P:\(qr.password);;" }

  /// Phones currently showing "Pair device with pairing code".
  var codeCandidates: [WirelessEndpoint] {
    browser.pairingCandidates.filter { $0.serviceName != qr.name }
  }

  func start() {
    guard !isActive else { return }
    isActive = true
    browser.start()
    wakeObserver = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
      .sink { [weak self] _ in Task { @MainActor in self?.networkChanged() } }
    let monitor = NWPathMonitor()
    pathMonitor = monitor
    monitor.pathUpdateHandler = { [weak self, weak monitor] path in
      Task { @MainActor in
        guard let self, let monitor, self.pathMonitor === monitor else { return }
        defer { self.lastPath = path }
        guard let last = self.lastPath, last != path, path.status == .satisfied else { return }
        self.networkChanged()
      }
    }
    monitor.start(queue: .main)
    #if DEBUG
    // `-DMSimulatePairedHost <ip>`: carry on as if that phone just paired.
    if let host = UserDefaults.standard.string(forKey: "DMSimulatePairedHost"), !phase.isWorking {
      run(pairHost: host, pair: {})
      return
    }
    #endif
    startRescue()
  }

  private func networkChanged() {
    refreshTask?.cancel()
    refreshTask = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(400))
      guard !Task.isCancelled else { return }
      self?.retry()
    }
  }

  func retry() {
    guard isActive, !phase.isWorking else { return }
    clearStatus()
    announced.removeAll()
    browser.stop()
    browser.start()
    startRescue()
  }

  private func startRescue() {
    guard isActive, !phase.isWorking, hasPairedBefore || !announced.isEmpty else { return }
    rescue.start { [weak self] serial, host in self?.rescued(serial: serial, host: host) }
  }

  func stop() {
    isActive = false
    wakeObserver = nil
    pathMonitor?.cancel()
    pathMonitor = nil
    lastPath = nil
    refreshTask?.cancel()
    refreshTask = nil
    pairingTask?.cancel()
    pairingTask = nil
    announced.removeAll()
    pairedHostAwaitingPhone = nil
    qrPairingStarted = false
    phase = .idle
    browser.stop()
    rescue.stop()
  }

  /// Phones were paired here before, so the idle line can say what to do
  /// when one doesn't come back.
  var hasPairedBefore: Bool { !knownPhones.phones.isEmpty }

  func regenerateQR() {
    guard !phase.isWorking else { return }
    qr = QR()
    qrPairingStarted = false
    pairedHostAwaitingPhone = nil
    if case .failed = phase { phase = .idle }
  }

  func clearStatus() {
    if !phase.isWorking { phase = .idle }
  }

  // MARK: flows

  func pair(_ endpoint: WirelessEndpoint, code: String) {
    guard isActive, !phase.isWorking, codeCandidates.contains(endpoint) else { return }
    run(pairHost: endpoint.host) {
      try await self.wireless.pair(host: endpoint.host, port: endpoint.port, code: code)
    }
  }

  func connectManually(host: String, port: Int, code: String) {
    guard isActive, !phase.isWorking else { return }
    if code.isEmpty {
      phase = .working(String(localized: "Connecting…"))
      rescue.stop()
      pairingTask = Task {
        do {
          let serial = try await connector.connectOnline(host: host, port: port)
          try Task.checkCancellation()
          trust(serial)
          remember(host, port: port)
          await finishConnection(serial)
        } catch {
          guard !Task.isCancelled else { return }
          phase = .failed(Self.describe(error))
          startRescue()
        }
      }
    } else {
      run(pairHost: host) {
        try await self.wireless.pair(host: host, port: port, code: code)
      }
    }
  }

  private func browserChanged() {
    guard isActive else { return }
    let knownHosts = Set(knownPhones.hosts)
    let available = Set(connectEndpoints.filter {
      $0.kind == .tlsConnect && (SessionCoordinator.shared.isTrusted($0.serial) || knownHosts.contains($0.host))
    })
    let added = available.subtracting(announced)
    announced = available
    if !added.isEmpty { startRescue() }
    if let host = pairedHostAwaitingPhone, !phase.isWorking,
       connectEndpoints.contains(where: { $0.host == host }) {
      // The phone that paired but took no connection is announcing itself now.
      pairedHostAwaitingPhone = nil
      run(pairHost: host, pair: nil)
      return
    }
    guard !qrPairingStarted, !phase.isWorking,
          let match = browser.pairingCandidates.first(where: { $0.serviceName == qr.name })
    else { return }
    qrPairingStarted = true
    let password = qr.password
    run(pairHost: match.host) {
      try await self.wireless.pair(host: match.host, port: match.port, code: password)
    }
  }

  /// Our phone is at `host` right now (it paired, connected, or announced
  /// itself): keep the address with the hardware address answering there.
  /// In the background: reading it can take a moment, and mirroring needn't wait.
  private func remember(_ host: String, port: Int? = nil) {
    Task {
      let mac = await ARPTable.hardwareAddress(of: host)
      knownPhones.record(host: host, hardwareAddress: mac, port: port)
    }
  }

  /// `pair` nil: already paired, just connect.
  private func run(pairHost: String, pair: (() async throws -> Void)?) {
    guard isActive, !phase.isWorking else { return }
    phase = .working(pair == nil ? String(localized: "Connecting…") : String(localized: "Pairing…"))
    rescue.stop()
    pairingTask = Task {
      do {
        if let pair {
          try await pair()
          try Task.checkCancellation()
          phase = .working(String(localized: "Paired. Connecting…"))
        }
        pairedHostAwaitingPhone = nil
        let serial = try await finishPairing(host: pairHost)
        try Task.checkCancellation()
        remember(pairHost, port: port(for: serial))
        await finishConnection(serial)
      } catch {
        guard !Task.isCancelled else { return }
        qrPairingStarted = false
        if (error as? ADBWirelessClient.WirelessError) == .notListening {
          pairedHostAwaitingPhone = pairHost
          remember(pairHost)
          phase = .failed(String(localized: "Paired, but your phone isn't accepting connections. Turn Wireless debugging off and back on. You don’t need to pair again."))
        } else {
          phase = .failed(Self.describe(error))
        }
        startRescue()
      }
    }
  }

  private func finishConnection(_ serial: String) async {
    let status = await SessionCoordinator.shared.phonePaired(serial: serial)
    guard isActive, !Task.isCancelled else { return }
    phase = .succeeded(status)
    if qrPairingStarted { regenerateQR() }
  }

  private func port(for serial: String) -> Int? {
    if let endpoint = connectEndpoints.first(where: { $0.serial == serial }) { return endpoint.port }
    return serial.split(separator: ":").last.flatMap { Int($0) }
  }

  /// 앱이 직접 연결한 경우에도 mDNS와 IP 주소가 같은 휴대폰을 가리킵니다.
  private func rescued(serial: String, host: String) {
    guard isActive, !phase.isWorking else { return }
    phase = .working(String(localized: "Connecting…"))
    pairingTask = Task {
      let status = await SessionCoordinator.shared.phonePaired(serial: serial, automatic: true)
      guard !Task.isCancelled, isActive else { return }
      if SessionCoordinator.shared.isTrusted(serial) { remember(host, port: port(for: serial)) }
      let online = await onlineSerials()
      guard isActive, !Task.isCancelled else { return }
      if online?.isEmpty != false {
        phase = .idle
        startRescue()
      } else {
        phase = .succeeded(status)
      }
    }
  }

  private func trust(_ serial: String) {
    SessionCoordinator.shared.trustDevice(serial)
  }

  private func finishPairing(host: String) async throws -> String {
    // 처음에는 adb가 먼저 연결할 시간을 주고 포트가 보이면 곧바로 연결합니다.
    for _ in 0..<8 {
      try await Task.sleep(for: .milliseconds(200))
      guard let endpoint = connectEndpoints.first(where: { $0.kind == .tlsConnect && $0.host == host }) else { continue }
      let online = await onlineSerials() ?? []
      try Task.checkCancellation()
      guard connectEndpoints.contains(endpoint) else { continue }
      let serial: String
      if let existing = online.first(where: { $0 == endpoint.serial || $0 == endpoint.address }) {
        serial = existing
      } else {
        do {
          serial = try await connector.connectOnline(host: host, port: endpoint.port, announcedSerial: endpoint.serial)
        } catch ADBWirelessClient.WirelessError.unreachable {
          break
        }
      }
      try Task.checkCancellation()
      trust(endpoint.serial)
      trust(serial)
      return serial
    }
    phase = .working(String(localized: "Paired. Looking for your phone on this network…"))
    let serial = try await connector.connect(host: host)
    try Task.checkCancellation()
    trust(serial)
    return serial
  }

  // MARK: helpers

  static func describe(_ error: Error) -> String {
    guard let err = error as? ADBWirelessClient.WirelessError else { return error.localizedDescription }
    switch err {
    case .missingMDNS: return String(localized: "No wireless ADB service found on this network.")
    case .pairingTimeout: return String(localized: "Pairing timed out — keep the pair screen open on the device.")
    case .pairingInvalidCode: return String(localized: "Wrong pairing code — try again.")
    case .pairingConnectionFailed: return String(localized: "Couldn't connect for pairing. Check that both devices are on the same Wi-Fi and that this Mac allows local network access.")
    case .pairingFailed: return String(localized: "Pairing failed. Reopen the pairing screen on your phone and try again.")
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
  /// Extract the serial from an ADB service name, or keep the original name.
  var deviceSerialHint: String {
    let parts = serviceName.split(separator: "-")
    if parts.count >= 3, parts.first == "adb" { return String(parts[1]) }
    return serviceName
  }
}
