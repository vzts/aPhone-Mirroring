import Darwin
import os
import XCTest
@testable import ADBKit

private func frame(_ id: String, _ value: UInt32, _ data: Data = Data()) -> Data {
  Data(id.utf8) + withUnsafeBytes(of: value.littleEndian, Data.init(_:)) + data
}

private func request(_ id: String, _ text: String) -> Data {
  frame(id, UInt32(text.utf8.count), Data(text.utf8))
}

private let okay = Data("OKAY".utf8)
private let transport = ADBConnection.frame("host:transport:phone")

/// Exercise real framing and connection lifetimes without using a device.
private extension FakeService {
  convenience init(script: [(Data, Data)]) throws {
    try self.init { client in
      for (expected, response) in script {
        var data = Data(count: expected.count)
        let count = data.withUnsafeMutableBytes { recv(client, $0.baseAddress, $0.count, MSG_WAITALL) }
        guard count == expected.count, data == expected else {
          XCTFail("Expected \(expected as NSData), received \(data.prefix(max(0, count)) as NSData)")
          return
        }
        if !response.isEmpty {
          let written = response.withUnsafeBytes { send(client, $0.baseAddress, $0.count, 0) }
          XCTAssertEqual(written, response.count)
        }
      }
    }
  }

  convenience init(sync: [(Data, Data)]) throws {
    try self.init(script: [(transport, okay), (ADBConnection.frame("sync:"), okay)] + sync)
  }

  var adb: ADBClient { ADBClient(config: .init(serverPort: port)) }
}

