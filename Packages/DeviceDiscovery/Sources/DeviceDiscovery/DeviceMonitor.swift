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
  private var propsCache: [String: PhoneProperties] = [:]
  private var retiredMobileSerials = Set<String>()
  private var allDevices: [Device] = []
  private var mobilePhone: TailscalePhone?
  private var mobileVerified = false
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

  // 앱 교체 전의 내장 adb 서버가 유휴 상태이면 기기 추적 전에 재시작합니다.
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
        allDevices = []
        mobileVerified = false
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
    let conn = try await adb.openDeviceTracker()
    defer { conn.close() }
    while !Task.isCancelled {
      let payload = try await conn.readLengthPrefixedString()
      try Task.checkCancellation()
      onUpdate()
      let transports = payload.split(whereSeparator: \.isNewline).compactMap(ADBClient.parseDeviceLine)
      retiredMobileSerials.formIntersection(transports.map(\.id))
      let parsed = transports.filter { !retiredMobileSerials.contains($0.id) }
      // 재접속 시 같은 IP와 포트를 다른 기기가 쓸 수 있습니다.
      let live = Set(parsed.filter { $0.state == .online }.map(\.id))
      if !live.isEmpty { discoveryDeadline = nil }
      if let mobilePhone, !live.contains(mobilePhone.serial) { mobileVerified = false }
      propsCache = propsCache.filter { live.contains($0.key) }
      let enriched = await enrich(parsed)
      try Task.checkCancellation()
      allDevices = enriched
      publishDevices()
      lastError = nil
    }
  }

  /// ADB may publish the TCP transport before its Android ID has been checked.
  /// Keep it out of auto-mirror, notifications and file transfers until verified.
  public func setMobilePhone(_ phone: TailscalePhone?, verified: Bool = false) {
    // adb disconnect can return before track-devices reports the removal.
    // Never republish the retired VPN address as a regular Wi-Fi phone.
    if let old = mobilePhone, old.serial != phone?.serial {
      if allDevices.contains(where: { $0.id == old.serial }) { retiredMobileSerials.insert(old.serial) }
      allDevices.removeAll { $0.id == old.serial }
      propsCache.removeValue(forKey: old.serial)
    }
    if let phone { retiredMobileSerials.remove(phone.serial) }
    mobilePhone = phone
    mobileVerified = verified
    publishDevices()
  }

  public func localSerial(for phone: TailscalePhone) -> String? {
    PhoneConnections.localSerial(allDevices, excluding: phone.serial, androidID: phone.androidID, phoneKey: phoneKey)
  }

  private func publishDevices() {
    var candidates = allDevices
    if let phone = mobilePhone {
      candidates = PhoneConnections.mobileCandidates(
        allDevices, serial: phone.serial, androidID: phone.androidID,
        verified: mobileVerified, phoneKey: phoneKey)
    }
    let collapsed = PhoneConnections.collapse(
      candidates, phoneKey: phoneKey, current: publishedSerials, preferred: isPreferredSerial)
    publishedSerials = collapsed.chosen
    if devices != collapsed.devices { devices = collapsed.devices }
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

  /// Read independent phones concurrently. Keep the tracker's order and
  /// publish a single coherent snapshot after all replies have arrived.
  private func enrich(_ devices: [Device]) async -> [Device] {
    let missing = Set(devices.lazy.filter { $0.state == .online && self.propsCache[$0.id] == nil }.map(\.id))
    if !missing.isEmpty {
      await withTaskGroup(of: (String, PhoneProperties?).self) { group in
        for serial in missing {
          group.addTask { [adb] in
            let raw = try? await adb.shell(PhoneProperties.command, serial: serial)
            return (serial, raw.flatMap(PhoneProperties.init))
          }
        }
        for await (serial, properties) in group where !Task.isCancelled && !retiredMobileSerials.contains(serial) {
          propsCache[serial] = properties
        }
      }
    }
    return devices.compactMap { device in
      guard !retiredMobileSerials.contains(device.id) else { return nil }
      guard device.state == .online, let properties = propsCache[device.id] else { return device }
      var result = device
      result.androidSDK = properties.sdk
      result.manufacturer = properties.manufacturer
      if !properties.model.isEmpty { result.model = properties.model }
      result.name = properties.name
      return result
    }
  }
}

struct PhoneProperties: Sendable {
  static let command = "getprop ro.build.version.sdk; getprop ro.product.manufacturer; getprop ro.product.model; settings get global device_name; settings get secure android_id"
  let sdk: Int
  let manufacturer: String
  let model: String
  let name: String
  let phoneID: String

  init?(_ raw: String) {
    // Preserve empty properties and CRLF. A device name can contain newlines,
    // so take the Android ID only from the final complete field.
    var fields = raw.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map {
      $0.trimmingCharacters(in: .whitespaces)
    }
    if raw.last?.isNewline == true { fields.removeLast() }
    guard fields.count >= 5, let sdk = Int(fields[0]), sdk > 0 else { return nil }
    self.sdk = sdk
    manufacturer = fields[1]
    model = fields[2]
    phoneID = Device.androidID(fields.removeLast()) ?? ""
    let value = fields.dropFirst(3).joined(separator: " ")
    name = value == "null" ? "" : value
  }
}
