import ADBKit
import Foundation
import SharedModels

/// Only touch settings that need changing. Each token owns exactly those
/// changes, including settings that were previously absent.
public actor FreeformActivator {
  static let keys = ["enable_freeform_support", "force_resizable_activities", "enable_taskbar"]
  typealias Shell = @Sendable (String, String) async throws -> String
  private let shell: Shell

  public init(adb: ADBClient) {
    shell = { try await adb.shell($0, serial: $1) }
  }

  init(shell: @escaping Shell) { self.shell = shell }

  public func activate(
    serial: String, previous: ActivationToken? = nil,
    onRollback: @MainActor @Sendable (ActivationToken?) -> Void = { _ in }
  ) async throws -> ActivationToken {
    try Task.checkCancellation()
    let queries = ["getprop ro.build.version.sdk"] + Self.keys.map { "settings get global \($0)" }
    let raw = try await shell(queries.joined(separator: "; "), serial)
    let values = raw.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
    guard values.count == queries.count, let sdk = Int(values[0]),
          values.dropFirst().allSatisfy(Self.isSetting) else {
      throw DroidMirroringError.adbProtocol("Cannot read Android desktop settings")
    }
    guard sdk >= 34 else {
      throw DroidMirroringError.unsupportedDevice("Desktop mode requires Android 14 or later (SDK \(sdk))")
    }

    // A previous close may have restored only part of the phone. For
    // settings still at 1, retain the original value from that session.
    var snapshot = previous?.restoreSnapshot ?? [:]
    do {
      for (key, original) in zip(Self.keys, values.dropFirst()) where original != "1" {
        try Task.checkCancellation()
        // A write may have succeeded even when its reply is lost.
        snapshot[key] = original
        let command = "settings put global \(key) 1 >/dev/null && settings get global \(key)"
        let result = try await shell(command, serial)
        guard result.trimmingCharacters(in: .whitespacesAndNewlines) == "1" else {
          throw DroidMirroringError.adbProtocol("Could not enable \(key)")
        }
      }
      try Task.checkCancellation()
      return ActivationToken(serial: serial, restoreSnapshot: snapshot)
    } catch {
      let pending = await restore(ActivationToken(serial: serial, restoreSnapshot: snapshot))
      await onRollback(pending)
      throw error
    }
  }

  private static func isSetting(_ value: String) -> Bool {
    value == "null" || Int32(value).map { String($0) == value } == true
  }

  /// Restoration must outlive a cancelled launch. Respect settings that the
  /// user changed while the desktop was open, and report any failed writes.
  @discardableResult
  public func deactivate(_ token: ActivationToken) async -> Bool {
    await restore(token) == nil
  }

  /// Return only settings whose restore could not be verified. Retrying
  /// a completed write later could overwrite a subsequent user change.
  public func restore(_ token: ActivationToken) async -> ActivationToken? {
    await Task { [shell] () -> ActivationToken? in
      var pending = token.restoreSnapshot
      for key in Self.keys.reversed() {
        guard let value = pending[key], Self.isSetting(value), value != "1" else { continue }
        let get = "settings get global \(key)"
        let write = value == "null" ? "settings delete global \(key)" : "settings put global \(key) \(value)"
        let command = "if [ \"$(\(get))\" = 1 ]; then \(write) >/dev/null; fi; \(get)"
        let result = try? await shell(command, token.serial).trimmingCharacters(in: .whitespacesAndNewlines)
        if let result, Self.isSetting(result), result != "1" { pending[key] = nil }
      }
      return pending.isEmpty ? nil : ActivationToken(serial: token.serial, restoreSnapshot: pending)
    }.value
  }
}

public struct ActivationToken: Sendable {
  public let serial: String
  public let restoreSnapshot: [String: String]

  public init(serial: String, restoreSnapshot: [String: String]) {
    self.serial = serial
    self.restoreSnapshot = restoreSnapshot
  }
}
