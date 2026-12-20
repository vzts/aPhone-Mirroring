import AppKit
import MirrorEngine
import CoreVideo

/// Shared by the main display and the desktop window. Capture the requested
/// frame immediately, then encode it off the main actor in request order.
@MainActor
final class WindowCapture {
  enum Failure: LocalizedError {
    case noPicture, recording
    var errorDescription: String? {
      switch self {
      case .noPicture: String(localized: "Wait for the first video frame and try again.")
      case .recording: String(localized: "Couldn’t save the recording.")
      }
    }
  }

  private let renderer: MetalFrameRenderer
  private let source: String
  private let recorder = ScreenRecorder()
  private var screenshotTask: Task<Void, Never>?

  init(renderer: MetalFrameRenderer, source: String) {
    self.renderer = renderer
    self.source = source
  }

  var isRecording: Bool { recorder.isRecording }

  func takeScreenshot(completion: @escaping @MainActor (Error?) -> Void) {
    guard let buffer = renderer.lastPixelBuffer else { completion(Failure.noPicture); return }
    let frame = Screenshotter(pixelBuffer: buffer)
    let previous = screenshotTask
    screenshotTask = Task { [source, date = Date()] in
      await previous?.value
      do {
        try await CaptureLocation.shared.save(frame, source: source, date: date)
        completion(nil)
      } catch {
        completion(error)
      }
    }
  }

  func beginStream() {
    recorder.beginStream()
  }

  func toggleRecording(onFailure: @escaping @MainActor (Error) -> Void) throws {
    if recorder.isRecording {
      renderer.onFrame = nil
      recorder.stop { url in
        Task { @MainActor in
          guard let url else { onFailure(Failure.recording); return }
          NSWorkspace.shared.activateFileViewerSelecting([url])
        }
      }
    } else {
      guard let picture = renderer.lastPixelBuffer else { throw Failure.noPicture }
      let size = CGSize(width: CVPixelBufferGetWidth(picture), height: CVPixelBufferGetHeight(picture))
      try recorder.start(outputURL: CaptureLocation.recording(source: source), size: size, initialFrame: picture)
      renderer.onFrame = { [recorder] buffer, pts in recorder.append(pixelBuffer: buffer, pts: pts) }
    }
  }

  func finish() async {
    renderer.onFrame = nil
    await recorder.finish()
    await screenshotTask?.value
  }
}

/// Screenshots land on the Desktop, named like macOS's own
/// ("Screenshot s23 2026-11-03 18.40.12.png"), and never overwrite.
actor CaptureLocation {
  static let shared = CaptureLocation()

  func save(_ frame: Screenshotter, source: String, date: Date) throws {
    let fm = FileManager.default
    let desktop = fm.urls(for: .desktopDirectory, in: .userDomainMask).first
      ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
    let base = "\(String(localized: "Screenshot")) \(Self.safeName(source)) \(formatter.string(from: date))"
    try frame.savePNG(to: Self.available(in: desktop, base: base, extension: "png"))
  }

  static func recording(source: String) -> URL {
    let fm = FileManager.default
    let movies = fm.urls(for: .moviesDirectory, in: .userDomainMask).first
      ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Movies")
    let dir = movies.appendingPathComponent("aPhone Mirroring").appendingPathComponent(safeName(source))
    let stamp = Date().ISO8601Format().replacingOccurrences(of: ":", with: "-")
    return available(in: dir, base: "Recording-\(stamp)", extension: "mp4")
  }

  static func safeName(_ source: String) -> String {
    let separators = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/:"))
    let cleaned = source.components(separatedBy: separators).joined(separator: "-")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    // Leave room for the localized prefix, timestamp and collision suffix.
    var name = ""
    for character in cleaned {
      guard name.utf8.count + character.utf8.count <= 120 else { break }
      name.append(character)
    }
    return name.isEmpty || name == "." || name == ".." ? "Android" : name
  }

  private static func available(in folder: URL, base: String, extension ext: String) -> URL {
    var url = folder.appendingPathComponent(base).appendingPathExtension(ext)
    var n = 2
    while FileManager.default.fileExists(atPath: url.path) {
      url = folder.appendingPathComponent("\(base) \(n)").appendingPathExtension(ext)
      n += 1
    }
    return url
  }
}
