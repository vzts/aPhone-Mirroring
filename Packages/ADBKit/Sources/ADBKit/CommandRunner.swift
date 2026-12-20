import Darwin
import Foundation
import SharedModels

/// Drain stdout and stderr while the process is running. A full pipe can
/// block exit, and a daemon inheriting the pipe can keep it open past exit.
enum CommandRunner {
  struct Result: Sendable {
    let status: Int32
    let output: String
  }

  static func run(_ executable: URL, _ args: [String], timeout: TimeInterval,
                  environment: [String: String] = [:]) async throws -> Result {
    guard timeout.isFinite, timeout > 0 else { throw POSIXError(.ETIMEDOUT) }
    return try await withTimeout(.seconds(timeout)) {
      try Task.checkCancellation()
      let process = Process()
      process.executableURL = executable
      process.arguments = args
      if !environment.isEmpty {
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, override in override }
      }
      let pipe = Pipe()
      process.standardInput = FileHandle.nullDevice
      process.standardOutput = pipe
      process.standardError = pipe
      let exited = DispatchGroup()
      exited.enter()
      process.terminationHandler = { _ in exited.leave() }
      try process.run()

      return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { cont in
          DispatchQueue.global(qos: .userInitiated).async {
            do {
              let output = try drain(pipe.fileHandleForReading, until: exited)
              exited.notify(queue: .global(qos: .userInitiated)) {
                cont.resume(returning: Result(status: process.terminationStatus, output: output))
              }
            } catch {
              stop(process)
              cont.resume(throwing: error)
            }
          }
        }
      } onCancel: {
        stop(process)
      }
    }
  }

  private static func stop(_ process: Process) {
    guard process.isRunning else { return }
    process.terminate()
    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(250)) {
      if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }
  }

  private static func drain(_ handle: FileHandle, until exited: DispatchGroup) throws -> String {
    defer { try? handle.close() }
    var fd = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    while true {
      // After process exit only drain bytes already available. Another
      // process may still have the write end open (e.g. adb start-server).
      let finished = exited.wait(timeout: .now()) == .success
      let ready = poll(&fd, 1, finished ? 0 : 100)
      if ready == 0 {
        if finished { break }
        continue
      }
      if ready < 0 && errno == EINTR { continue }
      guard ready >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
      let count = read(fd.fd, &buffer, buffer.count)
      if count < 0 && errno == EINTR { continue }
      guard count >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
      if count == 0 { break }
      guard data.count + count <= 16 * 1024 * 1024 else { throw POSIXError(.EFBIG) }
      data.append(buffer, count: count)
    }
    return String(decoding: data, as: UTF8.self)
  }
}
