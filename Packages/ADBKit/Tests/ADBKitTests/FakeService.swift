import Darwin
import Foundation
import XCTest
import os

/// Loopback fixture. The worker owns the listener until stop() joins it.
final class FakeService: Sendable {
  let port: Int
  private let stopped = OSAllocatedUnfairLock(initialState: false)
  private let done = DispatchGroup()

  convenience init(reply: Data?) throws {
    try self.init { client in
      var buffer = [UInt8](repeating: 0, count: 64)
      let got = recv(client, &buffer, buffer.count, 0)
      if got >= 24, let reply {
        _ = reply.withUnsafeBytes { send(client, $0.baseAddress, $0.count, 0) }
      }
    }
  }

  init(handler: @escaping @Sendable (Int32) -> Void) throws {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let bound = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard bound == 0, listen(fd, 16) == 0 else { close(fd); throw POSIXError(.EADDRINUSE) }
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
    }
    port = Int(UInt16(bigEndian: address.sin_port))
    let listener = fd
    done.enter()
    Thread { [self] in
      while !stopped.withLock({ $0 }) {
        var pfd = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        guard poll(&pfd, 1, 50) == 1 else { continue }
        let client = accept(listener, nil, nil)
        if client < 0 { continue }
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var flag: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &flag, socklen_t(MemoryLayout<Int32>.size))
        // File transfers and mirroring use shell and sync services concurrently.
        DispatchQueue.global().async(group: done) {
          handler(client)
          close(client)
        }
      }
      close(listener)
      done.leave()
    }.start()
  }

  func stop() {
    stopped.withLock { $0 = true }
    done.wait()
  }
}

/// A single loopback adb transport. Only the test worker owns this descriptor.
struct TestTransport {
  let socket: Int32

  func read(_ count: Int) throws -> Data {
    guard count > 0 else { return Data() }
    var bytes = Data(count: count)
    let size = bytes.withUnsafeMutableBytes { recv(socket, $0.baseAddress, count, MSG_WAITALL) }
    guard size == count else { throw POSIXError(.ECONNRESET) }
    return bytes
  }

  func write(_ data: Data) throws {
    let written = data.withUnsafeBytes { send(socket, $0.baseAddress, $0.count, 0) }
    guard written == data.count else { throw POSIXError(.EPIPE) }
  }

  func command() throws -> String {
    guard let length = Int(String(decoding: try read(4), as: UTF8.self), radix: 16) else {
      throw POSIXError(.EPROTO)
    }
    return try String(decoding: read(length), as: UTF8.self)
  }

  func packet(_ expected: String) throws -> Data {
    let id = String(decoding: try read(4), as: UTF8.self)
    let size = try read(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
    guard id == expected, size <= 65536 else { throw POSIXError(.EPROTO) }
    return try read(Int(size))
  }
}

extension FakeService {
  convenience init(serial: String, service: @escaping @Sendable (String, TestTransport) throws -> Void) throws {
    try self.init { fd in
      let client = TestTransport(socket: fd)
      do {
        XCTAssertEqual(try client.command(), "host:transport:\(serial)")
        try client.write(Data("OKAY".utf8))
        let request = try client.command()
        try client.write(Data("OKAY".utf8))
        try service(request, client)
      } catch {
        XCTFail("Unexpected test transport error: \(error)")
      }
    }
  }
}

/// Tests of command parsing never invoke the installed or bundled adb.
extension XCTestCase {
  func mockADB(script: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
    let executable = dir.appendingPathComponent("mock-adb")
    try Data("#!/bin/sh\n\(script)\n".utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    return executable
  }
}