final class SyncTransferTests: XCTestCase {
  private func scratchDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
    return dir
  }

  func testListStatAndReceiveReuseOneConnection() async throws {
    let directory = frame("DENT", 0o100644) + frame("", 3) + frame("", 20)
      + frame("", 3, Data("한".utf8)) + frame("DONE", 0, Data(count: 12))
    let server = try FakeService(sync: [
      (request("LIST", "/"), directory),
      (request("STAT", "/한"), frame("STAT", 0o100644) + frame("", 3) + frame("", 20)),
      (request("RECV", "/한"), request("DATA", "a") + request("DATA", "bc") + frame("DONE", 0)),
      (frame("QUIT", 0), Data()),
    ])
    defer { server.stop() }
    let dir = try scratchDirectory()
    let local = dir.appendingPathComponent("existing")
    try Data("old".utf8).write(to: local)
    try await server.adb.withSyncSession(serial: "phone") { session in
      let entries = try await session.list("/")
      let entry = try await session.stat("/한")
      XCTAssertEqual(entries, [entry])
      XCTAssertEqual(entry, SyncEntry(mode: 0o100644, size: 3, mtime: 20, name: "한"))
      try await session.recv("/한", into: local, total: 3)
    }
    XCTAssertEqual(try Data(contentsOf: local), Data("abc".utf8))
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["existing"])
  }

  func testInterruptedDownloadPreservesOriginalAndCleansUp() async throws {
    let dir = try scratchDirectory()
    let local = dir.appendingPathComponent("existing")
    let original = Data("original".utf8)
    try original.write(to: local)
    for reply in [frame("DATA", 3, Data([1])), frame("DATA", .max),
                  frame("DONE", 0), request("FAIL", "missing"), frame("ABCD", 0)] {
      let server = try FakeService(sync: [(request("RECV", "/file"), reply)])
      defer { server.stop() }
      do {
        try await server.adb.withSyncSession(serial: "phone") { session in
          try await session.recv("/file", into: local, total: 3)
        }
        XCTFail("Incomplete download succeeded")
      } catch {
        XCTAssertEqual(try Data(contentsOf: local), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["existing"])
      }
    }
  }

  func testDownloadLimitStopsBeforeReadingBody() async throws {
    let server = try FakeService(sync: [(request("RECV", "/growing"), frame("DATA", 3))])
    defer { server.stop() }
    let dir = try scratchDirectory()
    do {
      try await server.adb.withSyncSession(serial: "phone") {
        try await $0.recv("/growing", into: dir.appendingPathComponent("file"), maximumBytes: 2)
      }
      XCTFail("Accepted a file larger than the limit")
    } catch {
      XCTAssertTrue(error.localizedDescription.contains("size limit"))
      XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [])
    }
  }

  func testLargeListingSpansChunksAndLeavesTheNextRequestAligned() async throws {
    var directory = Data()
    for index in 0..<10_000 {
      let name = Data("사진-\(index).jpg".utf8)
      directory.append(frame("DENT", 0o100644))
      directory.append(frame("", UInt32(index)))
      directory.append(frame("", 123))
      directory.append(frame("", UInt32(name.count), name))
    }
    directory.append(frame("DONE", 0, Data(count: 12)))
    let server = try FakeService(sync: [
      (request("LIST", "/pictures"), directory),
      (request("STAT", "/pictures/x"), frame("STAT", 0o100644) + frame("", 56) + frame("", 12)),
      (frame("QUIT", 0), Data()),
    ])
    defer { server.stop() }
    try await server.adb.withSyncSession(serial: "phone") { session in
      let entries = try await session.list("/pictures")
      XCTAssertEqual(entries.count, 10_000)
      for (index, entry) in entries.enumerated() {
        XCTAssertEqual(entry.name, "사진-\(index).jpg")
        XCTAssertEqual(entry.size, UInt32(index))
      }
      let after = try await session.stat("/pictures/x")
      XCTAssertEqual(after.size, 56)
    }
  }

  func testSyncTimeoutOnlyCountsIdleTime() async throws {
    let server = try FakeService(serial: "phone") { command, client in
      XCTAssertEqual(command, "sync:")
      XCTAssertEqual(try client.packet("LIST"), Data("/".utf8))
      // Partial fields keep arriving for longer than the timeout, then stall.
      for byte in "DONE".utf8 {
        usleep(60_000)
        try client.write(Data([byte]))
      }
      var byte: UInt8 = 0
      XCTAssertEqual(recv(client.socket, &byte, 1, 0), 0)
    }
    defer { server.stop() }
    let adb = ADBClient(config: .init(serverPort: server.port, serviceTimeout: .milliseconds(175)))
    let started = ContinuousClock.now
    do {
      _ = try await adb.withSyncSession(serial: "phone") { try await $0.list("/") }
      XCTFail("Incomplete listing succeeded")
    } catch {
      XCTAssertEqual(error as? POSIXError, POSIXError(.ETIMEDOUT))
      XCTAssertGreaterThanOrEqual(started.duration(to: .now), .milliseconds(375))
    }
  }

  func testSilentServiceClosesConnectionOnTimeout() async throws {
    let server = try FakeService { client in
      var bytes = [UInt8](repeating: 0, count: 64)
      XCTAssertGreaterThan(recv(client, &bytes, bytes.count, 0), 0)
      XCTAssertEqual(recv(client, &bytes, bytes.count, 0), 0)
    }
    defer { server.stop() }
    let adb = ADBClient(config: .init(serverPort: server.port, serviceTimeout: .milliseconds(120)))
    do {
      _ = try await adb.listDevices()
      XCTFail("Silent service returned a list")
    } catch {
      XCTAssertEqual(error as? POSIXError, POSIXError(.ETIMEDOUT))
    }
  }

  func testShellWithNoEOFHasSeparateDeadline() async throws {
    let server = try FakeService { client in
      var bytes = [UInt8](repeating: 0, count: 64)
      for command in [transport, ADBConnection.frame("shell:silent")] {
        XCTAssertEqual(recv(client, &bytes, command.count, MSG_WAITALL), command.count)
        XCTAssertEqual(Data(bytes.prefix(command.count)), command)
        _ = okay.withUnsafeBytes { send(client, $0.baseAddress, $0.count, 0) }
      }
      XCTAssertEqual(recv(client, &bytes, bytes.count, 0), 0)
    }
    defer { server.stop() }
    do {
      _ = try await server.adb.shell("silent", serial: "phone", timeout: .milliseconds(100))
      XCTFail("Shell had no deadline")
    } catch {
      XCTAssertEqual(error as? POSIXError, POSIXError(.ETIMEDOUT))
    }
  }

  func testPullNeverReplacesAnExistingFolder() async throws {
    let dir = try scratchDirectory()
    let folder = dir.appendingPathComponent("folder")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    let file = folder.appendingPathComponent("keep")
    try Data().write(to: file)
    let server = try FakeService(sync: [(request("RECV", "/file"), frame("DONE", 0))])
    defer { server.stop() }
    do {
      try await server.adb.pull(remotePath: "/file", localPath: folder, serial: "phone")
      XCTFail("Replaced a directory")
    } catch {
      XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
      XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["folder"])
    }
  }

  func testPushSendsContentsAndClampsPreEpochModificationTime() async throws {
    let file = try scratchDirectory().appendingPathComponent("source")
    try Data("bytes".utf8).write(to: file)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: -100)], ofItemAtPath: file.path)
    let server = try FakeService(sync: [
      (request("SEND", "/file,420"), Data()),
      (request("DATA", "bytes"), Data()),
      (frame("DONE", 0), frame("OKAY", 0)),
      (frame("QUIT", 0), Data()),
    ])
    defer { server.stop() }
    try await server.adb.push(localPath: file, remotePath: "/file", serial: "phone")
  }

  func testTraversalAndEmptyNamesAreNeverReturned() async throws {
    for name in ["", "../bad", "/file", "a/b", "a\0b"] {
      let reply = frame("DENT", 0o100644) + Data(count: 8) + frame("", UInt32(name.utf8.count), Data(name.utf8))
      let server = try FakeService(sync: [(request("LIST", "/"), reply)])
      defer { server.stop() }
      do {
        _ = try await server.adb.withSyncSession(serial: "phone") { try await $0.list("/") }
        XCTFail("Invalid path was accepted")
      } catch { XCTAssertTrue(error.localizedDescription.contains("directory entry")) }
    }
  }

  func testReversePropagatesSecondFailure() async throws {
    let reverse = ADBConnection.frame("reverse:forward:localabstract:socket;tcp:12345")
    let server = try FakeService(script: [(transport, okay), (reverse, Data("OKAYFAIL0004busy".utf8))])
    defer { server.stop() }
    do {
      try await server.adb.reverse(remoteUnixSocket: "socket", localPort: 12345, serial: "phone")
      XCTFail("Rejected reverse reported as success")
    } catch { XCTAssertTrue(error.localizedDescription.contains("busy")) }
  }

  func testBatchUploadReusesTransportAndReportsMonotonicProgress() async throws {
    let dir = try scratchDirectory()
    let files = ["first", "second"].map { dir.appendingPathComponent($0) }
    var script: [(Data, Data)] = []
    for local in files {
      let name = local.lastPathComponent
      try Data(name.utf8).write(to: local)
      try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 10)], ofItemAtPath: local.path)
      script += [
        (request("STAT", "/dest/\(name)"), frame("STAT", 0) + Data(count: 8)),
        (request("SEND", "/dest/\(name),420"), Data()),
        (request("DATA", name), Data()),
        (frame("DONE", 10), frame("OKAY", 0)),
      ]
    }
    let server = try FakeService(sync: script + [(frame("QUIT", 0), Data())])
    defer { server.stop() }
    let states = OSAllocatedUnfairLock(initialState: [FileTransferProgress]())
    try await server.adb.upload(files, to: "/dest", serial: "phone") { sample in
      states.withLock { $0.append(sample) }
    }
    let samples = states.withLock { $0 }
    XCTAssertEqual(samples.map(\.batchFraction), [0, 5.0/11, 5.0/11, 1])
    XCTAssertEqual(samples.last?.fileCount, 2)
    XCTAssertEqual(samples.last?.currentIndex, 1)
    XCTAssertEqual(samples.last?.currentName, "second")
  }

  func testExistingUploadPublishesOnlyAfterSendSucceeds() async throws {
    let source = try scratchDirectory().appendingPathComponent("one's.txt")
    try Data("new".utf8).write(to: source)
    for success in [true, false] {
      let staging = OSAllocatedUnfairLock(initialState: "")
      let commands = OSAllocatedUnfairLock(initialState: [String]())
      let service = try FakeService(serial: "phone") { command, connection in
        if command == "sync:" {
          XCTAssertEqual(try connection.packet("STAT"), Data("/dest/one's.txt".utf8))
          try connection.write(frame("STAT", 0o100644) + frame("", 3) + frame("", 1))
          let target = String(decoding: try connection.packet("SEND"), as: UTF8.self)
          XCTAssertTrue(target.hasPrefix("/dest/.aphone-"))
          XCTAssertTrue(target.hasSuffix(".partial,420"))
          staging.withLock { $0 = String(target.dropLast(4)) }
          XCTAssertEqual(try connection.packet("DATA"), Data("new".utf8))
          XCTAssertEqual(try connection.read(4), Data("DONE".utf8))
          _ = try connection.read(4)
          try connection.write(success ? frame("OKAY", 0) : request("FAIL", "disk full"))
          if success { XCTAssertEqual(try connection.read(8), frame("QUIT", 0)) }
        } else {
          commands.withLock { $0.append(command) }
          try connection.write(Data("OK\n".utf8))
        }
      }
      defer { service.stop() }
      do {
        try await service.adb.upload([source], to: "/dest", serial: "phone") { _ in }
        XCTAssertTrue(success)
      } catch {
        XCTAssertFalse(success)
        XCTAssertTrue(error.localizedDescription.contains("disk full"))
      }
      let tmp = staging.withLock { "'\($0)'" }
      let dst = "'/dest/one'\\''s.txt'"
      let expected = success ? "[ ! -L \(dst) ] && [ -f \(dst) ] && mv \(tmp) \(dst)" : "rm -f \(tmp)"
      XCTAssertEqual(commands.withLock { $0 }, ["shell:(\(expected)) && echo OK"])
    }
  }

  func testUploadRejectsLinksAndDuplicateDestinationsBeforeWriting() async throws {
    let dir = try scratchDirectory()
    let source = dir.appendingPathComponent("source")
    let link = dir.appendingPathComponent("link")
    try Data("source".utf8).write(to: source)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
    let adb = ADBClient(config: .init(serverPort: 0))
    for paths in [[link], [source, source]] {
      do {
        try await adb.upload(paths, to: "/dest", serial: "phone") { _ in }
        XCTFail("Unsafe input accepted")
      } catch {
        XCTAssertTrue(error.localizedDescription.contains("unsupported") || error.localizedDescription.contains("duplicate"))
      }
    }
    let service = try FakeService(sync: [
      (request("STAT", "/dest/source"), frame("STAT", 0o120777) + Data(count: 8))
    ])
    defer { service.stop() }
    do {
      try await service.adb.upload([source], to: "/dest", serial: "phone") { _ in }
      XCTFail("Tried to follow a remote symlink")
    } catch { XCTAssertTrue(error.localizedDescription.contains("regular file")) }
  }

  func testCancellationClosesBlockedRead() async throws {
    let server = try FakeService { client in
      var byte: UInt8 = 0
      // The fixture itself times out after one second if the stream leaks.
      XCTAssertEqual(recv(client, &byte, 1, 0), 0)
    }
    defer { server.stop() }
    let connection = ADBConnection(port: server.port)
    try await connection.open()
    let task = Task { try await connection.readExact(4) }
    try await Task.sleep(for: .milliseconds(20))
    let start = ContinuousClock.now
    task.cancel()
    do {
      _ = try await task.value
      XCTFail("Read after cancellation")
    } catch {
      XCTAssertLessThan(start.duration(to: .now), .milliseconds(700))
    }
    connection.close()
  }

  func testFailedCommandContainingOKInFileNameIsNotSuccessful() async throws {
    let command = "mkdir '/OK'"
    let server = try FakeService(script: [
      (transport, okay),
      (ADBConnection.frame("shell:(\(command)) && echo OK"), okay + Data("mkdir: /OK: exists\n".utf8)),
    ])
    defer { server.stop() }
    do {
      try await server.adb.runFileCommand(command, serial: "phone")
      XCTFail("Error was silently swallowed")
    } catch { XCTAssertTrue(error.localizedDescription.contains("exists")) }
  }
}
