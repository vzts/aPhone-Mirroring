import Foundation
import Network
import Combine
import SharedModels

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
  public let serviceName: String     // e.g. "adb-RFCY71LT3MA-abcd"
  public let host: String            // resolved IPv4 address
  public let port: Int

  public var serial: String { "\(serviceName)._adb-tls-connect._tcp" }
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
  private var generations: [WirelessEndpoint.Kind: UUID] = [:]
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
    generations.removeAll()
    for b in browsers.values { b.cancel() }
    browsers.removeAll()
    cache.removeAll()
    endpoints.removeAll()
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
    print("[wireless] starting NWBrowser for \(serviceType)")
    let descriptor = NWBrowser.Descriptor.bonjour(type: serviceType, domain: nil)
    let params = NWParameters()
    params.includePeerToPeer = false
    let browser = NWBrowser(for: descriptor, using: params)

    browser.stateUpdateHandler = { [weak self, weak browser] state in
      print("[wireless] \(serviceType) browser state: \(state)")
      if case .failed(let err) = state {
        Task { @MainActor in
          guard let self, let browser, self.browsers[kind] === browser else { return }
          self.lastError = "\(serviceType): \(err)"
        }
      }
    }

    browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
      print("[wireless] \(serviceType) callback: \(results.count) result(s)")
      for r in results { print("[wireless]   - \(r.endpoint)") }
      Task { @MainActor in
        guard let self, let browser, self.browsers[kind] === browser else { return }
        self.apply(results: results, kind: kind)
      }
    }

    browser.start(queue: .main)
    browsers[kind] = browser
  }

  private func apply(results: Set<NWBrowser.Result>, kind: WirelessEndpoint.Kind) {
    // Drop existing entries of this kind — Bonjour gives us the full set each callback.
    let generation = UUID()
    generations[kind] = generation
    let names = Set(results.compactMap { result -> String? in
      guard case .service(let name, _, _, _) = result.endpoint else { return nil }
      return name
    })
    cache = cache.filter { $0.value.kind != kind || names.contains($0.value.serviceName) }

    for result in results {
      guard case .service(let name, _, _, _) = result.endpoint else { continue }
      Task { @MainActor in
        let resolved = await self.resolve(result: result)
        guard self.generations[kind] == generation else { return }
        if let resolved {
          print("[wireless] resolved \(name) -> \(resolved.host):\(resolved.port)")
          let endpoint = WirelessEndpoint(
            id: "\(kind.rawValue):\(name)",
            kind: kind,
            serviceName: name,
            host: resolved.host,
            port: resolved.port
          )
          self.cache[endpoint.id] = endpoint
          self.endpoints = Array(self.cache.values).sorted { $0.id < $1.id }
        } else {
          self.cache.removeValue(forKey: "\(kind.rawValue):\(name)")
          self.endpoints = Array(self.cache.values).sorted { $0.id < $1.id }
        }
      }
    }
    endpoints = Array(cache.values).sorted { $0.id < $1.id }
  }

  /// Resolve a Bonjour service to an IPv4 host+port.
  ///
  /// Uses `DNSServiceResolve` to get the service's hostname and port,
  /// then `getaddrinfo(AF_INET)` to force an IPv4 address lookup.
  /// This avoids the NWConnection IPv6-first issue that blocks discovery
  /// when macOS has IPv6 enabled (Android ADB wireless only supports IPv4).
  private func resolve(result: NWBrowser.Result) async -> (host: String, port: Int)? {
    guard case .service(let name, let type, let domain, _) = result.endpoint else { return nil }

    return await withCheckedContinuation { continuation in
      let resolver = ServiceResolver(name: name, type: type, domain: domain)
      resolver.resolve { host, port in
        continuation.resume(returning: host.map { ($0, port) })
      }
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
  private var ref: DNSServiceRef?
  private var completion: (@Sendable (String?, Int) -> Void)?

  init(name: String, type: String, domain: String) {
    self.name = name
    self.type = type
    self.domain = domain
  }

  func resolve(completion: @escaping @Sendable (String?, Int) -> Void) {
    queue.async { [self] in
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

  private func finish(_ host: String?, _ port: Int) {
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
    guard error == kDNSServiceErr_NoError, let host else {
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
