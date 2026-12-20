import XCTest
@testable import ADBKit

final class SyncCacheTests: XCTestCase {
  func testPathsAndQuotes() throws {
    XCTAssertEqual(try ADBClient.childPath("a b", in: "/"), "/a b")
    XCTAssertEqual(try ADBClient.childPath("a", in: "/sdcard/"), "/sdcard/a")
    XCTAssertThrowsError(try ADBClient.childPath("..", in: "/sdcard"))
    XCTAssertThrowsError(try ADBClient.childPath("a", in: "/sdcard/../"))
    XCTAssertEqual(ADBClient.shellArgument("a'b"), "'a'\\''b'")
    for serial in ["", "..", "../foo", "test/device", ".", "%2F"] {
      let name = SyncCache.directoryName(forSerial: serial)
      XCTAssertTrue(SyncEntry.validName(name))
      XCTAssertEqual(SyncCache.defaultURL(forSerial: serial).deletingLastPathComponent().lastPathComponent, name)
    }
    XCTAssertEqual(SyncCache.directoryName(forSerial: "phone:5555"), "phone:5555")
  }

  func testCacheAndSelectionPreserveDistinctUnicodeFileNames() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try SyncCache(url: root.appendingPathComponent("cache.db"))
    let composed = SyncEntry(mode: 0o100644, size: 20, mtime: 10, name: "한.txt")
    let decomposed = SyncEntry(mode: 0o100644, size: 20, mtime: 10, name: "\u{1112}\u{1161}\u{11AB}.txt")
    let changed = SyncEntry(mode: 0o100644, size: 25, mtime: 10, name: "한.txt")
    XCTAssertEqual(composed.name, decomposed.name)
    XCTAssertNotEqual(composed.id, decomposed.id)
    XCTAssertEqual(composed.id, changed.id)
    XCTAssertEqual(Set([composed, decomposed]).count, 2)
    XCTAssertFalse(SyncEntry.validName("folder/\u{0301}file"))
    await cache.replace(directory: "/", with: [composed, decomposed])
    let snapshot = await cache.snapshot(forDirectory: "/")
    let cached = try XCTUnwrap(snapshot)
    XCTAssertEqual(Set(cached.entries), Set([composed, decomposed]))
    let same = await cached.matches(Array(cached.entries.reversed()))
    let duplicate = await cached.matches([composed, composed])
    let modified = await cached.matches([changed, decomposed])
    let removed = await cached.matches([decomposed])
    XCTAssertTrue(same)
    XCTAssertFalse(duplicate)
    XCTAssertFalse(modified)
    XCTAssertFalse(removed)
  }

  func testFailedSnapshotDoesNotPublishPartialListing() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try SyncCache(url: root.appendingPathComponent("cache.db"))
    let original = SyncEntry(mode: 0o100644, size: .max, mtime: 20, name: "old")
    let new = SyncEntry(mode: 0o100644, size: 0, mtime: 40, name: "new")
    await cache.replace(directory: "/", with: [original])
    await cache.replace(directory: "/", with: [new, new])
    let saved = await cache.snapshot(forDirectory: "/")
    XCTAssertEqual(saved?.entries, [original])
    await cache.replace(directory: "/", with: [new])
    let updated = await cache.snapshot(forDirectory: "/")
    XCTAssertEqual(updated?.entries, [new])
    await cache.invalidate(directory: "/")
    let invalidated = await cache.snapshot(forDirectory: "/")
    XCTAssertNil(invalidated)
  }
}
