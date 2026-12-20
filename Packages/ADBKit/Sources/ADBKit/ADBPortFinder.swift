import Darwin
import Foundation

/// Finds the port a phone's wireless debugging listens on when the phone
/// doesn't announce it over mDNS.
///
/// Android 16's adbd (packages/modules/adb, android17-qpr2-release,
/// `mdns_pre37.cpp`) asks init to start mdnsd and connects to it once, as soon
/// as init reports mdnsd as running — before mdnsd listens. The first time
/// Wireless debugging is turned on after the phone starts, that connect fails
/// and `_adb-tls-connect._tcp` is never announced, though adbd still listens.
///
/// adbd binds port 0, so the kernel picks a port from ip_local_port_range
/// (32768–60999), and Linux gives bind() odd ports first: connect() keeps the
/// even ones. Sweep odd ports, then even ones, and ask each open port whether
/// it speaks adb.
public enum ADBPortFinder {
  /// What answered on a port.
  public enum Service: Sendable, Equatable {
    case tls     // wireless debugging (Android 11+): asks to switch to TLS
    case plain   // `adb tcpip`: answers in the clear
  }

  public struct Match: Sendable, Equatable {
    public let port: Int
    public let service: Service
    public init(port: Int, service: Service) {
      self.port = port
      self.service = service
    }
  }

  public struct Options: Sendable {
    public var range: ClosedRange<Int>
    /// Tried before the range: the last port this phone used, `adb tcpip`'s 5555.
    public var preferred: [Int]
    /// Connects in flight at once.
    public var concurrency: Int
    /// First try per port. Ports that time out get a second, slower try.
    public var timeout: TimeInterval
    public var retryTimeout: TimeInterval
    /// The whole search, start to finish. On a Galaxy S23 it took 1.9 s to
    /// find the port and 10.8 s to sweep everything when nothing listened.
    public var timeLimit: TimeInterval
    /// This many probes in a row without an answer (not even a reset) means
    /// the phone stopped answering: it slept or left the network.
    public var stallLimit: Int
    /// Sweep even ports after the odd ones. adbd lands on an odd port unless
    /// every odd one is taken, so repeated looks can skip them: half the cost.
    public var includeEvenPorts: Bool

    public init(
      range: ClosedRange<Int> = 32768...60999,
      preferred: [Int] = [5555],
      concurrency: Int = 256,
      timeout: TimeInterval = 1.0,
      retryTimeout: TimeInterval = 2.5,
      timeLimit: TimeInterval = 30,
      stallLimit: Int = 768,
      includeEvenPorts: Bool = true
    ) {
      self.range = range
      self.preferred = preferred
      self.concurrency = concurrency
      self.timeout = timeout
      self.retryTimeout = retryTimeout
      self.timeLimit = timeLimit
      self.stallLimit = stallLimit
      self.includeEvenPorts = includeEvenPorts
    }
  }

  public enum FindError: Error, Sendable, Equatable {
    case invalidHost(String)
    /// Nothing at that address answers: the phone left the network, its IP
    /// address changed, or it stopped answering partway through.
    case unreachable
    /// The Mac couldn't open sockets (errno), e.g. out of file descriptors.
    case socketFailed(Int32)
  }

  /// The port adb can connect to at `host`, preferring wireless debugging over
  /// `adb tcpip`; nil when neither is listening or `timeLimit` ran out.
  /// Throws `.unreachable` when the phone doesn't answer, or stops answering
  /// partway. Cancellable.
  public static func find(host: String, options: Options = .init()) async throws -> Match? {
    try await find(host: host, options: options, checkReachable: true)
  }

