import AppKit
import CoreImage
import CoreVideo
import Metal

enum DesktopWindowRole: String {
  case main = "Main", sessionDeck = "SessionDeck", fileDeck = "FileDeck", wall = "wall"

  var initialSize: NSSize {
    switch self {
    case .main: return NSSize(width: 1000, height: 650)
    case .fileDeck: return NSSize(width: 1040, height: 680)
    case .sessionDeck: return NSSize(width: 1280, height: 758)
    case .wall: return NSSize(width: 1280, height: 760)
    }
  }

  var minimum: NSSize {
    switch self {
    case .main: return NSSize(width: 880, height: 580)
    case .fileDeck: return NSSize(width: 740, height: 500)
    case .sessionDeck: return NSSize(width: 640, height: 400)
    case .wall: return NSSize(width: 720, height: 460)
    }
  }
}

func configureWindowContent(_ window: NSWindow, controller: NSViewController,
                            role: DesktopWindowRole, visibleFrame: NSRect?, saved: NSRect? = nil) {
  // Assigning the controller can resize the window. Apply the final geometry afterwards.
  window.contentViewController = controller
  window.isRestorable = false
  if role == .main {
    window.contentMaxSize = NSSize(width: 1160, height: 740)
    window.collectionBehavior.insert(.fullScreenNone)
    window.standardWindowButton(.zoomButton)?.isEnabled = false
  }
  guard let visible = visibleFrame, !visible.isEmpty else {
    window.contentMinSize = role.minimum
    window.setContentSize(role.initialSize)
    window.center()
    return
  }
  let area = NSRect(x: 0, y: 0, width: floor(visible.width * 0.9), height: floor(visible.height * 0.9))
  let available = window.contentRect(forFrameRect: area).size
  let maxWidth = max(1, role == .main ? min(available.width, window.contentMaxSize.width) : available.width)
  let maxHeight = max(1, role == .main ? min(available.height, window.contentMaxSize.height) : available.height)
  var minimum = NSSize(width: min(role.minimum.width, maxWidth),
                       height: min(role.minimum.height, maxHeight))
  var size = role.initialSize
  if role == .sessionDeck {
    let unit = max(1, floor(min(size.width / 16, maxWidth / 16, (maxHeight - 38) / 9)))
    size = NSSize(width: 16 * unit, height: 9 * unit + 38)
    // On a very small display even the normal minimum can exceed the usable area.
    if maxWidth < role.minimum.width || maxHeight < role.minimum.height {
      minimum.width = min(minimum.width, size.width)
      minimum.height = min(minimum.height, size.height)
    } else if size.height < minimum.height {
      size.width = floor((minimum.height - 38) * 16 / 9)
    }
  }
  if let saved { size = window.contentRect(forFrameRect: saved).size }
  window.contentMinSize = minimum
  size.width = min(maxWidth, max(size.width, minimum.width))
  size.height = min(maxHeight, max(size.height, minimum.height))
  var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
  let x = saved?.minX ?? floor(visible.midX - frame.width / 2)
  let y = saved?.minY ?? floor(visible.midY - frame.height / 2)
  frame.origin.x = max(visible.minX, min(x, visible.maxX - frame.width))
  frame.origin.y = max(visible.minY, min(y, visible.maxY - frame.height))
  window.setFrame(frame, display: false)
}

/// Widths and heights here are backing pixels, independent of AppKit points.
struct VideoPresentation: Equatable {
  let sourceWidth, sourceHeight, targetWidth, targetHeight: Int
  let liftShadows: Bool

  static let standard = VideoPresentation(sourceWidth: 0, sourceHeight: 0, targetWidth: 0,
                                          targetHeight: 0, liftShadows: false)

  func scales(width: Int, height: Int) -> Bool {
    guard width == sourceWidth, height == sourceHeight, width > 0, height > 0,
          targetWidth > 0, targetHeight > 0,
          (targetWidth != width || targetHeight != height), targetWidth <= 4096, targetHeight <= 4096,
          targetWidth * targetHeight <= 4096 * 2304 else { return false }
    // The two aspect-preserving dimensions may round independently by half a pixel.
    return abs(targetWidth * height - targetHeight * width) <= max(width, height)
  }
}

final class VideoBufferPool {
  private var pool: CVPixelBufferPool?
  private var dimensions = CGSize.zero

  func discard() {
    pool = nil
    dimensions = .zero
  }

