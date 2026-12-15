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
  @Published private(set) var qrName = PairingModel.newQRName()
  @Published private(set) var qrPassword = PairingModel.newQRPassword()

  let browser = WirelessBrowser()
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
        if !self.isActive || self.phase.isWorking { return true }
        if SessionCoordinator.shared.monitor?.waitingForInitialDiscovery == true { return true }
        return await self.onlineSerials().isEmpty == false
      },
      hardwareAddress: { await ARPTable.hardwareAddress(of: $0) },
      connect: { [weak self] host in
        guard let self else { throw CancellationError() }
        print("[wireless] looking for adb on \(host)")
        return try await self.rescueConnector.connect(host: host)
      },
      endpoints: { [weak self] in self?.connectEndpoints ?? [] },
      trusted: { SessionCoordinator.shared.isTrusted($0) },
      direct: { [weak self] host, port, serial in
        guard let self, self.isActive, !self.phase.isWorking else { throw CancellationError() }
        return try await self.connector.connectOnline(host: host, port: port, announcedSerial: serial)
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
    guard !isActive else { startRescue(); return }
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
    pairingTask?.cancel()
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
      rescue.stop()
      pairingTask = Task {
        do {
          let serial = try await connector.connectOnline(host: host, port: port)
          try Task.checkCancellation()
          trust(serial)
          remember(host, port: port)
          phase = .succeeded(await SessionCoordinator.shared.phonePaired(serial: serial))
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
          let match = browser.pairingCandidates.first(where: { $0.serviceName == qrName })
    else { return }
    qrPairingStarted = true
    run(pairHost: match.host) {
      try await self.wireless.pair(host: match.host, port: match.port, code: self.qrPassword)
    }
  }

  /// Our phone is at `host` right now (it paired, connected, or announced
  /// itself): keep the address with the hardware address answering there.
  /// In the background: reading it can take a moment, and mirroring needn't wait.
  private func remember(_ host: String, port: Int? = nil) {
    Task {
      let mac = await ARPTable.hardwareAddress(of: host)
      print("[wireless] remembering \(host) at \(mac ?? "an unknown hardware address")")
      knownPhones.record(host: host, hardwareAddress: mac, port: port)
    }
  }

  /// `pair` nil: already paired, just connect.
  private func run(pairHost: String, pair: (() async throws -> Void)?) {
    phase = .working(pair == nil ? String(localized: "Connecting…") : String(localized: "Pairing…"))
    rescue.stop()
    pairingTask = Task {
      do {
        if let pair {
          try await pair()
          phase = .working(String(localized: "Paired. Connecting…"))
        }
        pairedHostAwaitingPhone = nil
        let serial = try await finishPairing(host: pairHost)
        try Task.checkCancellation()
        remember(pairHost, port: port(for: serial))
        phase = .succeeded(await SessionCoordinator.shared.phonePaired(serial: serial))
      } catch {
        guard !Task.isCancelled else { return }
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

  private func port(for serial: String) -> Int? {
    if let endpoint = connectEndpoints.first(where: { $0.serial == serial }) { return endpoint.port }
    return serial.split(separator: ":").last.flatMap { Int($0) }
  }

  /// 앱이 직접 연결한 경우에도 mDNS와 IP 주소가 같은 휴대폰을 가리킵니다.
  private func rescued(serial: String, host: String) {
    guard isActive, !phase.isWorking else { return }
    pairingTask = Task {
      let status = await SessionCoordinator.shared.phonePaired(serial: serial, automatic: true)
      guard !Task.isCancelled, isActive else { return }
      if SessionCoordinator.shared.isTrusted(serial) { remember(host, port: port(for: serial)) }
      if await onlineSerials().isEmpty {
        clearStatus()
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
      let online = await onlineSerials()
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