  static func find(host: String, options: Options, checkReachable: Bool) async throws -> Match? {
    try Task.checkCancellation()
    guard options.timeLimit > 0 else { return nil }
    guard (1...65535).contains(options.concurrency),
          [options.timeLimit, options.timeout, options.retryTimeout].allSatisfy({
            $0.isFinite && $0 >= 0 && $0 <= Double(Int32.max) / 1000
          }) else { throw FindError.socketFailed(EINVAL) }
    let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(options.timeLimit * 1_000_000_000)
    let address = try ipv4Address(host)
    if checkReachable {
      guard await isReachable(address) else { throw FindError.unreachable }
    }
    var plain: Match?
    let phases = candidatePorts(in: options.range, preferred: options.preferred)
    for phase in options.includeEvenPorts ? phases : Array(phases.prefix(1)) {
      var pending = phase
      var firstTry = true
      // Wi-Fi drops some connects under load: ports that didn't answer get a
      // second, slower try before the next phase.
      for (timeout, concurrency) in [
        (options.timeout, options.concurrency),
        (options.retryTimeout, max(16, options.concurrency / 4)),
      ] where !pending.isEmpty {
        let sweep = PortSweep(address: address, ports: pending, concurrency: concurrency, timeout: timeout,
                              deadline: deadline, stallLimit: options.stallLimit)
        pending = []
        var outcome: PortSweep.Outcome?
        for await event in sweep.events() {
          switch event {
          case .open(let port):
            try Task.checkCancellation()
            switch await service(at: address, port: port) {
            case .tls?: return Match(port: port, service: .tls)
            case .plain?: if plain == nil { plain = Match(port: port, service: .plain) }
            case nil: break
            }
          case .finished(let result):
            outcome = result
          }
        }
        try Task.checkCancellation()
        guard let outcome else { return plain }
        try outcome.validate(firstTry: firstTry)
        if outcome.deadlineReached { return plain }
        pending = outcome.timedOut
        firstTry = false
      }
    }
    return plain
  }

  /// The ports to sweep, in phases: the preferred ones with the range's odd
  /// ports, then its even ones.
  public static func candidatePorts(in range: ClosedRange<Int>, preferred: [Int]) -> [[Int]] {
    var seen = Set<Int>()
    var first: [Int] = []
    for port in preferred where (1...65_535).contains(port) && seen.insert(port).inserted {
      first.append(port)
    }
    let lower = max(1, range.lowerBound), upper = min(65_535, range.upperBound)
    guard lower <= upper else { return [first] }
    func ports(parity: Int) -> [Int] {
      stride(from: lower % 2 == parity ? lower : lower + 1, through: upper, by: 2).filter { seen.insert($0).inserted }
    }
    return [first + ports(parity: 1), ports(parity: 0)]
  }

  // MARK: adb handshake

  static let commandCNXN: UInt32 = 0x4e58_4e43  // "CNXN"
  static let commandAUTH: UInt32 = 0x4854_5541  // "AUTH"
  static let commandSTLS: UInt32 = 0x534c_5453  // "STLS"

  /// The CONNECT packet adb sends first (protocol.txt).
  static func connectPacket() -> Data {
    let payload = Array("host::\0".utf8)
    let checksum = payload.reduce(UInt32(0)) { $0 &+ UInt32($1) }
    var data = Data()
    let header: [UInt32] = [commandCNXN, 0x0100_0001, 256 * 1024, UInt32(payload.count), checksum, ~commandCNXN]
    for word in header {
      withUnsafeBytes(of: word.littleEndian) { data.append(contentsOf: $0) }
    }
    data.append(contentsOf: payload)
    return data
  }

  /// What a reply header says about the port; nil when it isn't adb.
  static func service(fromReply header: Data) -> Service? {
    guard header.count >= 24 else { return nil }
    let bytes = [UInt8](header.prefix(24))
    func word(_ i: Int) -> UInt32 {
      UInt32(bytes[i]) | UInt32(bytes[i + 1]) << 8 | UInt32(bytes[i + 2]) << 16 | UInt32(bytes[i + 3]) << 24
    }
    let command = word(0)
    guard word(20) == ~command else { return nil }
    switch command {
    case commandSTLS: return .tls
    case commandCNXN, commandAUTH: return .plain
    default: return nil
    }
  }