  func buffer(width: Int, height: Int) -> CVPixelBuffer? {
    let size = CGSize(width: width, height: height)
    if size != dimensions {
      let attributes: [String: Any] = [
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height,
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferMetalCompatibilityKey as String: true,
        kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
      ]
      var next: CVPixelBufferPool?
      guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &next) == kCVReturnSuccess
      else { return nil }
      pool = next
      dimensions = size
    }
    var result: CVPixelBuffer?
    let bound = [kCVPixelBufferPoolAllocationThresholdKey as String: 4] as CFDictionary
    guard let pool,
          CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, bound, &result) == kCVReturnSuccess,
          let result else { return nil }
    CVBufferSetAttachment(result, kCVImageBufferCGColorSpaceKey, Self.sRGB, .shouldPropagate)
    return result
  }

  private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
}

final class MacVideoRenderer {
  private let output = VideoBufferPool()
  // libyuv already produced display-encoded RGB. Filtering these samples directly
  // preserves the SDR transfer function and the antialiasing of desktop glyphs.
  private static let context: CIContext = {
    let options: [CIContextOption: Any] = [
      .workingColorSpace: NSNull(), .outputColorSpace: NSNull(), .cacheIntermediates: false,
    ]
    if let device = MTLCreateSystemDefaultDevice() { return CIContext(mtlDevice: device, options: options) }
    return CIContext(options: options)
  }()
  private static let softwareContext = CIContext(options: [
    .workingColorSpace: NSNull(), .outputColorSpace: NSNull(),
    .cacheIntermediates: false, .useSoftwareRenderer: true,
  ])

  // A single gain for R/G/B preserves neutral greys and the hue of dark colors.
  // The midpoint, highlights and both endpoints are identical to the standard view.
  private static let cubeSize = 33
  private static let shadowCube: Data = {
    let n = cubeSize
    var values: [Float] = []
    values.reserveCapacity(n * n * n * 4)
    for b in 0..<n {
      for g in 0..<n {
        for r in 0..<n {
          let peak = Float(max(r, g, b)) / Float(n - 1)
          let fade = max(0, 1 - 2 * peak)
          let gain = 1 + 1.35 * fade * fade * fade
          values.append(Float(r) / Float(n - 1) * gain)
          values.append(Float(g) / Float(n - 1) * gain)
          values.append(Float(b) / Float(n - 1) * gain)
          values.append(1)
        }
      }
    }
    return values.withUnsafeBytes { Data($0) }
  }()

  func present(_ source: CVPixelBuffer, as settings: VideoPresentation, accelerated: Bool) -> CVPixelBuffer? {
    let w = CVPixelBufferGetWidth(source), h = CVPixelBufferGetHeight(source)
    let scale = settings.scales(width: w, height: h)
    guard scale || settings.liftShadows else {
      output.discard()
      return source
    }
    let width = scale ? settings.targetWidth : w
    let height = scale ? settings.targetHeight : h
    guard let destination = output.buffer(width: width, height: height) else { return nil }
    var image = CIImage(cvPixelBuffer: source, options: [.colorSpace: NSNull()])
    let bounds = CGRect(x: 0, y: 0, width: width, height: height)
    if scale {
      let sy = CGFloat(height) / CGFloat(h)
      let sx = CGFloat(width) / CGFloat(w)
      image = image.clampedToExtent().applyingFilter("CILanczosScaleTransform", parameters: [
        kCIInputScaleKey: sy, kCIInputAspectRatioKey: sx / sy,
      ]).cropped(to: bounds)
    }
    if settings.liftShadows {
      image = image.applyingFilter("CIColorCube", parameters: [
        "inputCubeDimension": Self.cubeSize, "inputCubeData": Self.shadowCube,
      ])
    }
    let context = accelerated ? Self.context : Self.softwareContext
    context.render(image, to: destination, bounds: bounds, colorSpace: nil)
    return destination
  }
}

/// Use the VideoToolbox IOSurface directly, keeping CPU conversion available
/// for planar decoder buffers, missing Metal support, and resource failures.
final class MacNativeVideoRenderer {
  private struct Pipeline {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let shader: MTLRenderPipelineState
  }

