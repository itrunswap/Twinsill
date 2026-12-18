#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <math.h>
#import <stdlib.h>

// AppKit can return a bitmap for a standard cursor whose template is vector
// artwork or uses a different backing scale. Compare visible pixels and the
// normalized hot spot, independently of TIFF encoding, DPI, or metadata.
static NSData *signature(NSCursor *cursor) {
  NSImage *image = cursor.image;
  if (!image || image.size.width <= 0 || image.size.height <= 0) return nil;
  CGImageRef cg = [image CGImageForProposedRect:NULL context:nil hints:nil];
  if (!cg) return nil;
  enum { edge = 32 };
  uint8_t rgba[edge * edge * 4] = {};
  CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
  if (!rgb) return nil;
  CGContextRef ctx = CGBitmapContextCreate(rgba, edge, edge, 8, edge * 4, rgb,
      kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
  CGColorSpaceRelease(rgb);
  if (!ctx) return nil;
  CGContextDrawImage(ctx, CGRectMake(0, 0, edge, edge), cg);
  CGContextRelease(ctx);
  uint8_t mask[edge * edge + 2];
  for (size_t i = 0; i < edge * edge; ++i) {
    const uint8_t *p = rgba + i * 4;
    mask[i] = p[3] < 48 ? 0 : p[0] + p[1] + p[2] > (3 * p[3]) / 2 ? 2 : 1;
  }
  mask[edge * edge] = (uint8_t)fmin(31, fmax(0, lround(31 * cursor.hotSpot.x / image.size.width)));
  mask[edge * edge + 1] = (uint8_t)fmin(31, fmax(0, lround(31 * cursor.hotSpot.y / image.size.height)));
  return [NSData dataWithBytes:mask length:sizeof(mask)];
}

// Keep a shape's wire code with its identity and bitmap. Skipping an unavailable
// AppKit cursor must never shift the codes of the remaining shapes.
@interface NexDeskCursorEntry : NSObject {
@public
  NSCursor *cursor;
  NSData *pixels;
  int code;
}
@end
@implementation NexDeskCursorEntry
@end

typedef NSArray<NexDeskCursorEntry *> CursorTable;

// Negative values are local diagnostics for cursor_macos.rs. Only the required
// arrow's getter status crosses the bridge; optional shapes are best effort.
typedef enum {
  CursorOK = 0,
  CursorMissing = -1,
  CursorGetterException = -2,
  CursorCurrentMissing = -3,
  CursorSampleException = -4,
  CursorNoGUISession = -5,
  CursorAppKitUnavailable = -6,
  CursorAppKitException = -7,
  CursorMainTimeout = -8,
  CursorOffMain = -9,
  CursorUnavailable = -10,
} CursorStatus;

static CursorStatus addCursor(NSMutableArray<NexDeskCursorEntry *> *table, int code,
                              NSCursor *(^readCursor)(void)) {
  // Even nominally non-null system cursors can be nil in a headless agent.
  // Keep the getter inside this boundary as it may itself raise an exception.
  @try {
    NSCursor *cursor = readCursor();
    if (!cursor) return CursorMissing;
    NexDeskCursorEntry *entry = [NexDeskCursorEntry new];
    entry->cursor = cursor;
    entry->code = code;
    entry->pixels = signature(cursor);
    [table addObject:entry];
    return CursorOK;
  } @catch (NSException *exception) {
    return CursorGetterException;
  }
}

static CursorTable *buildCursorTable(Class source, CursorStatus *status) {
  NSMutableArray<NexDeskCursorEntry *> *table = [NSMutableArray new];
  *status = addCursor(table, 0, ^{ return [source arrowCursor]; });
  if (*status != CursorOK) return nil;
  addCursor(table, 1, ^{ return [source IBeamCursor]; });
  addCursor(table, 1, ^{ return [source IBeamCursorForVerticalLayout]; });
  addCursor(table, 2, ^{ return [source pointingHandCursor]; });
  addCursor(table, 2, ^{ return [source openHandCursor]; });
  addCursor(table, 2, ^{ return [source closedHandCursor]; });
  addCursor(table, 4, ^{ return [source crosshairCursor]; });
  addCursor(table, 5, ^{ return [source resizeUpDownCursor]; });
  addCursor(table, 5, ^{ return [source resizeDownCursor]; });
  addCursor(table, 5, ^{ return [source resizeUpCursor]; });
  addCursor(table, 6, ^{ return [source resizeLeftRightCursor]; });
  addCursor(table, 6, ^{ return [source resizeLeftCursor]; });
  addCursor(table, 6, ^{ return [source resizeRightCursor]; });
  addCursor(table, 10, ^{ return [source operationNotAllowedCursor]; });
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 150000
  if (@available(macOS 15.0, *)) {
    addCursor(table, 7, ^{
      return [source frameResizeCursorFromPosition:NSCursorFrameResizePositionTopLeft
                                     inDirections:NSCursorFrameResizeDirectionsAll];
    });
    addCursor(table, 8, ^{
      return [source frameResizeCursorFromPosition:NSCursorFrameResizePositionTopRight
                                     inDirections:NSCursorFrameResizeDirectionsAll];
    });
  }
#endif
  return [table copy];
}

static int matchSignature(NSData *sample, CursorTable *table) {
  const uint8_t *pixels = sample.bytes;
  int best = 0;
  NSUInteger bestError = NSUIntegerMax;
  for (NexDeskCursorEntry *entry in table) {
    NSData *reference = entry->pixels;
    if (reference.length != sample.length || sample.length < 3) continue;
    const uint8_t *other = reference.bytes;
    NSUInteger size = reference.length - 2;
    if (abs(pixels[size] - other[size]) > 2 || abs(pixels[size+1] - other[size+1]) > 2) continue;
    NSUInteger error = 0, visible = 0;
    for (NSUInteger j = 0; j < size; ++j) {
      visible += pixels[j] != 0 || other[j] != 0;
      error += pixels[j] != other[j];
    }
    if (visible && error * 12 <= visible && error < bestError) {
      bestError = error;
      best = entry->code;
    }
  }
  return best;
}

// AppKit returns a snapshot for another application's cursor. Compare the image
// when the system does not return one of our process's singleton objects.
static int shape(Class source, BOOL visible) {
  // All samples run on the main thread. Publish only a completed table, never
  // throw through dispatch_once, and allow the next session to retry on failure.
  // Validate even when hidden: open() decides whether capture embeds the cursor.
  static CursorTable *table;
  if (!table) {
    CursorStatus status;
    table = buildCursorTable(source, &status);
    if (!table) return status == CursorOK ? CursorUnavailable : status;
  }
  if (!visible) return 11;
  NSCursor *current = [source currentSystemCursor];
  if (!current) return CursorCurrentMissing;
  for (NexDeskCursorEntry *entry in table) {
    if (entry->cursor == current) return entry->code;
  }
  NSData *image = signature(current);
  if (!image) return 0;
  static NSData *previous;
  static int last;
  if (![image isEqualToData:previous]) {
    previous = image;
    last = matchSignature(image, table);
  }
  return last;
}

// Main-thread only. A process without a GUI session must still be able to
// serve files, and must not lazily initialize AppKit from the cursor sampler.
static CursorStatus agentAppStatus;

static int sampleOnMain(void) {
  if (!NSThread.isMainThread) return CursorOffMain;
  if (agentAppStatus != CursorOK) return agentAppStatus;
  @autoreleasepool {
    @try { return shape(NSCursor.class, CGCursorIsVisible()); }
    @catch (NSException *exception) { return CursorSampleException; }
  }
}

// Variable-refresh modes may report 0 Hz through CGDisplayMode.
static uint32_t screenRate(CGDirectDisplayID display) {
  if (agentAppStatus != CursorOK) return 0;
  if (@available(macOS 12.0, *)) {
    @try {
      for (NSScreen *screen in NSScreen.screens) {
        if ([screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == display)
          return (uint32_t)screen.maximumFramesPerSecond;
      }
    } @catch (NSException *exception) { return 0; }
  }
  return 0;
}

uint32_t nexdesk_screen_max_fps(CGDirectDisplayID display) {
  @autoreleasepool {
    if (NSThread.isMainThread) return screenRate(display);
    __block uint32_t value = 0;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_main_queue(), ^{
      value = screenRate(display);
      dispatch_semaphore_signal(done);
    });
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC)))
      return 0;
    return value;
  }
}

