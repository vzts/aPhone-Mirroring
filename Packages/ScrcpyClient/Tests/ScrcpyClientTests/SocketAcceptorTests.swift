import XCTest
import Network
@testable import ScrcpyClient

final class SocketAcceptorTests: XCTestCase {
  /// A server that dies before connecting used to cost the full socket
  /// timeout for every fallback step.
  func test_abort_failsAWaitingAcceptAtOnce() async throws {
    let acceptor = try SocketAcceptor(expected: 1)
    _ = try await acceptor.start()
    defer { Task { await acceptor.stop() } }

    let started = Date()
    async let waiting: NWConnection = acceptor.next(timeout: 10)
    try await Task.sleep(for: .milliseconds(100))
    await acceptor.abort("scrcpy-server exited before connecting")
    do {
      _ = try await waiting
      XCTFail("expected the accept to fail")
    } catch {
      XCTAssertLessThan(Date().timeIntervalSince(started), 2)
      XCTAssertTrue("\(error)".contains("exited before connecting"))
    }
  }

  func test_abort_failsLaterAcceptsWithoutWaiting() async throws {
    let acceptor = try SocketAcceptor(expected: 1)
    _ = try await acceptor.start()
    defer { Task { await acceptor.stop() } }
    await acceptor.abort("gone")
    let started = Date()
    do {
      _ = try await acceptor.next(timeout: 10)
      XCTFail("expected the accept to fail")
    } catch {
      XCTAssertLessThan(Date().timeIntervalSince(started), 1)
    }
  }

  /// The video socket can connect before the server dies; it's still handed out.
  func test_abort_keepsConnectionsThatAlreadyArrived() async throws {
    let acceptor = try SocketAcceptor(expected: 2)
    let port = try await acceptor.start()
    defer { Task { await acceptor.stop() } }

    let client = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
    client.start(queue: .global())
    defer { client.cancel() }
    let first = try await acceptor.next(timeout: 5)
    defer { first.cancel() }

    await acceptor.abort("gone")
    do {
      _ = try await acceptor.next(timeout: 5)
      XCTFail("nothing else will connect")
    } catch {}
  }
}
