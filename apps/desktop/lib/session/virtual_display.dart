import 'dart:math' as math;
import 'dart:ui';

/// Per connection. A successful reply can precede the first virtual frame.
enum VirtualStartup { waiting, creating, created, active, failed, skipped }

/// Window dimensions are physical pixels. Send their logical scale separately.
Map<String, Object?> virtualDisplaySpec(FlutterView view) {
  final window = view.physicalSize;
  final size = window.shortestSide >= 640 ? window : view.display.size;
  final width = math.max(640.0, size.width);
  final height = math.max(640.0, size.height);
  final factor = math.min(
    math.min(1.0, 8192 / math.max(width, height)),
    math.sqrt(8192 * 4320 / (width * height)),
  );
  int pixels(double extent) => math.max(640, (extent * factor).floor() & ~1);
  final fps = view.display.refreshRate;
  return {
    'width': pixels(width),
    'height': pixels(height),
    'fps': fps > 0 && fps.isFinite ? fps.round().clamp(30, 120) : 60,
    'scale_percent': (view.devicePixelRatio * 100).round().clamp(100, 300),
  };
}
