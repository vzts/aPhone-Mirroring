import Foundation
import ADBKit
import SharedModels

public struct InstalledApp: Sendable, Hashable, Identifiable {
  public let packageName: String
  public let label: String
  public let iconPNG: Data?

  public var id: String { packageName }

  public init(packageName: String, label: String, iconPNG: Data? = nil) {
    self.packageName = packageName
    self.label = label
    self.iconPNG = iconPNG
  }
}

/// Lists third-party apps with labels derived from package names.
public actor AppCatalog {
  private let adb: ADBClient

  public init(adb: ADBClient) {
    self.adb = adb
  }

  /// One shell call for the full list. Per-package dumpsys calls are slow.
  public func listInstalled(serial: String) async throws -> [InstalledApp] {
    let raw = try await adb.shell("pm list packages -3", serial: serial)
    return Self.parse(raw)
  }

  static func parse(_ raw: String) -> [InstalledApp] {
    raw.split(whereSeparator: \.isNewline)
      .compactMap { line -> String? in
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("package:") else { return nil }
        let package = String(trimmed.dropFirst("package:".count))
        return AndroidPackage.isValidName(package) ? package : nil
      }
      .sorted()
      .map { InstalledApp(packageName: $0, label: Self.prettify($0), iconPNG: nil) }
  }

  /// Best-effort label fallback from a package name: take the last segment and
  /// title-case it. `com.android.chrome` → `Chrome`.
  static func prettify(_ packageName: String) -> String {
    let parts = packageName.split(separator: ".")
    guard let last = parts.last else { return packageName }
    let s = String(last)
    return s.prefix(1).uppercased() + s.dropFirst()
  }
}
