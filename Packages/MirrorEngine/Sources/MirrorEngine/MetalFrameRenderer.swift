import Foundation
import Metal
import CoreVideo
import CoreMedia
import QuartzCore
import SharedModels
import ScrcpyClient

/// Map phone PTS deltas to a local deadline without synchronizing clocks.
/// Early arrivals can wait up to half a frame. Late ones draw immediately.
struct WirelessFramePacer {
  private var previous: (pts: Double, arrival: Double)?
  private var deadline = 0.0
  private var jitter = 0.0
  private var interactiveUntil = 0.0

  mutating func interaction(at now: Double) {
    interactiveUntil = now + 0.150
  }

  mutating func delay(pts: Double, now: Double) -> Double {
    defer { previous = (pts, now) }
    guard let previous, pts > previous.pts, pts - previous.pts < 0.040,
          now >= previous.arrival else {
      jitter = 0
      deadline = now
      return 0
    }
    let interval = pts - previous.pts
    let error = min(0.025, abs(now - previous.arrival - interval))
    jitter += (error - jitter) * 0.20

    // Permit more smoothing on uneven links. On a steady link a constant
    // forward correction would accumulate a full half frame of latency.
    let predicted = deadline + interval
    let correction = jitter > 0.004 ? 0.00025 : min(0.00025, max(0, now - predicted))
    let budget = min(interval * 0.5, jitter * 3, now < interactiveUntil ? 0.002 : 0.008)
    deadline = min(now + budget, max(now - 0.012, predicted + correction))
    return max(0, deadline - now)
  }
}

public final class MetalFrameRenderer: @unchecked Sendable {
  public let layer: CAMetalLayer
  // Frame delivery and callback changes share frameLock. The display queue
  // owns GPU work, and callbacks are always invoked outside the lock.
  private var dimensionsHandler: (@Sendable (CGSize) -> Void)?
  private var frameHandler: (@Sendable (CVPixelBuffer, CMTime) -> Void)?
  public var onDimensionsChanged: (@Sendable (CGSize) -> Void)? {
    get { frameLock.withLock { dimensionsHandler } }
    set { frameLock.withLock { dimensionsHandler = newValue } }
  }
  public var onFrame: (@Sendable (CVPixelBuffer, CMTime) -> Void)? {
    get { frameLock.withLock { frameHandler } }
    set { frameLock.withLock { frameHandler = newValue } }
  }
  public var lastDimensions: CGSize { frameLock.withLock { dimensions } }
  public var lastPixelBuffer: CVPixelBuffer? { frameLock.withLock { latest } }

  // A single reschedulable deadline keeps just the latest frame, without
  // blocking VideoToolbox or accumulating work when a drawable stalls.
  private let display = DispatchSource.makeTimerSource(
    flags: .strict, queue: DispatchQueue(label: "io.github.vzts.aphonemirroring.display", qos: .userInteractive))
  private var pacer: WirelessFramePacer?
  private let frameLock = NSLock()
  private var latest: CVPixelBuffer?
  private var dimensions: CGSize = .zero
  private var needsDisplay = false
  private var decodedAt: CFTimeInterval = 0
  private let stats = ScrcpyOptions.frameStats ? PresentationStatistics() : nil

  private let commandQueue: MTLCommandQueue
  private var textureCache: CVMetalTextureCache?
  private let pipeline: MTLRenderPipelineState
  private let sampler: MTLSamplerState

  public init(wireless: Bool = false) throws {
    pacer = wireless ? WirelessFramePacer() : nil
    guard let device = MTLCreateSystemDefaultDevice() else { throw DroidMirroringError.decoder("no Metal device") }
    guard let queue = device.makeCommandQueue() else { throw DroidMirroringError.decoder("no Metal command queue") }
    self.commandQueue = queue

    let layer = CAMetalLayer()
    layer.device = device
    layer.pixelFormat = .bgra8Unorm
    layer.framebufferOnly = true
    // On Wi-Fi a burst can arrive while the compositor still holds both
    // surfaces. Allow one spare drawable without queuing decoded frames.
    layer.maximumDrawableCount = wireless ? 3 : 2
    layer.displaySyncEnabled = false
    layer.isOpaque = true
    self.layer = layer

    guard CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache) == kCVReturnSuccess else {
      throw DroidMirroringError.decoder("could not create Metal texture cache")
    }

    let lib = try device.makeLibrary(source: Self.shaderSource, options: nil)
    let desc = MTLRenderPipelineDescriptor()
    desc.vertexFunction = lib.makeFunction(name: "vs_fullscreen")
    desc.fragmentFunction = lib.makeFunction(name: "fs_nv12_bt709")
    desc.colorAttachments[0].pixelFormat = .bgra8Unorm
    pipeline = try device.makeRenderPipelineState(descriptor: desc)

    let samplerDesc = MTLSamplerDescriptor()
    samplerDesc.minFilter = .linear
    samplerDesc.magFilter = .linear
    guard let s = device.makeSamplerState(descriptor: samplerDesc) else { throw DroidMirroringError.decoder("no Metal sampler") }
    sampler = s

