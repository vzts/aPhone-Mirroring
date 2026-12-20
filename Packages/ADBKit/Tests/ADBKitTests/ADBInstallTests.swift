import XCTest
@testable import ADBKit

final class ADBInstallTests: XCTestCase {
  func test_parse_success_plain() {
    let outcome = ADBInstaller.parseInstallOutput("Success\n")
    XCTAssertEqual(outcome, .success(packageName: nil))
  }

  func test_parse_success_with_pkgPrefix() {
    let raw = "pkg: /data/local/tmp/com.example.app.apk\nSuccess\n"
    let outcome = ADBInstaller.parseInstallOutput(raw)
    XCTAssertEqual(outcome, .success(packageName: nil))
    XCTAssertEqual(ADBInstaller.parseInstallOutput("pkg: com.example.app\r\nSuccess\r\n"),
                   .success(packageName: "com.example.app"))
    let conflict = "Success\nFailure [INSTALL_PARSE_FAILED_NOT_APK]"
    XCTAssertEqual(ADBInstaller.parseInstallOutput(conflict), .failure(.adbStderr(conflict)))
  }

  func test_parse_versionDowngrade() {
    let raw = "Failure [INSTALL_FAILED_VERSION_DOWNGRADE]\n"
    let outcome = ADBInstaller.parseInstallOutput(raw)
    XCTAssertEqual(outcome, .failure(.versionDowngrade))
  }

  func test_parse_alreadyExists() {
    let raw = "adb: failed to install: INSTALL_FAILED_ALREADY_EXISTS\n"
    let outcome = ADBInstaller.parseInstallOutput(raw)
    XCTAssertEqual(outcome, .failure(.alreadyInstalled))
  }

  func test_parse_incompatibleGeneric() {
    let raw = "Failure [INSTALL_FAILED_OLDER_SDK]\n"
    let outcome = ADBInstaller.parseInstallOutput(raw)
    XCTAssertEqual(outcome, .failure(.incompatible("INSTALL_FAILED_OLDER_SDK")))
  }

  func test_parse_unknownFailureFallsBackToStderr() {
    let raw = "some unexpected error text\n"
    let outcome = ADBInstaller.parseInstallOutput(raw)
    if case .failure(.adbStderr(let msg)) = outcome {
      XCTAssertTrue(msg.contains("unexpected error"))
    } else {
      XCTFail("expected adbStderr, got \(outcome)")
    }
  }

  func testSuccessMustBeAnEntireLineAndCannotOverrideFailure() {
    XCTAssertEqual(ADBInstaller.parseInstallOutput("Installing\r\nSuccess\r\n"), .success(packageName: nil))
    XCTAssertEqual(ADBInstaller.parseInstallOutput("Successes: 0"), .failure(.adbStderr("Successes: 0")))
    XCTAssertEqual(ADBInstaller.parseInstallOutput("Success\nFailure [INSTALL_FAILED_VERSION_DOWNGRADE]"),
                   .failure(.versionDowngrade))
  }

  private func installer(script: String) throws -> (ADBInstaller, URL) {
    let executable = try mockADB(script: script)
    return (ADBInstaller(adbBinary: executable), executable.deletingLastPathComponent())
  }

  func testNonzeroExitIsNotASuccessfulInstall() async throws {
    let (installer, dir) = try installer(script: "echo Success; exit 1")
    do {
      _ = try await installer.install(localURL: dir.appendingPathComponent("file.apk"), serial: "test")
      XCTFail("Installer ignored failure status")
    } catch ADBInstaller.InstallError.adbStderr {}
  }

  func testXapkExtractsOnlyApksAndPutsBaseFirst() async throws {
    let (installer, dir) = try installer(script: """
      test "$3" = install-multiple && test "$#" -eq 6 || exit 1
      test "$(basename "$5")" = base.apk && test "$(basename "$6")" = audio.APK || exit 1
      test ! -e "$(dirname "$5")/unused.obb" || exit 1
      echo Success
      """)
    let files = ["audio.APK", "base.apk", "unused.obb"].map { dir.appendingPathComponent($0) }
    for file in files { try Data("file".utf8).write(to: file) }
    let archive = dir.appendingPathComponent("example.xapk")
    let result = try await CommandRunner.run(URL(fileURLWithPath: "/usr/bin/zip"),
      ["-qj", archive.path] + files.map(\.path), timeout: 3)
    XCTAssertEqual(result.status, 0)
    _ = try await installer.install(localURL: archive, serial: "test")
  }
}
