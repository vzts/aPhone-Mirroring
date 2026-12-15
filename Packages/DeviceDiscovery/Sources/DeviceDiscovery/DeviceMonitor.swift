import Foundation
import Combine
import ADBKit
import SharedModels

@MainActor
public final class DeviceMonitor: ObservableObject {
  @Published public private(set) var devices: [Device] = []
  @Published public private(set) var lastError: String?

  private let adb: ADBClient
  private let adbBinary: URL?
  private var trackTask: Task<Void, Never>?
  // 서버가 막 시작됐을 때 Bonjour와 IP로 같은 기기에 두 번 연결하지 않습니다.
  private var discoveryDeadline: ContinuousClock.Instant?
  public var waitingForInitialDiscovery: Bool {
    guard let discoveryDeadline else { return false }
    return ContinuousClock.now < discoveryDeadline
  }
  /// Per-serial cache of SDK/manufacturer/model gathered via `getprop`. Skip
  /// re-querying every time host:track-devices pings us; props are static for
  /// the device's session.
  private var propsCache: [String: (sdk: Int, manufacturer: String, model: String, name: String, phoneID: String)] = [:]
  /// Phone (android_id) → the adb serial `devices` lists it under.
  private var publishedSerials: [String: String] = [:]
  /// Serials to keep when a phone is connected more than one way; the app
  /// answers with the phones it has mirrored before.
  public var isPreferredSerial: (String) -> Bool = { _ in false }

  public init(adb: ADBClient = ADBClient(), adbBinary: URL? = nil) {
    self.adb = adb
    self.adbBinary = adbBinary
  }

  public func start() {
    guard trackTask == nil else { return }
    trackTask = Task { [weak self] in
      await self?.trackLoop()
    }
  }

  public func stop() {
    trackTask?.cancel()
    trackTask = nil
  }

  // 5037번 포트를 다른 개발 도구와 공유합니다. 서버가 없을 때만 시작합니다.
  private func bootstrapServer() async {
    guard let binary = adbBinary else { return }
    discoveryDeadline = .now.advanced(by: .seconds(1))
    do {
      try await ADBWirelessClient(adbBinary: binary).startServer()
      discoveryDeadline = .now.advanced(by: .seconds(1))
    } catch {
      lastError = "adb start-server: \(error)"
    }
  }

  /// `host:track-devices` keeps the connection open and pushes a fresh device list
  /// every time the daemon's view changes (USB plug, Wi-Fi pair, auth change).
  private func trackLoop() async {
    await bootstrapServer()
    var failures = 0
    while !Task.isCancelled {
      do {
        try await trackOnce { failures = 0 }
      } catch {
        guard !Task.isCancelled else { return }
        lastError = "\(error)"
        if !devices.isEmpty { devices = [] }
        propsCache.removeAll()
        publishedSerials.removeAll()
        if failures % 5 == 0 { await bootstrapServer() }
        failures += 1
        try? await Task.sleep(for: failures == 1 ? .milliseconds(150) : .seconds(1.5))
      }
    }
  }

  private func trackOnce(onUpdate: () -> Void) async throws {
    let conn = ADBConnection()
    defer { Task { await conn.close() } }
    try await conn.open()
    try await conn.sendCommand("host:track-devices-l")
    while !Task.isCancelled {
      let payload = try await withTaskCancellationHandler {
        try await conn.readLengthPrefixedString()
      } onCancel: {
        Task { await conn.close() }
      }
      try Task.checkCancellation()
      onUpdate()
      let parsed = payload.split(separator: "\n").compactMap(ADBClient.parseDeviceLine)
      // 재접속 시 같은 IP와 포트를 다른 기기가 쓸 수 있습니다.
      let live = Set(parsed.filter { $0.state == .online }.map(\.id))
      if !live.isEmpty { discoveryDeadline = nil }
      propsCache = propsCache.filter { live.contains($0.key) }
      let enriched = await enrich(parsed)
      try Task.checkCancellation()
      await MainActor.run {
        let collapsed = PhoneConnections.collapse(
          enriched, phoneKey: self.phoneKey, current: self.publishedSerials, preferred: self.isPreferredSerial)
        self.publishedSerials = collapsed.chosen
        self.devices = collapsed.devices
        self.lastError = nil
      }
    }
  }

  /// The online serial `devices` lists for the phone behind `serial`, which
  /// may be another of its connections; nil until that phone is online.
  public func publishedSerial(for serial: String) -> String? {
    if devices.contains(where: { $0.id == serial && $0.state == .online }) { return serial }
    return phoneKey(serial).flatMap { publishedSerials[$0] }
  }

  public func phoneKey(_ serial: String) -> String? {
    guard let key = propsCache[serial]?.phoneID, !key.isEmpty else { return nil }
    return key
  }

  /// Kill any scrcpy server processes left over from a previous crash / hard
  /// quit of this app. Each leaked process holds a virtual display open on
  /// the device until reboot.
  public func sweepStaleScrcpyServers() async {
    let online = await MainActor.run { self.devices.filter { $0.state == .online } }
    for device in online {
      _ = try? await adb.shell(
        // Leave scrcpy.CleanUp alone: it exits on its own once the server
        // dies, after restoring device settings (screen_off_timeout).
        "pkill -f 'scrcpy.Server' || true",
        serial: device.id
      )
    }
  }

  /// Backfill SDK + manufacturer for each online device. `host:track-devices-l`
  /// only reports id/model/transport — Fusion gating needs the SDK level too.
  private func enrich(_ devices: [Device]) async -> [Device] {
    var result: [Device] = []
    for device in devices {
      if device.state != .online {
        result.append(device); continue
      }
      let cached = await MainActor.run { self.propsCache[device.id] }
      if let cached {
        var d = device
        d.androidSDK = cached.sdk
        d.manufacturer = cached.manufacturer
        if !cached.model.isEmpty { d.model = cached.model }
        d.name = cached.name
        result.append(d)
        continue
      }
      let props = (try? await adb.shell(
        "getprop ro.build.version.sdk; getprop ro.product.manufacturer; getprop ro.product.model; settings get global device_name; settings get secure android_id",
        serial: device.id
      )) ?? ""
      // Keep empty lines: an unset prop must not shift the ones after it.
      let lines = props.split(separator: "\n", omittingEmptySubsequences: false).map {
        $0.trimmingCharacters(in: .whitespacesAndNewlines)
      }
      let sdk = lines.first.flatMap { Int($0) } ?? 0
      let manufacturer = lines.count > 1 ? lines[1] : ""
      let model = lines.count > 2 ? lines[2] : ""
      let name = lines.count > 3 && lines[3] != "null" ? lines[3] : ""
      // Unique per phone, unlike ro.serialno (shared by emulators of one image
      // and by phones that report 0123456789ABCDEF).
      let phoneID = lines.count > 4 && (1...16).contains(lines[4].count) && lines[4].allSatisfy(\.isHexDigit) ? lines[4] : ""
      var d = device
      d.androidSDK = sdk
      d.manufacturer = manufacturer
      if !model.isEmpty { d.model = model }
      d.name = name
      if sdk > 0 {
        await MainActor.run {
          self.propsCache[device.id] = (sdk: sdk, manufacturer: manufacturer, model: model, name: name, phoneID: phoneID)
        }
      }
      result.append(d)
    }
    return result
  }
}
