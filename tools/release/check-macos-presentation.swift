import AppKit
import CoreVideo

@main
enum CheckMacPresentation {
  static func checkFileOffer(_ window: NSWindow) {
    func make(_ names: [String], _ stamp: Int = 50) -> RemoteFileSelection? {
      RemoteFileSelection(["id": "offer", "stamp": stamp, "items": names] as [String: Any],
                          clipboardStamp: 50)
    }
    precondition(make([]) == nil)
    precondition(make(["目录"], 49) == nil)
    precondition(make(["目录", "目录"]) == nil)
    precondition(make(["../文件"]) == nil)
    precondition(make(["/Users/other"]) == nil)
    precondition(make((0...32).map { String($0) }) == nil)
    let offer = make(["空目录", "测试文件.txt"])!
    precondition(offer.count == 2 && offer.stamp == 50)
    precondition(offer.canPresent(key: true, active: true, visible: true))
    precondition(!offer.canPresent(key: false, active: false, visible: true))
    let explicit = RemoteFileSelection(["id": "copy", "stamp": 50, "items": ["文档"],
                                        "explicitCopy": true] as [String: Any], clipboardStamp: 50)!
    precondition(explicit.canPresent(key: false, active: false, visible: true))
    precondition(!explicit.canPresent(key: false, active: true, visible: true))
    precondition(!explicit.canPresent(key: false, active: false, visible: false))
    let banner = SessionFileOfferBanner(window: window) { _, _, _ in
      preconditionFailure("Merely presenting an offer must never request file data")
    }
    let count = window.contentView!.subviews.count
    let focused = window.firstResponder
    precondition(banner.show(offer))
    precondition(banner.show(offer))
    window.contentView?.layoutSubtreeIfNeeded()
    precondition(window.firstResponder === focused)
    precondition(window.contentView!.subviews.count == count + 1)
    precondition(!banner.revoke("stale"))
    precondition(banner.revoke("offer"))
    precondition(window.contentView!.subviews.count == count)
  }

  static func main() {
    _ = NSApplication.shared
    for screen in [NSRect(x: 0, y: 24, width: 1920, height: 1080),
                   NSRect(x: 0, y: 24, width: 1440, height: 850),
                   NSRect(x: -1280, y: 140, width: 1280, height: 700),
                   NSRect(x: 100, y: 50, width: 600, height: 360)] {
      let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                            backing: .buffered, defer: false)
      let controller = NSViewController()
      controller.view = NSView(frame: .zero)
      configureWindowContent(window, controller: controller, role: .sessionDeck, visibleFrame: screen)
      let size = window.contentRect(forFrameRect: window.frame).size
      precondition(screen.contains(window.frame))
      precondition(size.width >= min(500, screen.width * 0.8))
      precondition(window.contentMinSize.width <= size.width && window.contentMinSize.height <= size.height)
      precondition(window.frame.width <= screen.width * 0.9 && window.frame.height <= screen.height * 0.9)
      precondition(controller.view.frame.size == size && abs(size.width - (size.height - 38) * 16 / 9) < 2)
      if screen.width == 1920 {
        precondition(size == NSSize(width: 1280, height: 758))
        precondition(window.contentMinSize == NSSize(width: 640, height: 400))
        checkFileOffer(window)
      }
      print("usable screen \(screen), initial content \(size) points")
    }

    for role in [DesktopWindowRole.main, .fileDeck, .wall] {
      let screen = NSRect(x: -1920, y: 0, width: 1920, height: 1080)
      let window = NSWindow(contentRect: .zero, styleMask: [.titled, .resizable],
                            backing: .buffered, defer: false)
      let controller = NSViewController()
      controller.view = NSView(frame: .zero)
      configureWindowContent(window, controller: controller, role: role, visibleFrame: screen)
      precondition(window.contentRect(forFrameRect: window.frame).size == role.initialSize)
      precondition(window.contentMinSize == role.minimum)
      if role == .wall {
        precondition(role.initialSize == NSSize(width: 1280, height: 760))
        precondition(role.minimum == NSSize(width: 720, height: 460))
        precondition(!window.collectionBehavior.contains(.fullScreenNone))
      }
      if role == .main {
        precondition(window.contentMaxSize == NSSize(width: 1160, height: 740))
        precondition(window.collectionBehavior.contains(.fullScreenNone))
        precondition(window.standardWindowButton(.zoomButton)?.isEnabled != true)
      }
      let oversized = NSRect(x: -2000, y: -100, width: 3000, height: 2000)
      configureWindowContent(window, controller: controller, role: role, visibleFrame: screen,
                             saved: oversized)
      precondition(screen.contains(window.frame))
    }

    let width = 320, height = 48
    let levels: [UInt8] = [0, 8, 17, 32, 48, 64, 96, 128, 224, 255]
    let pool = VideoBufferPool()
    let source = pool.buffer(width: width, height: height)!
    precondition(CVPixelBufferLockBaseAddress(source, []) == kCVReturnSuccess)
    let base = CVPixelBufferGetBaseAddress(source)!.assumingMemoryBound(to: UInt8.self)
    let stride = CVPixelBufferGetBytesPerRow(source)
    for y in 0..<height {
      for x in 0..<width {
        let offset = y * stride + x * 4
        let level: UInt8 = y < height / 2 ? levels[x / 32] : (x < 160 ? 32 : 224)
        for c in 0..<3 { base[offset + c] = level }
        if y >= height / 2 && x < 80 {
          base[offset] = 90; base[offset + 1] = 60; base[offset + 2] = 30
        }
        base[offset + 3] = 255
      }
    }
    CVPixelBufferUnlockBaseAddress(source, [])

