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

  // MARK: loopback fixtures only

  func test_find_tlsPortAmongOtherListeners() async throws {
    let silent = try FakeService(reply: nil)
    let tcpip = try FakeService(reply: Self.header("AUTH"))
    let wireless = try FakeService(reply: Self.header("STLS"))
    defer { silent.stop(); tcpip.stop(); wireless.stop() }
    let ports = [silent.port, tcpip.port, wireless.port]
    let options = ADBPortFinder.Options(range: 0...0, preferred: ports, timeout: 0.5)
    let match = try await ADBPortFinder.find(host: "127.0.0.1", options: options, checkReachable: false)
    XCTAssertEqual(match, ADBPortFinder.Match(port: wireless.port, service: .tls))
  }

  func test_find_fallsBackToTcpip() async throws {
    let tcpip = try FakeService(reply: Self.header("CNXN"))
    defer { tcpip.stop() }
    let options = ADBPortFinder.Options(range: tcpip.port...tcpip.port, preferred: [], timeout: 0.5)
    let match = try await ADBPortFinder.find(host: "127.0.0.1", options: options, checkReachable: false)
    XCTAssertEqual(match, ADBPortFinder.Match(port: tcpip.port, service: .plain))
  }

  func test_find_preferredPortOutsideRange() async throws {
    let wireless = try FakeService(reply: Self.header("STLS"))
    defer { wireless.stop() }
    let options = ADBPortFinder.Options(range: 0...0, preferred: [wireless.port], timeout: 0.5)
    let match = try await ADBPortFinder.find(host: "127.0.0.1", options: options, checkReachable: false)
    XCTAssertEqual(match?.port, wireless.port)
  }

  func test_find_oddPortsOnly_skipsEvenPorts() async throws {
    var wireless = try FakeService(reply: Self.header("STLS"))
    var spare: [FakeService] = []
    defer { spare.forEach { $0.stop() }; wireless.stop() }
    while wireless.port % 2 != 0 {
      guard spare.count < 24 else { throw XCTSkip("Could not reserve an even loopback port") }
      spare.append(wireless)
      wireless = try FakeService(reply: Self.header("STLS"))
    }
    let range = wireless.port...wireless.port
    let odd = ADBPortFinder.Options(range: range, preferred: [], timeout: 0.5, includeEvenPorts: false)
    let skipped = try await ADBPortFinder.find(host: "127.0.0.1", options: odd, checkReachable: false)
    XCTAssertNil(skipped)
    let all = ADBPortFinder.Options(range: range, preferred: [], timeout: 0.5)
    let found = try await ADBPortFinder.find(host: "127.0.0.1", options: all, checkReachable: false)
    XCTAssertEqual(found?.port, wireless.port)
  }

  func test_find_nothingListening() async throws {
    let silent = try FakeService(reply: nil)
    defer { silent.stop() }
    let options = ADBPortFinder.Options(range: silent.port...silent.port, preferred: [], timeout: 0.5)
    let match = try await ADBPortFinder.find(host: "127.0.0.1", options: options, checkReachable: false)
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

  func test_find_stopsWhenCancelled() async {
    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await ADBPortFinder.find(host: "127.0.0.1")
    }
    do {
      _ = try await task.value
      XCTFail("A cancelled operation started")
    } catch { XCTAssertTrue(error is CancellationError) }
  }

  // MARK: bounded time

  func test_find_stopsWhenThePhoneGoesQuiet() {
    let outcome = PortSweep.Outcome(attempted: 3, timedOut: [3], stalled: true)
    XCTAssertThrowsError(try outcome.validate(firstTry: false)) { error in
      XCTAssertEqual(error as? ADBPortFinder.FindError, .unreachable)
    }
  }

  func test_find_noSecondTryWhenMostPortsStayedSilent() {
    let outcome = PortSweep.Outcome(attempted: 3, timedOut: [2, 3])
    XCTAssertThrowsError(try outcome.validate(firstTry: true)) { error in
      XCTAssertEqual(error as? ADBPortFinder.FindError, .unreachable)
    }
  }

  func test_find_givesUpAtTheTimeLimit() async throws {
    let match = try await ADBPortFinder.find(host: "127.0.0.1", options: .init(timeLimit: 0))
    XCTAssertNil(match)
  }

  func testInvalidLimitsFailBeforeOpeningSockets() async {
    for options in [ADBPortFinder.Options(timeout: .nan), .init(retryTimeout: -.infinity),
                    .init(timeLimit: .infinity), .init(concurrency: .max)] {
      do {
        _ = try await ADBPortFinder.find(host: "127.0.0.1", options: options)
        XCTFail("Invalid option accepted")
      } catch { XCTAssertEqual(error as? ADBPortFinder.FindError, .socketFailed(EINVAL)) }
    }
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
    let dump = message([192, 0, 2, 4], mac: [0x02, 0, 0, 0, 0, 0xab])
      + message([192, 0, 2, 110], mac: nil)   // incomplete: no answer yet
      + message([192, 0, 2, 1], mac: [0x02, 0, 0, 0, 0, 1], name: Array("en0".utf8))
    XCTAssertEqual(ARPTable.parse(dump), ["192.0.2.4": "02:00:00:00:00:ab", "192.0.2.1": "02:00:00:00:00:01"])
    XCTAssertEqual(ARPTable.parse(Array(dump.prefix(10))), [:])
    var malformed = message([192, 0, 2, 4], mac: [2, 0, 0, 0, 0, 1])
    malformed[MemoryLayout<rt_msghdr>.size + 16] = 8
    XCTAssertTrue(ARPTable.parse(malformed).isEmpty)
  }

  func test_arpFormat() {
    XCTAssertEqual(ARPTable.format([0x02, 0, 0, 0, 0, 0xab]), "02:00:00:00:00:ab")
  }

  func test_hardwareAddress_nothingThere() async {
    let address = await ARPTable.hardwareAddress(of: "invalid host")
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
