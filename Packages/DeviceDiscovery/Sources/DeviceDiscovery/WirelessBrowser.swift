import Foundation
import Network
import Combine

/// One mDNS-advertised wireless ADB endpoint.
/// Android 11+ devices in "Wireless debugging" mode publish two service types:
///   `_adb-tls-connect._tcp`  — already-paired, ready to `adb connect`
///   `_adb-tls-pairing._tcp`  — momentary, while "Pair with code" screen is open
/// Older Android 9-10 with `adb tcpip` publishes `_adb._tcp`.
public struct WirelessEndpoint: Identifiable, Hashable, Sendable {
  public enum Kind: String, Sendable {
    case adb              // _adb._tcp (legacy)
    case tlsConnect       // _adb-tls-connect._tcp (already paired)
    case tlsPairing       // _adb-tls-pairing._tcp (showing pair code)
  }

  public let id: String              // "<kind>:<service-name>"
  public let kind: Kind
  public let serviceName: String
  public let host: String            // resolved IPv4 address
  public let port: Int

  public var serial: String {
    switch kind {
    case .adb: "\(serviceName)._adb._tcp"
    case .tlsConnect: "\(serviceName)._adb-tls-connect._tcp"
    case .tlsPairing: "\(serviceName)._adb-tls-pairing._tcp"
    }
  }
  public var address: String { "\(host):\(port)" }

  public var displayName: String { serviceName }
}

/// Wraps three concurrent `NWBrowser`s — one per service type — and exposes a
/// unified, deduplicated list of live endpoints via `@Published`.
@MainActor
public final class WirelessBrowser: ObservableObject {
  @Published public private(set) var endpoints: [WirelessEndpoint] = []
  @Published public private(set) var lastError: String?

  private var browsers: [WirelessEndpoint.Kind: NWBrowser] = [:]
  private var lookups: [WirelessEndpoint.Kind: [String: Task<Void, Never>]] = [:]
  private var cache: [String: WirelessEndpoint] = [:]   // id -> endpoint

  public init() {}

  public func start() {
    guard browsers.isEmpty else { return }
    lastError = nil
    spin("_adb._tcp", kind: .adb)
    spin("_adb-tls-connect._tcp", kind: .tlsConnect)
    spin("_adb-tls-pairing._tcp", kind: .tlsPairing)
  }

  public func stop() {
    for group in lookups.values { group.values.forEach { $0.cancel() } }
    lookups.removeAll()
    for b in browsers.values { b.cancel() }
    browsers.removeAll()
    cache.removeAll()
    if !endpoints.isEmpty { endpoints.removeAll() }
  }

  /// Filter helpers for the pairing UI.
  public var pairingCandidates: [WirelessEndpoint] {
    endpoints.filter { $0.kind == .tlsPairing }
  }

  public var connectableDevices: [WirelessEndpoint] {
    endpoints.filter { $0.kind == .tlsConnect || $0.kind == .adb }
  }

  // MARK: internals

  private func spin(_ serviceType: String, kind: WirelessEndpoint.Kind) {
    let descriptor = NWBrowser.Descriptor.bonjour(type: serviceType, domain: nil)
    let params = NWParameters()
    params.includePeerToPeer = false
    let browser = NWBrowser(for: descriptor, using: params)

    browser.stateUpdateHandler = { [weak self, weak browser] state in
      if case .failed(let err) = state {
        MainActor.assumeIsolated {
          guard let self, let browser, self.browsers[kind] === browser else { return }
          self.lastError = "\(serviceType): \(err)"
        }
      }
    }

    browser.browseResultsChangedHandler = { [weak self, weak browser] results, changes in
      MainActor.assumeIsolated {
        guard let self, let browser, self.browsers[kind] === browser else { return }
        self.apply(results: results, changes: changes, kind: kind)
      }
    }

    browsers[kind] = browser
    browser.start(queue: .main)
  }

