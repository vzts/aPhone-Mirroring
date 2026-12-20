import XCTest
import AVFoundation
import CoreVideo
import CoreMedia
import ImageIO
import MirrorEngine

final class ScreenRecorderTests: XCTestCase {
  func testSnapshotWritesNativeSizeAndRefusesToOverwrite() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("frame.png")
    var buffer: CVPixelBuffer?
    XCTAssertEqual(CVPixelBufferCreate(nil, 192, 128, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                       nil, &buffer), kCVReturnSuccess)
    let snapshot = try Screenshotter(pixelBuffer: XCTUnwrap(buffer))
    buffer = nil
    try snapshot.savePNG(to: file)
    let source = try XCTUnwrap(CGImageSourceCreateWithURL(file as CFURL, nil))
    let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    XCTAssertEqual(image.width, 192)
    XCTAssertEqual(image.height, 128)
    let original = Data("keep".utf8)
    try original.write(to: file)
    XCTAssertThrowsError(try snapshot.savePNG(to: file))
    XCTAssertEqual(try Data(contentsOf: file), original)
  }

  func testFinishingPreviousFileDoesNotClearNewRecording() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let recorder = ScreenRecorder()
    let first = root.appendingPathComponent("first.mp4")
    let second = root.appendingPathComponent("second.mp4")
    let size = CGSize(width: 128, height: 128)
    var pixelBuffer: CVPixelBuffer?
    XCTAssertEqual(CVPixelBufferCreate(nil, 128, 128, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                       nil, &pixelBuffer), kCVReturnSuccess)
    let frame = try XCTUnwrap(pixelBuffer)

    let finished = expectation(description: "First file saved")
    try recorder.start(outputURL: first, size: size)
    recorder.append(pixelBuffer: frame, pts: .zero)
    recorder.stop { url in
      XCTAssertEqual(url, first)
      finished.fulfill()
    }
    try recorder.start(outputURL: second, size: size)
    wait(for: [finished], timeout: 10)
    XCTAssertTrue(recorder.isRecording)
    recorder.append(pixelBuffer: frame, pts: .zero)
    let saved = expectation(description: "Second file saved")
    recorder.stop { url in
      XCTAssertEqual(url, second)
      saved.fulfill()
    }
    wait(for: [saved], timeout: 10)
  }

  func testStartNeverRemovesAnExistingFileOrDirectory() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("original.mp4")
    try Data("keep".utf8).write(to: file)
    let recorder = ScreenRecorder()
    let size = CGSize(width: 128, height: 128)
    XCTAssertThrowsError(try recorder.start(outputURL: file, size: size))
    XCTAssertThrowsError(try recorder.start(outputURL: root, size: size))
    XCTAssertThrowsError(try recorder.start(outputURL: root.appendingPathComponent("bad.mp4"), size: .zero))
    XCTAssertFalse(recorder.isRecording)
    XCTAssertEqual(try Data(contentsOf: file), Data("keep".utf8))
  }

  func testEmptyRecordingDoesNotReportSuccess() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
    defer { try? FileManager.default.removeItem(at: file) }
    let recorder = ScreenRecorder()
    try recorder.start(outputURL: file, size: CGSize(width: 128, height: 128))
    let done = expectation(description: "No frames")
    recorder.stop { url in
      XCTAssertNil(url)
      done.fulfill()
    }
    wait(for: [done], timeout: 2)
    XCTAssertFalse(recorder.isRecording)
    XCTAssertNil(recorder.outputURL)
  }

  func testStationaryScreenIsRecordedForTheWholeInterval() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
    defer { try? FileManager.default.removeItem(at: file) }
    let recorder = ScreenRecorder()
    var image: CVPixelBuffer?
    XCTAssertEqual(CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                       nil, &image), kCVReturnSuccess)
    try recorder.start(outputURL: file, size: CGSize(width: 320, height: 240), initialFrame: XCTUnwrap(image))
    try await Task.sleep(for: .milliseconds(180))
    await recorder.finish()
    let asset = AVURLAsset(url: file)
    let tracks = try await asset.loadTracks(withMediaType: .video)
    XCTAssertEqual(tracks.count, 1)
    let seconds = try await asset.load(.duration).seconds
    XCTAssertGreaterThanOrEqual(seconds, 0.17)
    XCTAssertLessThan(seconds, 3)
  }

  func testNewStreamResetsTheDeviceClockWithoutDroppingTheRestOfTheRecording() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
    defer { try? FileManager.default.removeItem(at: file) }
    let recorder = ScreenRecorder()
    var image: CVPixelBuffer?
    XCTAssertEqual(CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                       nil, &image), kCVReturnSuccess)
    let frame = try XCTUnwrap(image)
    try recorder.start(outputURL: file, size: CGSize(width: 320, height: 240))
    recorder.append(pixelBuffer: frame, pts: CMTime(value: 86_400, timescale: 1))
    try await Task.sleep(for: .milliseconds(50))
    recorder.beginStream()
    recorder.append(pixelBuffer: frame, pts: .zero)
    recorder.append(pixelBuffer: frame, pts: CMTime(value: 1, timescale: 1))
    await recorder.finish()
    let asset = AVURLAsset(url: file)
    let duration = try await asset.load(.duration).seconds
    XCTAssertGreaterThanOrEqual(duration, 1)
    XCTAssertLessThan(duration, 5)
  }

  func testFinishWaitsForMP4WithRelativeTimestampsAndRotation() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
    defer { try? FileManager.default.removeItem(at: file) }
    let recorder = ScreenRecorder()
    try recorder.start(outputURL: file, size: CGSize(width: 320, height: 240))
    for tick in [900, 915, 910, 930] {
      var buffer: CVPixelBuffer?
      let landscape = tick < 930
      let status = CVPixelBufferCreate(nil, landscape ? 320 : 240, landscape ? 240 : 320,
                                       kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, nil, &buffer)
      XCTAssertEqual(status, kCVReturnSuccess)
      recorder.append(pixelBuffer: try XCTUnwrap(buffer), pts: CMTime(value: Int64(tick), timescale: 30))
    }
    recorder.stop { url in XCTAssertEqual(url, file) }
    await recorder.finish()
    let asset = AVURLAsset(url: file)
    let tracks = try await asset.loadTracks(withMediaType: .video)
    let track = try XCTUnwrap(tracks.first)
    let size = try await track.load(.naturalSize)
    let duration = try await asset.load(.duration).seconds
    XCTAssertEqual(size, CGSize(width: 320, height: 240))
    XCTAssertGreaterThanOrEqual(duration, 1)
    XCTAssertLessThan(duration, 2)
  }
}