  private static let pipeline: Pipeline? = {
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
          let library = try? device.makeLibrary(source: MacNativeVideoRenderer.shader, options: nil)
    else { return nil }
    let description = MTLRenderPipelineDescriptor()
    description.vertexFunction = library.makeFunction(name: "videoVertex")
    description.fragmentFunction = library.makeFunction(name: "videoPixel")
    description.colorAttachments[0].pixelFormat = .bgra8Unorm
    guard let shader = try? device.makeRenderPipelineState(descriptor: description) else { return nil }
    return Pipeline(device: device, queue: queue, shader: shader)
  }()

  private var cache: CVMetalTextureCache?
  private let output = VideoBufferPool()
  private var unavailable = false

  init() {
    if let pipeline = Self.pipeline {
      CVMetalTextureCacheCreate(nil, nil, pipeline.device, nil, &cache)
    }
  }

  var available: Bool { cache != nil }

  private struct Parameters {
    var width, height, cropX, cropY, sharpness: Float
    var color, scale, shadows: UInt32
  }

  func present(_ source: CVPixelBuffer, color: Int32, sharpness: UInt32,
               visible: (width: Int, height: Int)? = nil,
               as settings: VideoPresentation) -> (CVPixelBuffer, UInt32)? {
    let format = CVPixelBufferGetPixelFormatType(source)
    guard let pipeline = Self.pipeline, let cache, !unavailable,
          format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
            format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
          (2...7).contains(color), CVPixelBufferGetPlaneCount(source) == 2 else { return nil }
    let codedWidth = CVPixelBufferGetWidth(source), codedHeight = CVPixelBufferGetHeight(source)
    let width = visible?.width ?? codedWidth, height = visible?.height ?? codedHeight
    guard width > 0, height > 0, width <= codedWidth, height <= codedHeight else { return nil }
    let scale = settings.scales(width: width, height: height)
    let w = scale ? settings.targetWidth : width
    let h = scale ? settings.targetHeight : height
    func texture(_ buffer: CVPixelBuffer, _ format: MTLPixelFormat, _ w: Int, _ h: Int, _ plane: Int,
                 _ usage: MTLTextureUsage = .shaderRead)
      -> CVMetalTexture? {
      var image: CVMetalTexture?
      let attributes = [kCVMetalTextureUsage as String: usage.rawValue] as CFDictionary
      guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, attributes, format,
                                                      w, h, plane, &image) == kCVReturnSuccess
      else { return nil }
      return image
    }
    guard let destination = output.buffer(width: w, height: h),
          let luma = texture(source, .r8Unorm, codedWidth, codedHeight, 0),
          let chroma = texture(source, .rg8Unorm, CVPixelBufferGetWidthOfPlane(source, 1),
                               CVPixelBufferGetHeightOfPlane(source, 1), 1),
          let surface = texture(destination, .bgra8Unorm, w, h, 0, .renderTarget),
          let y = CVMetalTextureGetTexture(luma), let uv = CVMetalTextureGetTexture(chroma),
          let rgb = CVMetalTextureGetTexture(surface),
          let commands = pipeline.queue.makeCommandBuffer() else { return nil }
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = rgb
    pass.colorAttachments[0].loadAction = .dontCare
    pass.colorAttachments[0].storeAction = .store
    guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return nil }
    var parameters = Parameters(width: Float(width), height: Float(height),
                                cropX: Float(width) / Float(codedWidth),
                                cropY: Float(height) / Float(codedHeight),
                                sharpness: (Float(min(sharpness, 300)) - 100) / 200,
                                color: UInt32(color), scale: scale ? 1 : 0,
                                shadows: settings.liftShadows ? 1 : 0)
    encoder.setRenderPipelineState(pipeline.shader)
    encoder.setFragmentTexture(y, index: 0)
    encoder.setFragmentTexture(uv, index: 1)
    encoder.setFragmentBytes(&parameters, length: MemoryLayout<Parameters>.stride, index: 0)
    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    encoder.endEncoding()
    let completion = DispatchSemaphore(value: 0)
    commands.addCompletedHandler { (_: MTLCommandBuffer) -> Void in
      // Keep both IOSurfaces and the cache views leased even after a timeout.
      withExtendedLifetime((source, destination, luma, chroma, surface)) {
        _ = completion.signal()
      }
    }
    commands.commit()
    guard completion.wait(timeout: .now() + .milliseconds(500)) == .success,
          commands.status == .completed else {
      unavailable = true
      return nil
    }
    let duration = (commands.gpuEndTime - commands.gpuStartTime) * 1_000_000
    let micros = duration > 0 && duration < 1_000_000 ? UInt32(max(1, duration)) : 0
    return (destination, micros)
  }

  // Same range, sampling and contrast rules as the Windows shader. All work
  // touches the decode and output surfaces in one Metal draw.
  private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Vertex { float4 position [[position]]; float2 uv; };
    struct Video { float width, height, cropX, cropY, sharpness; uint color, scale, shadows; };
    vertex Vertex videoVertex(uint i [[vertex_id]]) {
      float2 uv = float2((i << 1) & 2, i & 2);
      return { float4(uv * float2(2, -2) + float2(-1, 1), 0, 1), uv };
    }
    float3 sampleVideo(texture2d<float> y, texture2d<float> uv, float2 p, constant Video& video) {
      constexpr sampler edge(coord::normalized, address::clamp_to_edge, filter::linear);
      if (video.cropX != 1 || video.cropY != 1) {
        float2 halfPixel = 0.5 / float2(video.width, video.height);
        p = clamp(p, halfPixel, 1 - halfPixel) * float2(video.cropX, video.cropY);
      }
      uint color = video.color;
      bool fullRange = (color & 1) != 0;
      float l = y.sample(edge, p).r * 255;
      l = fullRange ? l / 255 : (l - 16) / 219;
      float2 c = (uv.sample(edge, p).rg * 255 - 128) / (fullRange ? 255 : 224);
      if (color >= 6)
        return saturate(l + float3(1.4746 * c.y, -0.164553 * c.x - 0.571353 * c.y, 1.8814 * c.x));
      if (color >= 4)
        return saturate(l + float3(1.5748 * c.y, -0.187324 * c.x - 0.468124 * c.y, 1.8556 * c.x));
      return saturate(l + float3(1.402 * c.y, -0.344136 * c.x - 0.714136 * c.y, 1.772 * c.x));
    }
    float3 weights(float t) {
      float t2 = t * t, t3 = t2 * t;
      return float3(-0.5 * t + t2 - 0.5 * t3, 1 + 0.5 * (t - t2), 0.5 * (t3 - t2));
    }
    float3 cubic(texture2d<float> y, texture2d<float> uv, float2 point, constant Video& video) {
      const float2 size(video.width, video.height);
      float2 p = point * size - 0.5;
      float2 t = fract(p);
      float3 wx = weights(t.x), wy = weights(t.y);
      float2 central = t * (0.5 + t * (2 - 1.5 * t)) / float2(wx.y, wy.y);
      const float2 base = floor(p) + 0.5;
      float3 xx = (base.x + float3(-1, central.x, 2)) / size.x;
      float3 yy = (base.y + float3(-1, central.y, 2)) / size.y;
      float3 sum = 0;
      for (uint row = 0; row < 3; ++row)
        for (uint col = 0; col < 3; ++col)
          sum += wx[col] * wy[row] * sampleVideo(y, uv, float2(xx[col], yy[row]), video);
      return saturate(sum);
    }
    fragment float4 videoPixel(Vertex vertex [[stage_in]], texture2d<float> y [[texture(0)]],
                               texture2d<float> uv [[texture(1)]], constant Video& video [[buffer(0)]]) {
      const float2 p = vertex.uv, step = 1 / float2(video.width, video.height);
      float3 center = video.scale ? cubic(y, uv, p, video) : sampleVideo(y, uv, p, video);
      if (video.sharpness != 0) {
        float3 l = sampleVideo(y, uv, p - float2(step.x, 0), video);
        float3 r = sampleVideo(y, uv, p + float2(step.x, 0), video);
        float3 t = sampleVideo(y, uv, p - float2(0, step.y), video);
        float3 b = sampleVideo(y, uv, p + float2(0, step.y), video);
        float3 lo = min(center, min(min(l, r), min(t, b)));
        float3 hi = max(center, max(max(l, r), max(t, b)));
        float3 weight = -0.12 * video.sharpness * sqrt(saturate(min(lo, 1 - hi) / max(hi, 1.0 / 255)));
        center = clamp((center + weight * (l + r + t + b)) / (1 + 4 * weight), lo, hi);
      }
      if (video.shadows) {
        float fade = max(0.0, 1 - 2 * max(center.r, max(center.g, center.b)));
        center *= 1 + 1.35 * fade * fade * fade;
      }
      return float4(center, 1);
    }
    """
}
