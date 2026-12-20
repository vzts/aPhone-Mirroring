import ADBKit
import AppKit
import SharedModels
import XCTest
import os

private func listing(_ entries: [SyncEntry]) -> Data {
  var bytes = Data()
  for entry in entries {
    bytes.append(contentsOf: "DENT".utf8)
    for field in [entry.mode, entry.size, entry.mtime, UInt32(entry.name.utf8.count)] {
      withUnsafeBytes(of: field.littleEndian) { bytes.append(contentsOf: $0) }
    }
    bytes.append(contentsOf: entry.name.utf8)
  }
  bytes.append(contentsOf: "DONE".utf8)
  bytes.append(Data(count: 16))
  return bytes
}

@MainActor
final class FilesViewModelTests: XCTestCase {
  private let device = Device(id: "phone", transport: .usb, state: .online)

  private func model(_ handler: @escaping @Sendable (String, TestTransport) throws -> Void) throws -> FilesViewModel {
    let service = try FakeService(serial: device.id, service: handler)
    addTeardownBlock { service.stop() }
    let adb = ADBClient(config: .init(serverPort: service.port, serviceTimeout: .seconds(2)))
    return FilesViewModel(device: device, adb: adb, cacheListings: false)
  }

  func testNewListingCancelsOldRequestAndKeepsFoldersFirst() async throws {
    let started = OSAllocatedUnfairLock(initialState: false)
    let entries = [
      SyncEntry(mode: 0o100644, size: 5, mtime: 1, name: "a"),
      SyncEntry(mode: 0o040700, size: 1, mtime: 2, name: "z"),
      SyncEntry(mode: 0o100644, size: 9, mtime: 3, name: "b")
    ]
    let model = try model { request, client in
      XCTAssertEqual(request, "sync:")
      let path = String(decoding: try client.packet("LIST"), as: UTF8.self)
      if path == "/sdcard" {
        started.withLock { $0 = true }
        var byte: UInt8 = 0
        XCTAssertEqual(recv(client.socket, &byte, 1, 0), 0)
        return
      }
      XCTAssertEqual(path, "/sdcard/Pictures")
      try client.write(listing(entries))
      XCTAssertEqual(try client.packet("QUIT"), Data())
    }
    let old = Task { await model.load() }
    try await withTimeout(.seconds(2)) {
      while !started.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
    }
    await model.go(to: "/sdcard/Pictures")
    await old.value
    XCTAssertFalse(model.isLoading)
    XCTAssertNil(model.lastError)
    XCTAssertEqual(model.entries.map(\.name), ["z", "a", "b"])
    model.sortOrder = [KeyPathComparator(\SyncEntry.size, order: .reverse)]
    await model.waitUntilStopped()
    XCTAssertEqual(model.entries.map(\.name), ["z", "b", "a"])
  }

  func testCancellingOnlyLoadClearsProgressAndClosesConnection() async throws {
    let (events, sender) = AsyncStream<Void>.makeStream()
    let model = try model { request, client in
      XCTAssertEqual(request, "sync:")
      _ = try client.packet("LIST")
      sender.yield(())
      sender.finish()
      var byte: UInt8 = 0
      XCTAssertEqual(recv(client.socket, &byte, 1, 0), 0)
    }
    let pending = Task { await model.load() }
    try await withTimeout(.seconds(2)) {
      for await _ in events { break }
    }
    XCTAssertTrue(model.isLoading)
    pending.cancel()
    await pending.value
    XCTAssertFalse(model.isLoading)
    XCTAssertNil(model.lastError)
  }

  func testWindowCloseCancelsPendingWorkAndRejectsLateDrops() async throws {
    let model = try model { _, _ in XCTFail("Late file operation reached adb") }
    let (started, sender) = AsyncStream<Void>.makeStream()
    XCTAssertTrue(model.perform { target in
      sender.yield(())
      sender.finish()
      XCTAssertEqual(target, "/sdcard")
      try? await Task.sleep(for: .seconds(5))
      await model.upload(localURLs: [URL(fileURLWithPath: "/tmp/unused")], to: target)
      await model.installAPK(URL(fileURLWithPath: "/tmp/unused.apk"))
    })
    XCTAssertFalse(model.perform { _ in XCTFail("An overlapping drop took the slot") })
    try await withTimeout(.seconds(2)) {
      for await _ in started { break }
    }
    let start = ContinuousClock.now
    model.close()
    await model.waitUntilStopped()
    XCTAssertLessThan(start.duration(to: .now), .seconds(1))
    XCTAssertFalse(model.perform { _ in XCTFail("Drop after close") })
    XCTAssertNil(model.lastError)
    XCTAssertNil(model.installState)
    XCTAssertFalse(model.isBusy)
  }

  func testStorageAnchorsAndTraversalNeverReachADB() async throws {
    let model = try model { _, _ in XCTFail("Unsafe file action reached adb") }
    let entry = SyncEntry(mode: 0o040755, size: 0, mtime: 0, name: "sdcard")
    let file = URL(fileURLWithPath: #filePath)
    for path in ["/", "/storage", "/storage/emulated", "/storage/self", "/mnt/media_rw",
                 "//storage", "/storage/", "/sdcard/..", "relative"] {
      XCTAssertFalse(FilesViewModel.allowsChanges(in: path))
      await model.rename(entry, in: path, to: "new")
      await model.delete([entry], in: path)
      await model.upload(localURLs: [file], to: path)
      XCTAssertNil(model.lastError)
    }
    for path in ["/sdcard", "/storage/AD32-5734", "/storage/emulated/0", "/data/local/tmp"] {
      XCTAssertTrue(FilesViewModel.allowsChanges(in: path))
    }
  }

  func testNavigationChecksExactAndroidPathBytes() async throws {
    let first = "/sdcard/한"
    let second = first.decomposedStringWithCanonicalMapping
    let model = try model { _, client in
      let path = try client.packet("LIST")
      let name = path == Data(first.utf8) ? "first" : "second"
      try client.write(listing([SyncEntry(mode: 0o100644, size: 1, mtime: 0, name: name)]))
      _ = try client.packet("QUIT")
    }
    await model.go(to: first)
    XCTAssertEqual(model.entries.map(\.name), ["first"])
    await model.go(to: second)
    XCTAssertTrue(model.currentPath.utf8.elementsEqual(second.utf8))
    XCTAssertEqual(model.entries.map(\.name), ["second"])
  }

  func testWirelessDownloadFoldersAreScopedToPhones() {
    let wireless = Device(id: "192.0.2.3:41000", transport: .wifi, state: .online)
    let first = FilesViewModel(device: wireless, cacheListings: false, phoneID: "first")
    let second = FilesViewModel(device: wireless, cacheListings: false, phoneID: "second")
    XCTAssertNotEqual(first.localDownloadRoot, second.localDownloadRoot)
    let other = Device(id: "192.0.2.3:42000", transport: .wifi, state: .online)
    let reconnected = FilesViewModel(device: other, cacheListings: false, phoneID: "first")
    XCTAssertEqual(first.localDownloadRoot, reconnected.localDownloadRoot)
  }
}
