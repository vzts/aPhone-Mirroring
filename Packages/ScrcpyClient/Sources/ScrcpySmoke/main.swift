import Foundation
import ADBKit
import ScrcpyClient
import SharedModels

@main
struct ScrcpySmoke {
  static func main() async {
    setvbuf(stdout, nil, _IONBF, 0)        // unbuffered: live progress under pipes
    do {
      try await run()
      print("\nSMOKE TEST PASSED")
    } catch {
      print("\nSMOKE TEST FAILED: \(error)")
      exit(1)
    }
  }

  static func run() async throws {
    let args = ProcessInfo.processInfo.arguments
    guard (3...4).contains(args.count) else {
      print("usage: scrcpy-smoke <path-to-scrcpy-server.jar> <path-to-adb> [serial]")
      exit(2)
    }
    let jar = URL(fileURLWithPath: args[1])
    let adbBin = URL(fileURLWithPath: args[2])
    let explicitSerial = args.dropFirst(3).first

    print("==> Bundled scrcpy-server: \(jar.path)")
    print("==> Bundled adb:           \(adbBin.path)")

    try await ADBWirelessClient(adbBinary: adbBin).startServer()
    let adb = ADBClient()
    let version = try await adb.serverVersion()
    print("==> adb server protocol version: 0x\(String(version, radix: 16))")

    let devices = try await adb.listDevices()
    let device = try ADBClient.selectDevice(devices, serial: explicitSerial)
    print("==> Using device: \(device.id) (\(device.model)) over \(device.transport.rawValue)")

    let sdkRaw = try await adb.shell("getprop ro.build.version.sdk", serial: device.id)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let mfg = try await adb.shell("getprop ro.product.manufacturer", serial: device.id)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    print("==> manufacturer=\(mfg) sdk=\(sdkRaw)")

    let resources = ScrcpyServerLauncher.Resources(serverJar: jar)
    let launcher = ScrcpyServerLauncher(adb: adb, serial: device.id, resources: resources)

    print("==> Launching scrcpy-server …")
    var options = ScrcpyOptions(
      videoBitRate: 4_000_000,
      maxFps: 60,
      videoCodec: "h264",
      audioEnabled: false,
      controlEnabled: false
    )
    options.wirelessVideo = device.transport == .wifi
    let sockets = try await launcher.launch(options)
    print("==> Sockets established (video lanes: \(sockets.videoLaneCount))")
    print("    device name : \(sockets.deviceName)")
    print("    video size  : \(sockets.videoWidth) x \(sockets.videoHeight)")

    do {
      try await verifyFrames(sockets.makeVideoStream())
    } catch {
      await launcher.stop()
      throw error
    }
    await launcher.stop()
    print("==> launcher stopped")
  }

  static func verifyFrames(_ stream: VideoStream) async throws {
    print("==> Reading first 5 frames …")
    try await withTimeout(.seconds(10), error: DroidMirroringError.scrcpyProtocol("timeout reading the first 5 frames")) {
      var hasConfig = false
      for index in 1...5 {
        let frame = try await stream.nextFrame()
        let kind = frame.isConfig ? "CONFIG" : (frame.isKeyframe ? "KEY" : "P")
        print("    [\(index)] \(kind)  pts=\(frame.pts)  size=\(frame.payload.count)")
        if frame.isConfig { hasConfig = true }
      }
      if !hasConfig {
        throw DroidMirroringError.scrcpyProtocol("no config (SPS/PPS) packet received in first 5 frames")
      }
    }
  }
}
