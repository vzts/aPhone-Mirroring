import Darwin
import XCTest
@testable import ADBKit

final class ADBPortFinderTests: XCTestCase {
  // MARK: port order

  func test_candidatePorts_preferredAndOddFirst_thenEven() {
    let phases = ADBPortFinder.candidatePorts(in: 32768...32775, preferred: [5555, 32771, 5555, 0, 70000])
    XCTAssertEqual(phases, [[5555, 32771, 32769, 32773, 32775], [32768, 32770, 32772, 32774]])
  }

  func test_candidatePorts_defaultRangeCoversEveryPortOnce() {
    let phases = ADBPortFinder.candidatePorts(in: 32768...60999, preferred: [5555])
    let all = phases.flatMap { $0 }
    XCTAssertEqual(all.count, 60999 - 32768 + 1 + 1)
    XCTAssertEqual(Set(all).count, all.count)
    // Every port seen on a Galaxy S23 today was odd, and lands in the first phase.
    for port in [34999, 36065, 40131, 43387, 44269, 36709, 34597, 35791, 35851, 40143] {
      XCTAssertTrue(phases[0].contains(port), "\(port)")
    }
  }

  func test_candidatePorts_oddLowerBound() {
    XCTAssertEqual(ADBPortFinder.candidatePorts(in: 3...6, preferred: []), [[3, 5], [4, 6]])
  }

  // MARK: packets

  func test_connectPacket_header() {
    let packet = [UInt8](ADBPortFinder.connectPacket())
    XCTAssertEqual(Array(packet[0..<4]), Array("CNXN".utf8))
    let payload = Array("host::\0".utf8)
    XCTAssertEqual(packet.count, 24 + payload.count)
    XCTAssertEqual(Array(packet[24...]), payload)
    func word(_ i: Int) -> UInt32 {
      UInt32(packet[i]) | UInt32(packet[i + 1]) << 8 | UInt32(packet[i + 2]) << 16 | UInt32(packet[i + 3]) << 24
    }
    XCTAssertEqual(word(4), 0x0100_0001)
    XCTAssertEqual(word(12), UInt32(payload.count))
    XCTAssertEqual(word(20), ~word(0))
  }

  func test_serviceFromReply() {
    XCTAssertEqual(ADBPortFinder.service(fromReply: Self.header("STLS")), .tls)
    XCTAssertEqual(ADBPortFinder.service(fromReply: Self.header("AUTH")), .plain)
    XCTAssertEqual(ADBPortFinder.service(fromReply: Self.header("CNXN")), .plain)
    XCTAssertNil(ADBPortFinder.service(fromReply: Self.header("WRTE")))
    XCTAssertNil(ADBPortFinder.service(fromReply: Data("HTTP/1.1 400 Bad Request\r\n\r\n".utf8)))
    XCTAssertNil(ADBPortFinder.service(fromReply: Self.header("STLS").prefix(20)))
    var badMagic = [UInt8](Self.header("STLS"))
    badMagic[20] ^= 0xff
    XCTAssertNil(ADBPortFinder.service(fromReply: Data(badMagic)))
  }

  // MARK: real sockets

  func test_find_tlsPortAmongOtherListeners() async throws {
    let silent = try FakeService(reply: nil)
    let tcpip = try FakeService(reply: Self.header("AUTH"))
    let wireless = try FakeService(reply: Self.header("STLS"))
    defer { silent.stop(); tcpip.stop(); wireless.stop() }
    let ports = [silent.port, tcpip.port, wireless.port]
    let options = ADBPortFinder.Options(range: ports.min()! - 40...ports.max()! + 40, preferred: [], timeout: 0.5)
    let match = try await ADBPortFinder.find(host: "127.0.0.1", options: options)
    XCTAssertEqual(match, ADBPortFinder.Match(port: wireless.port, service: .tls))
  }

  func test_find_fallsBackToTcpip() async throws {
    let tcpip = try FakeService(reply: Self.header("CNXN"))
    defer { tcpip.stop() }
    let options = ADBPortFinder.Options(range: tcpip.port - 20...tcpip.port + 20, preferred: [], timeout: 0.5)
    let match = try await ADBPortFinder.find(host: "127.0.0.1", options: options)
    XCTAssertEqual(match, ADBPortFinder.Match(port: tcpip.port, service: .plain))
  }

  func test_find_preferredPortOutsideRange() async throws {
    let wireless = try FakeService(reply: Self.header("STLS"))
    defer { wireless.stop() }
    let options = ADBPortFinder.Options(range: 1...2, preferred: [wireless.port], timeout: 0.5)
    let match = try await ADBPortFinder.find(host: "127.0.0.1", options: options)
    XCTAssertEqual(match?.port, wireless.port)
  }