  /// Sends CONNECT and reads the reply: adbd answers wireless debugging's
  /// port with STLS, `adb tcpip`'s with AUTH or CNXN. The socket is closed
  /// before any TLS starts, so the phone shows nothing.
  static func service(at address: sockaddr_in, port: Int, timeout: TimeInterval = 1.5) async -> Service? {
    await Task.detached(priority: .userInitiated) {
      let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
      guard fd >= 0 else { return nil }
      defer { close(fd) }
      PortSweep.configure(fd)
      guard PortSweep.connect(fd, address, port: port, timeout: timeout) else { return nil }
      var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - Double(Int(timeout))) * 1_000_000))
      setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
      setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
      let flags = fcntl(fd, F_GETFL)
      _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
      let packet = connectPacket()
      let sent = packet.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
      guard sent == packet.count else { return nil }
      var reply = [UInt8](repeating: 0, count: 24)
      var got = 0
      while got < reply.count {
        let n = reply.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + got, $0.count - got, 0) }
        if n <= 0 { return nil }
        got += n
      }
      return service(fromReply: Data(reply))
    }.value
  }

  // MARK: address

  static func ipv4Address(_ host: String) throws -> sockaddr_in {
    guard ADBWirelessClient.validHost(host) else { throw FindError.invalidHost(host) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    if inet_pton(AF_INET, host, &address.sin_addr) == 1 { return address }
    var hints = addrinfo()
    hints.ai_family = AF_INET
    hints.ai_socktype = SOCK_STREAM
    var result: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, nil, &hints, &result) == 0, let info = result, let sa = info.pointee.ai_addr else {
      throw FindError.invalidHost(host)
    }
    defer { freeaddrinfo(result) }
    address.sin_addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
    return address
  }

  /// A closed port answers at once with a reset; if none of a few ports
  /// answers either way, nothing is at that address.
  static func isReachable(_ address: sockaddr_in) async -> Bool {
    let sweep = PortSweep(address: address, ports: [1, 7, 9, 13], concurrency: 4, timeout: 2)
    for await _ in sweep.events() {}
    return sweep.answered > 0
  }
}

/// Non-blocking TCP connects to many ports of one host, a window at a time.
final class PortSweep: @unchecked Sendable {
  struct Outcome: Sendable {
    /// Ports tried (the rest weren't reached before stopping).
    var attempted = 0
    /// Tried ports that didn't answer in time.
    var timedOut: [Int] = []
    /// Stopped after `stallLimit` probes in a row went unanswered.
    var stalled = false
    var deadlineReached = false
    /// Stopped because no socket could be opened (errno).
    var socketError: Int32?

    func validate(firstTry: Bool) throws {
      if let socketError { throw ADBPortFinder.FindError.socketFailed(socketError) }
      if stalled || (firstTry && timedOut.count > attempted / 2) {
        throw ADBPortFinder.FindError.unreachable
      }
    }
  }

  enum Event: Sendable {
    case open(Int)
    /// Sent once at the end, unless the consumer stopped listening.
    case finished(Outcome)
  }

  private let address: sockaddr_in
  private let ports: [Int]
  private let concurrency: Int
  private let timeout: TimeInterval
  private let deadline: UInt64?
  private let stallLimit: Int
  private let makeSocket: @Sendable () -> Int32
  private let lock = NSLock()
  private var cancelled = false
  private var answeredCount = 0

  /// Ports that answered, open or closed.
  var answered: Int { lock.withLock { answeredCount } }

  /// - deadline: `DispatchTime` uptime in nanoseconds to stop at.
  /// - makeSocket: the socket factory; tests make it fail.
  init(address: sockaddr_in, ports: [Int], concurrency: Int, timeout: TimeInterval,
       deadline: UInt64? = nil, stallLimit: Int = .max,
       makeSocket: @escaping @Sendable () -> Int32 = { socket(AF_INET, SOCK_STREAM, IPPROTO_TCP) }) {
    self.address = address
    self.ports = ports
    self.concurrency = max(1, concurrency)
    self.timeout = timeout
    self.deadline = deadline
    self.stallLimit = max(1, stallLimit)
    self.makeSocket = makeSocket
  }

  /// Ends early when the consumer stops listening.
  func events() -> AsyncStream<Event> {
    AsyncStream { continuation in
      continuation.onTermination = { [weak self] _ in self?.cancel() }
      let thread = Thread { [self] in
        self.run { continuation.yield($0) }
        continuation.finish()
      }
      thread.qualityOfService = .userInitiated
      thread.start()
    }
  }

  private func cancel() { lock.withLock { cancelled = true } }
  private var isCancelled: Bool { lock.withLock { cancelled } }