    let renderer = MacVideoRenderer()
    let original = renderer.present(source, as: .standard, accelerated: true)!
    precondition(original === source)
    let fit = VideoPresentation(sourceWidth: width, sourceHeight: height,
                                targetWidth: 480, targetHeight: 72, liftShadows: false)
    precondition(!fit.scales(width: 640, height: 360))
    precondition(!VideoPresentation(sourceWidth: width, sourceHeight: height, targetWidth: 500,
                                    targetHeight: 72, liftShadows: false).scales(width: width, height: height))
    let drawn = renderer.present(source, as: fit, accelerated: true)!
    precondition(CVPixelBufferGetWidth(drawn) == 480 && CVPixelBufferGetHeight(drawn) == 72)
    let lifted = renderer.present(source, as: VideoPresentation(
      sourceWidth: width, sourceHeight: height, targetWidth: 480, targetHeight: 72, liftShadows: true),
      accelerated: true)!

    var maximumError = 0, previous = -1
    for (i, level) in levels.enumerated() {
      let x = i * 48 + 24
      let normal = pixel(drawn, x, 15), liftedTone = pixel(lifted, x, 15)
      maximumError = max(maximumError, normal.prefix(3).map { abs($0 - Int(level)) }.max()!)
      precondition(normal[3] == 255 && liftedTone[3] == 255)
      precondition(liftedTone[0] == liftedTone[1] && liftedTone[1] == liftedTone[2])
      precondition(liftedTone[1] >= previous)
      if level == 17 { precondition((29...34).contains(liftedTone[1])) }
      if level == 0 || level >= 128 { precondition(abs(liftedTone[1] - Int(level)) <= 1) }
      previous = liftedTone[1]
    }
    let color = pixel(drawn, 40, 55)
    precondition(zip(color, [90, 60, 30, 255]).allSatisfy { abs($0.0 - $0.1) <= 1 })
    let edge = pixel(drawn, 240, 55)[1] - pixel(drawn, 239, 55)[1]
    // At this pixel phase ordinary bilinear interpolation gives 128 out of 192.
    precondition(maximumError <= 1 && edge > 128)
    print("SDR grey max error \(maximumError)/255, 1.5x text edge \(edge)/192, lifted 17 -> \(pixel(lifted, 120, 15)[1])")
    checkNativeCrop()
  }

  static func checkNativeCrop() {
    let renderer = MacNativeVideoRenderer()
    guard renderer.available else {
      precondition(ProcessInfo.processInfo.environment["NEXDESK_REQUIRE_VIDEOTOOLBOX"] == nil)
      print("Metal unavailable. Skipping native NV12 crop check.")
      return
    }
    let attributes: [String: Any] = [
      kCVPixelBufferMetalCompatibilityKey as String: true,
      kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
    ]
    var buffer: CVPixelBuffer?
    precondition(CVPixelBufferCreate(nil, 8, 8, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                    attributes as CFDictionary, &buffer) == kCVReturnSuccess)
    let source = buffer!
    let visible = (width: 7, height: 5)
    precondition(CVPixelBufferLockBaseAddress(source, []) == kCVReturnSuccess)
    let yPlane = CVPixelBufferGetBaseAddressOfPlane(source, 0)!.assumingMemoryBound(to: UInt8.self)
    let yStride = CVPixelBufferGetBytesPerRowOfPlane(source, 0)
    for y in 0..<8 {
      for x in 0..<8 {
        yPlane[y * yStride + x] = x < visible.width && y < visible.height ? 64 : 255
      }
    }
    let uvPlane = CVPixelBufferGetBaseAddressOfPlane(source, 1)!
    memset(uvPlane, 128, 4 * CVPixelBufferGetBytesPerRowOfPlane(source, 1))
    CVPixelBufferUnlockBaseAddress(source, [])

    let fit = VideoPresentation(sourceWidth: visible.width, sourceHeight: visible.height,
                                targetWidth: 14, targetHeight: 10, liftShadows: false)
    for (settings, width, height) in [(VideoPresentation.standard, 7, 5), (fit, 14, 10)] {
      let (output, _) = renderer.present(source, color: 5, sharpness: 150, visible: visible,
                                         as: settings)!
      precondition(CVPixelBufferGetWidth(output) == width && CVPixelBufferGetHeight(output) == height)
      precondition(pixel(output, width - 1, height - 1).prefix(3).allSatisfy { abs($0 - 64) <= 1 })
    }
    print("BT.709 Full NV12 IOSurface crop verified at 1x and 2x")
  }

  static func pixel(_ image: CVPixelBuffer, _ x: Int, _ y: Int) -> [Int] {
    precondition(CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess)
    defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
    let ptr = CVPixelBufferGetBaseAddress(image)!.assumingMemoryBound(to: UInt8.self)
    let offset = y * CVPixelBufferGetBytesPerRow(image) + x * 4
    return (0..<4).map { Int(ptr[offset + $0]) }
  }
}