    display.setEventHandler { [weak self] in
      autoreleasepool { self?.drawLatest() }
    }
    display.activate()
  }

  /// Triggered by window input, independently of keyboard/clipboard routing.
  public func noteInteraction() {
    frameLock.withLock {
      guard pacer != nil else { return }
      pacer?.interaction(at: CACurrentMediaTime())
      if needsDisplay { display.schedule(deadline: .now()) }
    }
  }

  public func render(pixelBuffer: CVPixelBuffer, pts: CMTime = .invalid) {
    let size = CGSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
    let (resized, record) = frameLock.withLock {
      let changed = dimensions != size
      latest = pixelBuffer
      dimensions = size
      needsDisplay = true
      decodedAt = CACurrentMediaTime()
      if changed { pacer = pacer.map { _ in WirelessFramePacer() } }
      let delay = pacer?.delay(pts: pts.seconds, now: decodedAt) ?? 0
      display.schedule(deadline: .now() + delay)
      return (changed ? dimensionsHandler : nil, frameHandler)
    }
    resized?(size)
    // Recording receives every decoded frame, including those superseded
    // while the window was occluded or the network delivered a burst.
    if let record {
      let time = pts.isNumeric ? pts : CMTimeMakeWithSeconds(CACurrentMediaTime(), preferredTimescale: 1_000_000_000)
      record(pixelBuffer, time)
    }
  }

  private func drawLatest() {
    guard let cache = textureCache,
          let size = frameLock.withLock({ needsDisplay ? dimensions : nil }) else { return }
    if layer.drawableSize != size { layer.drawableSize = size }
    guard let drawable = layer.nextDrawable() else { return }

    // Select after nextDrawable() returns. A rotation during the wait
    // schedules another pass with the new size.
    let frame = frameLock.withLock { () -> (CVPixelBuffer, CFTimeInterval)? in
      guard dimensions == size else { return nil }
      needsDisplay = false
      return latest.map { ($0, decodedAt) }
    }
    guard let (frame, timestamp) = frame,
          let y = makeTexture(cache: cache, pixelBuffer: frame, plane: 0, format: .r8Unorm),
          let uv = makeTexture(cache: cache, pixelBuffer: frame, plane: 1, format: .rg8Unorm),
          let yTex = CVMetalTextureGetTexture(y), let cbcrTex = CVMetalTextureGetTexture(uv),
          let cmd = commandQueue.makeCommandBuffer() else { return }

    let rpd = MTLRenderPassDescriptor()
    rpd.colorAttachments[0].texture = drawable.texture
    rpd.colorAttachments[0].loadAction = .clear
    rpd.colorAttachments[0].storeAction = .store
    rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

    guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return }
    enc.setRenderPipelineState(pipeline)
    enc.setFragmentTexture(yTex, index: 0)
    enc.setFragmentTexture(cbcrTex, index: 1)
    enc.setFragmentSamplerState(sampler, index: 0)
    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    enc.endEncoding()
    // Core Video can recycle a surface as soon as the texture wrappers
    // are released, even if the GPU is still sampling it.
    let resources = FrameResources(buffer: frame, y: y, uv: uv)
    cmd.addCompletedHandler { _ in withExtendedLifetime(resources) {} }
    if let stats {
      drawable.addPresentedHandler { item in
        stats.presented(decodedAt: timestamp, presentedAt: item.presentedTime)
      }
    }
    cmd.present(drawable)
    cmd.commit()
  }

  private struct FrameResources: @unchecked Sendable {
    let buffer: CVPixelBuffer
    let y: CVMetalTexture
    let uv: CVMetalTexture
  }

  private func makeTexture(cache: CVMetalTextureCache, pixelBuffer: CVPixelBuffer,
                           plane: Int, format: MTLPixelFormat) -> CVMetalTexture? {
    let w = CVPixelBufferGetWidthOfPlane(pixelBuffer, plane)
    let h = CVPixelBufferGetHeightOfPlane(pixelBuffer, plane)
    var ref: CVMetalTexture?
    guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, pixelBuffer, nil, format, w, h, plane, &ref) == kCVReturnSuccess, let ref else { return nil }
    return ref
  }

  private static let shaderSource = """
  #include <metal_stdlib>
  using namespace metal;

  struct VOut { float4 pos [[position]]; float2 uv; };

  vertex VOut vs_fullscreen(uint vid [[vertex_id]]) {
    float2 pts[3] = { float2(-1, -1), float2(3, -1), float2(-1, 3) };
    float2 uvs[3] = { float2(0, 1),   float2(2, 1),  float2(0, -1) };
    VOut o;
    o.pos = float4(pts[vid], 0, 1);
    o.uv = uvs[vid];
    return o;
  }

  fragment float4 fs_nv12_bt709(VOut in [[stage_in]],
                                texture2d<float> yTex   [[texture(0)]],
                                texture2d<float> cbcrTex[[texture(1)]],
                                sampler samp [[sampler(0)]]) {
    float y  = yTex.sample(samp, in.uv).r;
    float2 c = cbcrTex.sample(samp, in.uv).rg - float2(0.5, 0.5);
    float r = y + 1.5748 * c.y;
    float g = y - 0.1873 * c.x - 0.4681 * c.y;
    float b = y + 1.8556 * c.x;
    return float4(r, g, b, 1.0);
  }
  """
}