  private func run(_ emit: (Event) -> Void) {
    // Respect the app's current descriptor budget. A connection attempt
    // should never change the process-wide limit for other windows.
    var limit = rlimit()
    let available = getrlimit(RLIMIT_NOFILE, &limit) == 0 ? Int(clamping: limit.rlim_cur) : 256
    var window = max(1, min(concurrency, available - 64))
    var next = 0
    var inflight: [(fd: Int32, port: Int, deadline: UInt64)] = []
    var outcome = Outcome()
    var unansweredInARow = 0
    let timeoutNanos = UInt64(timeout * 1_000_000_000)

    func finish(_ fd: Int32, _ port: Int, error: Int32) {
      close(fd)
      switch error {
      case 0:
        lock.withLock { answeredCount += 1 }
        unansweredInARow = 0
        emit(.open(port))
      case ECONNREFUSED:
        lock.withLock { answeredCount += 1 }
        unansweredInARow = 0
      default:
        // ETIMEDOUT, EHOSTUNREACH and the like: worth another try.
        outcome.timedOut.append(port)
        unansweredInARow += 1
        if unansweredInARow >= stallLimit { outcome.stalled = true }
      }
    }

    while (next < ports.count || !inflight.isEmpty) && !isCancelled && !outcome.stalled {
      if let deadline, DispatchTime.now().uptimeNanoseconds >= deadline {
        outcome.deadlineReached = true
        break
      }
      while inflight.count < window && next < ports.count {
        let port = ports[next]
        let fd = makeSocket()
        if fd < 0 {
          let error = errno
          // Nothing in flight to wait for: retrying would fail the same way.
          if inflight.isEmpty { outcome.socketError = error; break }
          // Out of descriptors: shrink the window and drain first.
          window = max(1, inflight.count)
          break
        }
        next += 1
        outcome.attempted += 1
        Self.configure(fd)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var target = address
        target.sin_port = in_port_t(UInt16(port).bigEndian)
        let result = withUnsafePointer(to: &target) {
          $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
          }
        }
        if result == 0 {
          finish(fd, port, error: 0)
        } else if errno == EINPROGRESS {
          inflight.append((fd, port, DispatchTime.now().uptimeNanoseconds + timeoutNanos))
        } else {
          finish(fd, port, error: errno)
        }
      }
      if outcome.socketError != nil { break }
      if inflight.isEmpty { continue }
      var fds = inflight.map { pollfd(fd: $0.fd, events: Int16(POLLOUT), revents: 0) }
      _ = poll(&fds, nfds_t(fds.count), 20)
      let now = DispatchTime.now().uptimeNanoseconds
      var waiting: [(fd: Int32, port: Int, deadline: UInt64)] = []
      waiting.reserveCapacity(inflight.count)
      for (i, entry) in inflight.enumerated() {
        if fds[i].revents != 0 {
          var error: Int32 = 0
          var length = socklen_t(MemoryLayout<Int32>.size)
          getsockopt(entry.fd, SOL_SOCKET, SO_ERROR, &error, &length)
          finish(entry.fd, entry.port, error: error)
        } else if now >= entry.deadline {
          finish(entry.fd, entry.port, error: ETIMEDOUT)
        } else {
          waiting.append(entry)
        }
      }
      inflight = waiting
    }
    for entry in inflight { close(entry.fd) }
    if !isCancelled { emit(.finished(outcome)) }
  }

  /// No SIGPIPE, and close with a reset so finished probes leave nothing in TIME_WAIT.
  static func configure(_ fd: Int32) {
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    var off = linger(l_onoff: 1, l_linger: 0)
    setsockopt(fd, SOL_SOCKET, SO_LINGER, &off, socklen_t(MemoryLayout<linger>.size))
  }

  /// Blocking connect with a timeout, for a single port.
  static func connect(_ fd: Int32, _ address: sockaddr_in, port: Int, timeout: TimeInterval) -> Bool {
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    var target = address
    target.sin_port = in_port_t(UInt16(port).bigEndian)
    let result = withUnsafePointer(to: &target) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    if result == 0 { return true }
    guard errno == EINPROGRESS else { return false }
    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
    guard poll(&pfd, 1, Int32(timeout * 1000)) == 1 else { return false }
    var error: Int32 = 0
    var length = socklen_t(MemoryLayout<Int32>.size)
    getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length)
    return error == 0
  }
}
