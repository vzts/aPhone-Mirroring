import Foundation
import ADBKit
import ScrcpyClient
import MirrorEngine
import SharedModels
import os

private let log = Logger(subsystem: "io.github.vzts.aphonemirroring", category: "fusion")

public struct FusionSession: Sendable {
  public let packageName: String
  public let virtualDisplayId: Int
  public let mirrorSession: MirrorSession
  /// The launch options that worked, so the next launch can start there.
  public let options: ScrcpyOptions

  public init(packageName: String, virtualDisplayId: Int, mirrorSession: MirrorSession, options: ScrcpyOptions) {
    self.packageName = packageName
    self.virtualDisplayId = virtualDisplayId
    self.mirrorSession = mirrorSession
    self.options = options
  }
}

/// Launches the Android desktop or one app on its own virtual display.
public actor FusionLauncher {
  private let adb: ADBClient
  private let scrcpyResources: ScrcpyServerLauncher.Resources

  public init(adb: ADBClient, scrcpyResources: ScrcpyServerLauncher.Resources) {
    self.adb = adb
    self.scrcpyResources = scrcpyResources
  }

  /// Open a virtual display and stream it to `frameSink`. Does NOT
  /// force-launch any particular app — the device's own home/launcher (Samsung
  /// DeX launcher, Pixel taskbar, AOSP system UI) takes over the display. Use
  /// this for "Desktop Mode" where the user wants a full Android desktop.
  ///
  /// `attempts` are tried in order (e.g. H.265, then H.264) until one starts.
  public func openDesktop(
    serial: String,
    attempts: [ScrcpyOptions],
    frameSink: @escaping MirrorSession.FrameSink
  ) async throws -> FusionSession {
    try await launchVirtualDisplay(packageName: nil, serial: serial, attempts: attempts, frameSink: frameSink)
  }

  /// Open a virtual display AND force-launch `packageName` on it. Used by
  /// (future) Fusion Mode where each Android app should land in its own
  /// Mac window. OEM launchers (Samsung DeX, Pixel desktop) may still claim
  /// the display first — we don't yet suppress them.
  public func launch(
    packageName: String,
    serial: String,
    attempts: [ScrcpyOptions],
    frameSink: @escaping MirrorSession.FrameSink
  ) async throws -> FusionSession {
    try await launchVirtualDisplay(packageName: packageName, serial: serial, attempts: attempts, frameSink: frameSink)
  }

  // MARK: shared path

  /// Whatever it started on the phone — the server and its display — is
  /// stopped again if anything after that fails or the task is cancelled
  /// (the window closed while it was opening).
  private func launchVirtualDisplay(
    packageName: String?,
    serial: String,
    attempts: [ScrcpyOptions],
    frameSink: @escaping MirrorSession.FrameSink
  ) async throws -> FusionSession {
    if let packageName, !AndroidPackage.isValidName(packageName) {
      throw DroidMirroringError.adbProtocol("Invalid package name")
    }
    var lastError: Error = DroidMirroringError.scrcpyProtocol("FusionLauncher: no launch options")
    var remaining = attempts[...]
    var smallerPicture: ScrcpyOptions?
    while let options = remaining.popFirst() {
      try Task.checkCancellation()
      guard options.newDisplay != nil else {
        throw DroidMirroringError.scrcpyProtocol("Missing virtual display configuration")
      }
      let launcher = ScrcpyServerLauncher(adb: adb, serial: serial, resources: scrcpyResources)
      let session = MirrorSession(frameSink: frameSink)
      do {
        try await session.start(launcher: launcher, options: options)
      } catch {
        await session.stop()
        lastError = error
        guard Self.worthAnotherTry(error) else { throw error }
        // Restore the smaller stream once if the other encoders failed.
        if remaining.isEmpty, let fallback = smallerPicture {
          remaining = [fallback]
          smallerPicture = nil
        }
        continue
      }
      // An encoder that can't do the size makes the server shrink the
      // display to what it can (an emulator's H.265: 512×512), which would be
      // stretched over the window. The next codec may do the real size.
      let dimensions = await session.dimensions
      if !remaining.isEmpty, let requested = Self.requestedSize(options.newDisplay),
         Self.isShrunk(dimensions, requested: requested, maxSize: options.maxSize) {
        if smallerPicture == nil { smallerPicture = options }
        log.notice("\(options.videoCodec, privacy: .public) gave \(dimensions.width)x\(dimensions.height) for \(requested.width)x\(requested.height); trying the next codec")
        await session.stop()
        lastError = DroidMirroringError.scrcpyProtocol("the encoder shrank the display")
        continue
      }
      do {
        try Task.checkCancellation()
        // A global display list races every other window starting on the
        // same phone. Use this server's own report, never another display.
        guard let displayId = try await launcher.virtualDisplayID() else {
          throw DroidMirroringError.scrcpyProtocol("Server did not report its virtual display ID")
        }
        if let packageName {
          try await startApp(serial: serial, packageName: packageName, displayId: displayId)
        }
        try Task.checkCancellation()
        guard await session.state == .streaming else {
          throw DroidMirroringError.scrcpyProtocol("Virtual display ended during launch")
        }
        return FusionSession(
          packageName: packageName ?? "desktop",
          virtualDisplayId: displayId,
          mirrorSession: session,
          options: options
        )
      } catch {
        await session.stop()
        throw error
      }
    }
    throw lastError
  }

  static func requestedSize(_ newDisplay: String?) -> (width: Int, height: Int)? {
    guard let match = newDisplay?.wholeMatch(of: #/([0-9]+)x([0-9]+)(?:/[1-9][0-9]*)?/#),
          let width = Int(match.1), let height = Int(match.2),
          width > 0, height > 0 else { return nil }
    return (width, height)
  }

  /// Well under the requested size: the server fell back to a smaller one.
  static func isShrunk(
    _ delivered: (width: UInt32, height: UInt32), requested: (width: Int, height: Int), maxSize: Int = 0
  ) -> Bool {
    let got = max(delivered.width, delivered.height)
    let native = max(requested.width, requested.height)
    let asked = maxSize > 0 ? min(native, maxSize) : native
    return got > 0 && Double(got) < Double(asked) * 0.75
  }

  /// An encoder that won't start (or a server that died early) may well work
  /// with the next options; anything else won't.
  static func worthAnotherTry(_ error: Error) -> Bool {
    switch error as? DroidMirroringError {
    case .scrcpyProtocol, .audioUnavailable: return true
    default: return false
    }
  }

  private func startApp(serial: String, packageName: String, displayId: Int) async throws {
    let intent = "-a android.intent.action.MAIN -c android.intent.category.LAUNCHER"
    let raw = try await adb.shell(
      "cmd package resolve-activity --brief \(intent) -p \(ADBClient.shellArgument(packageName))",
      serial: serial
    )
    guard let component = Self.activity(in: raw, packageName: packageName) else {
      throw DroidMirroringError.adbProtocol("No launcher activity for \(packageName)")
    }
    let result = try await adb.shell(
      "am start -W --display \(displayId) --activity-new-task -n \(ADBClient.shellArgument(component))",
      serial: serial
    )
    guard Self.started(result) else {
      throw DroidMirroringError.adbProtocol("Could not launch \(packageName) on display \(displayId)")
    }
  }

  static func activity(in result: String, packageName: String) -> String? {
    result.split(whereSeparator: \.isNewline).lazy.map {
      $0.trimmingCharacters(in: .whitespaces)
    }.first { line in
      line.hasPrefix(packageName + "/") &&
        line.dropFirst(packageName.count + 1).wholeMatch(of: #/\.?[A-Za-z_$][A-Za-z0-9_.$]*/#) != nil
    }
  }

  static func started(_ result: String) -> Bool {
    result.split(whereSeparator: \.isNewline).contains { $0.trimmingCharacters(in: .whitespaces) == "Status: ok" }
  }
}