  private func apply(results: Set<NWBrowser.Result>, changes: Set<NWBrowser.Result.Change>, kind: WirelessEndpoint.Kind) {
    func name(_ result: NWBrowser.Result) -> String? {
      guard case .service(let name, _, _, _) = result.endpoint else { return nil }
      return name
    }
    let names = Set(results.compactMap(name))
    let changed = Set(changes.compactMap { change -> String? in
      switch change {
      case .added(let result), .changed(_, let result, _): return name(result)
      default: return nil
      }
    })
    for (service, task) in lookups[kind] ?? [:] where !names.contains(service) || changed.contains(service) {
      task.cancel()
      lookups[kind]?[service] = nil
    }
    let previousCount = cache.count
    cache = cache.filter { $0.value.kind != kind || names.contains($0.value.serviceName) }
    if cache.count != previousCount { publish() }

    for result in results {
      guard let service = name(result), lookups[kind]?[service] == nil else { continue }
      let id = "\(kind.rawValue):\(service)"
      guard changed.contains(service) || cache[id] == nil else { continue }
      lookups[kind, default: [:]][service] = Task { [weak self] in
        let address = await Self.resolve(result: result)
        guard let self, !Task.isCancelled else { return }
        self.lookups[kind]?[service] = nil
        let endpoint = address.map {
          WirelessEndpoint(id: id, kind: kind, serviceName: service, host: $0.host, port: $0.port)
        }
        guard self.cache[id] != endpoint else { return }
        self.cache[id] = endpoint
        self.publish()
      }
    }
  }

  private func publish() {
    endpoints = cache.values.sorted { $0.id < $1.id }
  }

  /// Resolve a Bonjour service to an IPv4 host+port.
  ///
  /// Uses `DNSServiceResolve` to get the service's hostname and port,
  /// then `getaddrinfo(AF_INET)` to force an IPv4 address lookup.
  /// This avoids the NWConnection IPv6-first issue that blocks discovery
  /// when macOS has IPv6 enabled (Android ADB wireless only supports IPv4).
  private static func resolve(result: NWBrowser.Result) async -> (host: String, port: Int)? {
    guard case .service(let name, let type, let domain, _) = result.endpoint else { return nil }

    let resolver = ServiceResolver(name: name, type: type, domain: domain)
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        resolver.resolve { host, port in
          continuation.resume(returning: host.map { ($0, port) })
        }
      }
    } onCancel: {
      resolver.cancel()
    }
  }
}

// MARK: - Service Resolver (IPv4-only DNS-SD)

/// Resolves an mDNS service to an IPv4 address using the C DNS-SD API.
private final class ServiceResolver: @unchecked Sendable {
  private let name: String
  private let type: String
  private let domain: String
  // DNS 질의와 시간 초과를 같은 큐에서 처리해 ref를 한 번만 해제합니다.
  private let queue = DispatchQueue(label: "aPhone.bonjour.resolve")
  private var finished = false
  private var ref: DNSServiceRef?
  private var completion: (@Sendable (String?, Int) -> Void)?

  init(name: String, type: String, domain: String) {
    self.name = name
    self.type = type
    self.domain = domain
  }

  func resolve(completion: @escaping @Sendable (String?, Int) -> Void) {
    queue.async { [self] in
      guard !finished else { completion(nil, 0); return }
      self.completion = completion
      let status = DNSServiceResolve(&ref, 0, 0, name, type, domain,
                                     Self.callback, Unmanaged.passUnretained(self).toOpaque())
      guard status == kDNSServiceErr_NoError, let ref,
            DNSServiceSetDispatchQueue(ref, queue) == kDNSServiceErr_NoError else {
        finish(nil, 0)
        return
      }
      // 콜백에 넘긴 객체를 제한 시간까지 유지합니다.
      queue.asyncAfter(deadline: .now() + 2) { self.finish(nil, 0) }
    }
  }

  func cancel() {
    queue.async { self.finish(nil, 0) }
  }

  private func finish(_ host: String?, _ port: Int) {
    guard !finished else { return }
    finished = true
    guard let completion else { return }
    self.completion = nil
    if let ref { DNSServiceRefDeallocate(ref) }
    ref = nil
    completion(host, port)
  }

  private static let callback: DNSServiceResolveReply = {
    _, _, _, error, _, host, port, _, _, context in
    guard let context else { return }
    let resolver = Unmanaged<ServiceResolver>.fromOpaque(context).takeUnretainedValue()
    guard error == kDNSServiceErr_NoError, let host, port != 0 else {
      resolver.finish(nil, 0)
      return
    }
    let hostname = String(cString: host)
    let number = Int(UInt16(bigEndian: port))
    DispatchQueue.global(qos: .utility).async {
      let address = ipv4(hostname)
      resolver.queue.async { resolver.finish(address, number) }
    }
  }

  private static func ipv4(_ host: String) -> String? {
    var hints = addrinfo()
    hints.ai_family = AF_INET
    hints.ai_socktype = SOCK_STREAM
    var result: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, nil, &hints, &result) == 0, let result else { return nil }
    defer { freeaddrinfo(result) }
    guard let addr = result.pointee.ai_addr else { return nil }
    return addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { ptr in
      var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
      guard inet_ntop(AF_INET, &ptr.pointee.sin_addr, &buf, socklen_t(buf.count)) != nil else { return nil }
      return String(decoding: buf.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }
  }
}