int nexdesk_system_cursor(void) {
  @autoreleasepool {
    if (NSThread.isMainThread) return sampleOnMain();
    __block int value = CursorUnavailable;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_main_queue(), ^{ value = sampleOnMain(); dispatch_semaphore_signal(done); });
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC))) {
      return CursorMainTimeout;
    }
    return value;
  }
}

// Called only from twinsill-agent's main(), never from the Flutter application
// (which shares the bundle and the platform library). The system picker and
// explicit permission requests still need an app capable of presenting UI.
void nexdesk_prepare_agent_app(void) {
  @autoreleasepool {
    if (!NSThread.isMainThread) return;
    agentAppStatus = CursorNoGUISession;
    CFDictionaryRef session = CGSessionCopyCurrentDictionary();
    if (!session) return;
    CFRelease(session);
    @try {
      NSApplication *app = [NSApplication sharedApplication];
      if (!app) {
        agentAppStatus = CursorAppKitUnavailable;
        return;
      }
      // Do not call run/finishLaunching or activate the helper. The CF loop
      // below already services the main queue and the Flutter app owns the UI.
      if (app.activationPolicy != NSApplicationActivationPolicyAccessory &&
          ![app setActivationPolicy:NSApplicationActivationPolicyAccessory] &&
          app.activationPolicy == NSApplicationActivationPolicyRegular) {
        [app setActivationPolicy:NSApplicationActivationPolicyProhibited];
      }
      agentAppStatus = CursorOK;
    } @catch (NSException *exception) {
      agentAppStatus = CursorAppKitException;
    }
  }
}

// The headless agent runs Tokio off the main thread. Keep the main dispatch
// queue serviceable for AppKit and ScreenCaptureKit without opening a window.
void nexdesk_run_agent_loop(void) {
  @autoreleasepool {
    [NSRunLoop.currentRunLoop addPort:[NSPort port] forMode:NSDefaultRunLoopMode];
    CFRunLoopRun();
  }
}
void nexdesk_stop_agent_loop(void) {
  dispatch_async(dispatch_get_main_queue(), ^{ CFRunLoopStop(CFRunLoopGetMain()); });
}
