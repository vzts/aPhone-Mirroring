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