  func test_find_oddPortsOnly_skipsEvenPorts() async throws {
    var wireless = try FakeService(reply: Self.header("STLS"))
    var spare: [FakeService] = []
    while wireless.port % 2 != 0 {   // need one on an even port
      spare.append(wireless)
      wireless = try FakeService(reply: Self.header("STLS"))
    }
    spare.forEach { $0.stop() }   // one may sit on the odd port next door
    defer { wireless.stop() }
    let range = wireless.port - 1...wireless.port + 1
    let odd = ADBPortFinder.Options(range: range, preferred: [], timeout: 0.5, includeEvenPorts: false)
    let skipped = try await ADBPortFinder.find(host: "127.0.0.1", options: odd)
    XCTAssertNil(skipped)
    let all = ADBPortFinder.Options(range: range, preferred: [], timeout: 0.5)
    let found = try await ADBPortFinder.find(host: "127.0.0.1", options: all)
    XCTAssertEqual(found?.port, wireless.port)
  }

  func test_find_nothingListening() async throws {
    let silent = try FakeService(reply: nil)
    defer { silent.stop() }
    let options = ADBPortFinder.Options(range: silent.port - 20...silent.port + 20, preferred: [], timeout: 0.5)
    let match = try await ADBPortFinder.find(host: "127.0.0.1", options: options)
    XCTAssertNil(match)
  }

  func test_find_invalidHost() async {
    do {
      _ = try await ADBPortFinder.find(host: "no such host.invalid")
      XCTFail("expected an error")
    } catch {
      XCTAssertEqual(error as? ADBPortFinder.FindError, .invalidHost("no such host.invalid"))
    }
  }

  func test_find_unreachableHost() async {
    // TEST-NET-1: nothing there.
    do {
      _ = try await ADBPortFinder.find(host: "192.0.2.1")
      XCTFail("expected an error")
    } catch {
      XCTAssertEqual(error as? ADBPortFinder.FindError, .unreachable)
    }
  }

  func test_find_stopsWhenCancelled() async throws {
    let task = Task {
      try await ADBPortFinder.find(host: "127.0.0.1", options: .init(range: 1024...65535, concurrency: 8))
    }
    try await Task.sleep(for: .milliseconds(300))
    let started = ContinuousClock.now
    task.cancel()
    _ = try? await task.value
    XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
  }

  // MARK: bounded time

  // 192.0.2.1 (TEST-NET-1) never answers. Skipping the knock makes it a phone
  // that answered it and then went quiet (Wi-Fi sleep, left the network).

  func test_find_stopsWhenThePhoneGoesQuiet() async {
    let options = ADBPortFinder.Options(range: 40000...43999, preferred: [], timeout: 0.3, stallLimit: 768)
    let started = ContinuousClock.now
    do {
      _ = try await ADBPortFinder.find(host: "192.0.2.1", options: options, checkReachable: false)
      XCTFail("expected an error")
    } catch {
      XCTAssertEqual(error as? ADBPortFinder.FindError, .unreachable)
    }
    // Before: every port timed out, then each got a 2.5 s retry, 64 at a time.
    XCTAssertLessThan(ContinuousClock.now - started, .seconds(3))
  }

  func test_find_noSecondTryWhenMostPortsStayedSilent() async {
    // Fewer ports than the stall limit: the first try just ends with all silent.
    let options = ADBPortFinder.Options(range: 40000...40199, preferred: [], timeout: 0.3, stallLimit: .max)
    let started = ContinuousClock.now
    do {
      _ = try await ADBPortFinder.find(host: "192.0.2.1", options: options, checkReachable: false)
      XCTFail("expected an error")
    } catch {
      XCTAssertEqual(error as? ADBPortFinder.FindError, .unreachable)
    }
    // A second try of 100 ports at 2.5 s, 64 at a time, would take 5 s.
    XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
  }

  func test_find_givesUpAtTheTimeLimit() async {
    // Slow ports and no stall detection: only the time limit ends it.
    let options = ADBPortFinder.Options(range: 30000...59999, preferred: [], concurrency: 16, timeout: 5,
                                        timeLimit: 1, stallLimit: .max)
    let started = ContinuousClock.now
    let match = try? await ADBPortFinder.find(host: "192.0.2.1", options: options, checkReachable: false)
    XCTAssertNil(match ?? nil)
    XCTAssertLessThan(ContinuousClock.now - started, .seconds(3))
  }

