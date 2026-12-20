import Foundation
import SharedModels

/// Installs `.apk` / `.xapk` files via the bundled `adb` binary.
///
/// We shell out instead of speaking the wire protocol directly: `adb install`
/// internally uses `cmd package install` over a shell with file streaming
/// semantics that are non-trivial to re-implement.
public actor ADBInstaller {
  public enum InstallError: Error, Sendable, Equatable {
    case adbMissing
    case unsupportedFileType(String)
    case alreadyInstalled
    case versionDowngrade
    case incompatible(String)
    case adbStderr(String)
  }

  /// Result of parsing adb install output.
  enum ParseOutcome: Equatable {
    case success(packageName: String?)
    case failure(InstallError)
  }

  private let adbBinary: URL

  public init(adbBinary: URL) {
    self.adbBinary = adbBinary
  }

  /// Installs an `.apk` or `.xapk`. For `.xapk`, the archive is extracted to a
  /// temp dir and `adb install-multiple` is invoked over the included `.apk`s.
  /// Returns the parsed package name when adb reports one, otherwise `nil`.
  public func install(localURL: URL, serial: String, replace: Bool = true) async throws -> String? {
    guard FileManager.default.isExecutableFile(atPath: adbBinary.path) else {
      throw InstallError.adbMissing
    }
    let ext = localURL.pathExtension.lowercased()
    switch ext {
    case "apk":
      return try await installApk(localURL: localURL, serial: serial, replace: replace)
    case "xapk":
      return try await installXapk(localURL: localURL, serial: serial, replace: replace)
    default:
      throw InstallError.unsupportedFileType(ext)
    }
  }

  // MARK: single-apk

  private func installApk(localURL: URL, serial: String, replace: Bool) async throws -> String? {
    var args: [String] = ["-s", serial, "install"]
    if replace { args.append("-r") }
    args.append(localURL.path)
    return try await runInstall(args)
  }

  // MARK: xapk

  private func installXapk(localURL: URL, serial: String, replace: Bool) async throws -> String? {
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("aphonemirroring-xapk-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    try await unzip(archive: localURL, into: tempDir)

    let apks = try findApks(in: tempDir)
    guard !apks.isEmpty else {
      throw InstallError.unsupportedFileType("xapk-no-apks")
    }

    var args: [String] = ["-s", serial, "install-multiple"]
    if replace { args.append("-r") }
    args.append(contentsOf: apks.map(\.path))
    return try await runInstall(args)
  }

  private func unzip(archive: URL, into directory: URL) async throws {
    // Ignore large OBBs and other assets that install-multiple cannot use.
    let result = try await CommandRunner.run(URL(fileURLWithPath: "/usr/bin/unzip"),
      ["-o", "-q", "-C", archive.path, "*.apk", "-d", directory.path], timeout: 300)
    if result.status == 11 { throw InstallError.unsupportedFileType("xapk-no-apks") }
    guard result.status == 0 else { throw InstallError.adbStderr("unzip failed: \(result.output)") }
  }

  private func findApks(in directory: URL) throws -> [URL] {
    guard let enumerator = FileManager.default.enumerator(
      at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
    else { return [] }
    var apks: [URL] = []
    for case let url as URL in enumerator
    where url.pathExtension.lowercased() == "apk" {
      let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
      guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
      apks.append(url)
    }
    // Put `base.apk` first so adb sees it as the primary split.
    apks.sort { lhs, rhs in
      let lhsBase = lhs.lastPathComponent.lowercased() == "base.apk"
      let rhsBase = rhs.lastPathComponent.lowercased() == "base.apk"
      if lhsBase != rhsBase { return lhsBase }
      return lhs.path < rhs.path
    }
    return apks
  }

  // MARK: result handling

  private func runInstall(_ args: [String]) async throws -> String? {
    let result = try await CommandRunner.run(adbBinary, args, timeout: 300)
    switch Self.parseInstallOutput(result.output) {
    case .success(let package):
      guard result.status == 0 else { throw InstallError.adbStderr(result.output) }
      return package
    case .failure(let error):
      throw error
    }
  }

  static func parseInstallOutput(_ text: String) -> ParseOutcome {
    let lower = text.lowercased()
    if lower.contains("install_failed_version_downgrade") {
      return .failure(.versionDowngrade)
    }
    if lower.contains("install_failed_already_exists") {
      return .failure(.alreadyInstalled)
    }
    if let range = lower.range(of: "install_failed_") {
      let code = lower[range.lowerBound...]
        .prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" })
      return .failure(.incompatible(String(code).uppercased()))
    }
    let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
    guard lines.contains(where: { $0.lowercased() == "success" }),
          !lines.contains(where: { $0.lowercased().hasPrefix("failure") }) else {
      return .failure(.adbStderr(text.trimmingCharacters(in: .whitespacesAndNewlines)))
    }
    // Legacy adb prints "pkg: /data/local/tmp/…apk". A temporary path
    // is not an application ID. Let the caller show the source name instead.
    for line in lines where line.lowercased().hasPrefix("pkg:") {
      let package = line.dropFirst(4).trimmingCharacters(in: .whitespaces)
      if AndroidPackage.isValidName(package) { return .success(packageName: package) }
    }
    return .success(packageName: nil)
  }
}
