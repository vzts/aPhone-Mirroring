import XCTest
import SharedModels
@testable import FusionEngine

final class FreeformActivatorTests: XCTestCase {
  private actor Phone {
    var values: [String]
    var commands = [String]()
    let fail: Int?
    let cancel: Int?
    var unavailable: Int?
    func failRestore(_ index: Int?) { unavailable = index }

    init(_ values: [String], fail: Int? = nil, cancel: Int? = nil) {
      self.values = values
      self.fail = fail
      self.cancel = cancel
    }

    func change(_ index: Int, to value: String) { values[index] = value }

    func run(_ command: String, _ serial: String) throws -> String {
      try Task.checkCancellation()
      XCTAssertEqual(serial, "phone")
      commands.append(command)
      if command.hasPrefix("getprop ") { return (["35"] + values).joined(separator: "\r\n") + "\r\n" }
      let index = try XCTUnwrap(FreeformActivator.keys.firstIndex { command.contains($0) })
      if command.hasPrefix("settings put ") {
        if fail == index { return "Permission denied" }
        values[index] = "1"
        if cancel == index { withUnsafeCurrentTask { $0?.cancel() } }
      } else {
        XCTAssertTrue(command.hasPrefix("if [ "))
        if index == unavailable { throw POSIXError(.ENOTCONN) }
        if values[index] == "1" {
          let key = FreeformActivator.keys[index]
          let prefix = "settings put global \(key) "
          if let end = command.range(of: prefix)?.upperBound {
            values[index] = String(command[end...].prefix { $0 != " " })
          } else if command.contains("settings delete global \(key)") {
            values[index] = "null"
          } else { XCTFail("Unexpected command \(command)") }
        }
      }
      return values[index] + "\n"
    }
  }

  func testRestoresAbsentValuesAndRespectsInterveningUserChange() async throws {
    let phone = Phone(["null", "1", "0"])
    let activator = FreeformActivator { try await phone.run($0, $1) }
    let token = try await activator.activate(serial: "phone")
    XCTAssertEqual(token.restoreSnapshot, ["enable_freeform_support": "null", "enable_taskbar": "0"])
    await phone.change(2, to: "2")
    let success = await activator.deactivate(token)
    let values = await phone.values
    let commands = await phone.commands
    XCTAssertTrue(success)
    XCTAssertEqual(values, ["null", "1", "2"])
    XCTAssertEqual(commands.count, 5)
    XCTAssertFalse(commands.dropFirst().contains { $0.contains("force_resizable_activities") })
  }

  func testNoWritesWhenAlreadyEnabled() async throws {
    let phone = Phone(["1", "1", "1"])
    let activator = FreeformActivator { try await phone.run($0, $1) }
    let token = try await activator.activate(serial: "phone")
    await activator.deactivate(token)
    let commands = await phone.commands
    XCTAssertEqual(commands.count, 1)
  }

  func testBadSnapshotDoesNotReachShell() async throws {
    let phone = Phone(["null", "0; bad command", "1"])
    let activator = FreeformActivator { try await phone.run($0, $1) }
    do {
      _ = try await activator.activate(serial: "phone")
      XCTFail("Invalid snapshot accepted")
    } catch DroidMirroringError.adbProtocol {}
    let commands = await phone.commands
    XCTAssertEqual(commands.count, 1)
  }

  func testPartialWriteFailureRollsBack() async throws {
    let phone = Phone(["0", "null", "0"], fail: 1)
    let activator = FreeformActivator { try await phone.run($0, $1) }
    do {
      _ = try await activator.activate(serial: "phone")
      XCTFail("Failure ignored")
    } catch DroidMirroringError.adbProtocol {}
    let values = await phone.values
    XCTAssertEqual(values, ["0", "null", "0"])
  }

  @MainActor
  func testRollbackAfterLostTransportRetainsOnlyUnfinishedWrites() async throws {
    let phone = Phone(["null", "0", "0"], fail: 2)
    await phone.failRestore(0)
    let activator = FreeformActivator { try await phone.run($0, $1) }
    var retry: ActivationToken?
    do {
      _ = try await activator.activate(serial: "phone") { retry = $0 }
      XCTFail("Write failed")
    } catch DroidMirroringError.adbProtocol {}
    let pending = try XCTUnwrap(retry)
    XCTAssertEqual(pending.restoreSnapshot, ["enable_freeform_support": "null"])
    await phone.failRestore(nil)
    await phone.change(1, to: "1")
    let done = await activator.restore(pending)
    XCTAssertNil(done)
    let values = await phone.values
    XCTAssertEqual(values, ["null", "1", "0"])
  }

  func testReopenAfterIncompleteRestorePreservesOriginalAndNewUserChanges() async throws {
    let phone = Phone(["1", "2", "1"])
    let activator = FreeformActivator { try await phone.run($0, $1) }
    let prior = ActivationToken(serial: "usb", restoreSnapshot: [
      "enable_freeform_support": "null", "force_resizable_activities": "0"
    ])
    let next = try await activator.activate(serial: "phone", previous: prior)
    let restored = await activator.deactivate(next)
    XCTAssertTrue(restored)
    let values = await phone.values
    XCTAssertEqual(values, ["null", "2", "1"])
  }

  func testCancellationAfterLastWriteStillRestores() async throws {
    let phone = Phone(["0", "null", "0"], cancel: 2)
    let activator = FreeformActivator { try await phone.run($0, $1) }
    do {
      _ = try await Task { try await activator.activate(serial: "phone") }.value
      XCTFail("Cancellation ignored")
    } catch is CancellationError {}
    let values = await phone.values
    XCTAssertEqual(values, ["0", "null", "0"])
  }
}