  func test_sweep_stopsWhenNoSocketCanBeOpened() async throws {
    let address = try ADBPortFinder.ipv4Address("127.0.0.1")
    let sweep = PortSweep(address: address, ports: Array(40000...40100), concurrency: 8, timeout: 0.5,
                          makeSocket: { errno = EMFILE; return -1 })
    let finished = expectation(description: "sweep finished")
    let result = OutcomeBox()
    Task {
      for await event in sweep.events() {
        if case .finished(let outcome) = event { result.set(outcome) }
      }
      finished.fulfill()
    }
    // Before: with nothing in flight it retried the same failing socket() forever.
    await fulfillment(of: [finished], timeout: 3)
    XCTAssertEqual(result.value?.socketError, EMFILE)
    XCTAssertEqual(result.value?.attempted, 0)
  }

  // MARK: ARP table

  func test_arpParse() {
    func message(_ ip: [UInt8], mac: [UInt8]?, name: [UInt8] = []) -> [UInt8] {
      var inet = [UInt8](repeating: 0, count: 16)
      inet[0] = 16; inet[1] = UInt8(AF_INET)
      inet.replaceSubrange(4..<8, with: ip)
      var link = [UInt8](repeating: 0, count: 20)
      link[0] = 20; link[1] = UInt8(AF_LINK); link[4] = 6
      link[5] = UInt8(name.count); link[6] = UInt8(mac?.count ?? 0)
      let data = name + (mac ?? [])
      link.replaceSubrange(8..<8 + data.count, with: data)
      var msg = [UInt8](repeating: 0, count: MemoryLayout<rt_msghdr>.size) + inet + link
      msg[0] = UInt8(msg.count & 0xff); msg[1] = UInt8(msg.count >> 8)
      return msg
    }
    let dump = message([192, 168, 0, 4], mac: [0x06, 0x4d, 0x65, 0xd7, 0xea, 0xda])
      + message([192, 168, 0, 110], mac: nil)   // incomplete: no answer yet
      + message([192, 168, 0, 1], mac: [0xb0, 0x38, 0x6c, 0x1b, 0x9f, 0xf8], name: Array("en0".utf8))
    XCTAssertEqual(ARPTable.parse(dump), ["192.168.0.4": "06:4d:65:d7:ea:da", "192.168.0.1": "b0:38:6c:1b:9f:f8"])
    XCTAssertEqual(ARPTable.parse(Array(dump.prefix(10))), [:])
  }

  func test_arpFormat() {
    XCTAssertEqual(ARPTable.format([0x6, 0x4d, 0x65, 0xd7, 0xea, 0xda]), "06:4d:65:d7:ea:da")
  }

  func test_hardwareAddress_nothingThere() async {
    let address = await ARPTable.hardwareAddress(of: "192.0.2.1")
    XCTAssertNil(address)
  }

  // MARK: helpers

  static func header(_ command: String) -> Data {
    let bytes = Array(command.utf8)
    let value = UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
    var data = Data()
    for word in [value, 0x0100_0000, 0, 0, 0, ~value] {
      withUnsafeBytes(of: word.littleEndian) { data.append(contentsOf: $0) }
    }
    return data
  }
}

final class OutcomeBox: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: PortSweep.Outcome?
  var value: PortSweep.Outcome? { lock.withLock { stored } }
  func set(_ outcome: PortSweep.Outcome) { lock.withLock { stored = outcome } }
}

/// A TCP listener on 127.0.0.1 that reads one adb header and answers with
/// `reply` (or nothing), like adbd or some other service on the phone.
final class FakeService: @unchecked Sendable {
  let port: Int
  private let fd: Int32
  private let lock = NSLock()
  private var stopped = false
  private let done = DispatchSemaphore(value: 0)

  init(reply: Data?) throws {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    self.fd = fd
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let bound = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard bound == 0, listen(fd, 16) == 0 else { throw POSIXError(.EADDRINUSE) }
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
    }
    port = Int(UInt16(bigEndian: address.sin_port))
    let listener = fd
    Thread { [self] in
      while !lock.withLock({ stopped }) {
        var pfd = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        guard poll(&pfd, 1, 50) == 1 else { continue }
        let client = accept(listener, nil, nil)
        if client < 0 { continue }
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var buffer = [UInt8](repeating: 0, count: 64)
        let got = recv(client, &buffer, buffer.count, 0)
        if got >= 24, let reply {
          _ = reply.withUnsafeBytes { send(client, $0.baseAddress, $0.count, 0) }
        }
        close(client)
      }
      close(listener)
      done.signal()
    }.start()
  }

  func stop() {
    lock.withLock { stopped = true }
    done.wait()
  }
}
