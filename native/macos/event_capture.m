#import "../video/event_capture.h"
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreVideo/CVPixelBufferIOSurface.h>
#import <CoreGraphics/CoreGraphics.h>
#import <math.h>
#import <stdatomic.h>

static atomic_bool preferFiltered;
static atomic_uint streams, filteredStreams;
void nexdesk_prefer_private_capture(int enabled) { atomic_store(&preferFiltered, enabled != 0); }
int nexdesk_private_capture_ready(void) {
  unsigned count = atomic_load(&streams);
  return count != 0 && count == atomic_load(&filteredStreams);
}

API_AVAILABLE(macos(12.3))
@interface NexDeskStreamOutput : NSObject <SCStreamOutput, SCStreamDelegate> {
@public
  CVPixelBufferRef latest;
  CVPixelBufferRef mapped;
  BOOL ended;
  BOOL invalidate;
  CGRect bounds;
  uint32_t displayID;
  NSTimeInterval nextModeCheck;
  BOOL nativePixels;
  BOOL filtered;
  size_t sourceWidth, sourceHeight, maxWidth, maxHeight;
  NexDeskMacDesktopFrame latestFrame;
}
@property(nonatomic, strong) NSCondition *condition;
@property(nonatomic, strong) SCStream *stream;
@property(nonatomic, strong) SCContentFilter *filter;
@property(nonatomic) BOOL showsCursor;
@property(nonatomic, strong) SCStreamConfiguration *config;
@property(nonatomic, strong) dispatch_queue_t queue;
- (BOOL)updateSize:(SCStream *)stream;
- (int32_t)takeImage:(CVPixelBufferRef *)image timeout:(uint32_t)timeout info:(NexDeskMacDesktopFrame *)info;
@end

static BOOL validSize(size_t w, size_t h) {
  return w >= 2 && h >= 2 && w <= 8192 && h <= 8192 && w*h <= 8192ULL*4320;
}

static void fitNative(size_t *width, size_t *height, size_t maxWidth, size_t maxHeight) {
  size_t w = *width, h = *height;
  if (!maxWidth || !maxHeight) {
    if (w <= 8192 && h <= 8192 && w * h <= 8192 * 4320) {
      *width = w & ~(size_t)1; *height = h & ~(size_t)1;
      return;
    }
    maxWidth = 8192; maxHeight = 4320;
  }
  if (h > w) {
    size_t swap = maxWidth;
    maxWidth = maxHeight; maxHeight = swap;
  }
  if (w > maxWidth || h > maxHeight) {
    if (w * maxHeight >= h * maxWidth) {
      h = h * maxWidth / w;
      w = maxWidth;
    } else {
      w = w * maxHeight / h;
      h = maxHeight;
    }
  }
  *width = MAX(2, w & ~(size_t)1);
  *height = MAX(2, h & ~(size_t)1);
}

@implementation NexDeskStreamOutput
- (void)dealloc {
  if (mapped) { CVPixelBufferUnlockBaseAddress(mapped,kCVPixelBufferLock_ReadOnly); CVPixelBufferRelease(mapped); }
  if (latest) CVPixelBufferRelease(latest);
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
  [self.condition lock]; ended = YES; [self.condition signal]; [self.condition unlock];
}

- (BOOL)updateSize:(SCStream *)stream {
  size_t w = sourceWidth, h = sourceHeight;
  if (nativePixels) fitNative(&w, &h, maxWidth, maxHeight);
  if (self.config.width == w && self.config.height == h) return NO;
  self.config.width = w; self.config.height = h;
  if (nativePixels) {
    [self.condition lock];
    if (latest) { CVPixelBufferRelease(latest); latest = NULL; }
    invalidate = YES;
    [self.condition signal]; [self.condition unlock];
  }
  [stream updateConfiguration:self.config completionHandler:^(NSError *error) {
    if (error) { [self.condition lock]; self->ended = YES; [self.condition signal]; [self.condition unlock]; }
  }];
  return YES;
}

- (int32_t)takeImage:(CVPixelBufferRef *)image timeout:(uint32_t)timeout info:(NexDeskMacDesktopFrame *)info {
  [self.condition lock];
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout / 1000.0];
  while (!ended && !latest && !invalidate && [self.condition waitUntilDate:deadline]) {}
  CVPixelBufferRef next = latest;
  latest = NULL;
  int32_t result = ended ? -2 : invalidate ? 2 : next ? 1 : 0;
  invalidate = NO;
  if (info) *info = latestFrame;
  [self.condition unlock];
  if (result != 1) {
    if (next) CVPixelBufferRelease(next);
    next = NULL;
  }
  *image = next;
  return result;
}

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sample ofType:(SCStreamOutputType)type {
  if (type != SCStreamOutputTypeScreen || !CMSampleBufferIsValid(sample)) return;
  NSArray *attachments = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sample, false);
  NSDictionary *info = attachments.firstObject;
  NSNumber *status = info[SCStreamFrameInfoStatus];
  if (!status || status.integerValue == SCFrameStatusIdle) return;
  CVPixelBufferRef image = CMSampleBufferGetImageBuffer(sample);
  if (status.integerValue != SCFrameStatusComplete || !image) {
    [self.condition lock];
    invalidate = YES;
    if (latest) { CVPixelBufferRelease(latest); latest = NULL; }
    [self.condition signal]; [self.condition unlock];
    return;
  }
  // Render the chosen source at its backing resolution after a mode change.
  // A window's contentScale changes when SCK scales it into the configured output.
  size_t w = sourceWidth, h = sourceHeight;
  if (displayID) {
    const NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (now >= nextModeCheck) {
      nextModeCheck = now + 0.5;
      CGDisplayModeRef mode = CGDisplayCopyDisplayMode(displayID);
      if (mode) { w = CGDisplayModeGetPixelWidth(mode); h = CGDisplayModeGetPixelHeight(mode); CGDisplayModeRelease(mode); }
    }
  } else {
    CGRect content;
    CFDictionaryRef rect = (__bridge CFDictionaryRef)info[SCStreamFrameInfoContentRect];
    CGFloat scale = [info[SCStreamFrameInfoScaleFactor] doubleValue];
    CGFloat contentScale = [info[SCStreamFrameInfoContentScale] doubleValue];
    if (rect && scale > 0 && contentScale > 0 && CGRectMakeWithDictionaryRepresentation(rect, &content)) {
      w = lround(content.size.width * scale / contentScale);
      h = lround(content.size.height * scale / contentScale);
    }
  }
  if (validSize(w, h)) {
    sourceWidth = w; sourceHeight = h;
    if ([self updateSize:stream] && nativePixels) return;
  }
  size_t width = CVPixelBufferGetWidth(image), height = CVPixelBufferGetHeight(image);
  if (nativePixels &&
      (width != self.config.width || height != self.config.height ||
       CVPixelBufferGetPixelFormatType(image) != self.config.pixelFormat ||
       CVPixelBufferGetPlaneCount(image) != 2 ||
       !CVPixelBufferGetIOSurface(image))) return;
  NexDeskMacDesktopFrame frame = {0};
  if (nativePixels) {
    CGRect region = displayID ? CGDisplayBounds(displayID) : bounds;
    frame = (NexDeskMacDesktopFrame){NULL, (uint32_t)width, (uint32_t)height,
      (uint32_t)sourceWidth, (uint32_t)sourceHeight, (int32_t)region.origin.x, (int32_t)region.origin.y};
  }
  [self.condition lock];
  if (latest) CVPixelBufferRelease(latest);
  latest = CVPixelBufferRetain(image); invalidate = NO;
  latestFrame = frame;
  [self.condition signal]; [self.condition unlock];
}
@end

static SCShareableContent *shareableContent(BOOL onScreenOnly) API_AVAILABLE(macos(12.3));
static SCShareableContent *shareableContent(BOOL onScreenOnly) {
  dispatch_semaphore_t ready = dispatch_semaphore_create(0);
  __block SCShareableContent *content;
  [SCShareableContent getShareableContentExcludingDesktopWindows:NO onScreenWindowsOnly:onScreenOnly completionHandler:^(SCShareableContent *result, NSError *error) {
    content = result; dispatch_semaphore_signal(ready);
  }];
  if (dispatch_semaphore_wait(ready, dispatch_time(DISPATCH_TIME_NOW, 2*NSEC_PER_SEC))) return nil;
  return content;
}

static void *openStream(uint32_t kind, uint64_t id, BOOL cursor, OSType format,
                        size_t maxWidth, size_t maxHeight) API_AVAILABLE(macos(12.3));
static void *openStream(uint32_t kind, uint64_t id, BOOL cursor, OSType format,
                        size_t maxWidth, size_t maxHeight) {
  if (id > UINT32_MAX || kind > 1) return NULL;
  // A background Agent need not have any visible windows before opt-in.
  BOOL excludeAgent = kind == 0 && atomic_load(&preferFiltered);
  SCShareableContent *content = shareableContent(!excludeAgent);
  if (!content) return NULL;
  SCContentFilter *filter = nil;
  NexDeskStreamOutput *output = [NexDeskStreamOutput new];
  output.condition = [NSCondition new];
  output.queue = dispatch_queue_create("nexdesk.capture.frames",
      dispatch_queue_attr_make_with_autorelease_frequency(DISPATCH_QUEUE_SERIAL,
                                                          DISPATCH_AUTORELEASE_FREQUENCY_WORK_ITEM));
  size_t w = 0, h = 0;
  if (kind == 0) {
    for (SCDisplay *display in content.displays) if (display.displayID == id) {
      // NSWindowSharingNone alone is insufficient with ScreenCaptureKit.
      // Exclude the Agent's own UI (including future notices) at stream creation.
      if (excludeAgent) {
        for (SCRunningApplication *application in content.applications) {
          if (application.processID == NSProcessInfo.processInfo.processIdentifier) {
            filter = [[SCContentFilter alloc] initWithDisplay:display
                excludingApplications:@[application] exceptingWindows:@[]];
            output->filtered = filter != nil;
            break;
          }
        }
      }
      if (!filter) filter = [[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[]];
      output->displayID = display.displayID; output->bounds = display.frame;
      CGDisplayModeRef mode = CGDisplayCopyDisplayMode(display.displayID);
      if (mode) { w = CGDisplayModeGetPixelWidth(mode); h = CGDisplayModeGetPixelHeight(mode); CGDisplayModeRelease(mode); }
      break;
    }
  } else {
    for (SCWindow *window in content.windows) if (window.windowID == id) {
      filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:window];
      output->bounds = window.frame;
      CGFloat scale = 1;
      if (@available(macOS 14.0, *)) scale = filter.pointPixelScale;
      w = lround(window.frame.size.width * scale); h = lround(window.frame.size.height * scale);
      break;
    }
  }
  if (!filter || !validSize(w,h)) return NULL;
  output->nativePixels = format != kCVPixelFormatType_32BGRA;
  output->sourceWidth = w; output->sourceHeight = h;
  output->maxWidth = maxWidth; output->maxHeight = maxHeight;
  if (output->nativePixels) fitNative(&w, &h, maxWidth, maxHeight);
  SCStreamConfiguration *config = [SCStreamConfiguration new];
  config.width = w; config.height = h; config.pixelFormat = format;
  config.showsCursor = cursor; config.queueDepth = 3;
  config.minimumFrameInterval = CMTimeMake(1, 60);
  config.colorSpaceName = kCGColorSpaceSRGB;
  if (output->nativePixels) {
    config.colorMatrix = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        ? kCGDisplayStreamYCbCrMatrix_ITU_R_709_2 : kCGDisplayStreamYCbCrMatrix_ITU_R_601_4;
  }
  output.filter = filter;
  output.showsCursor = cursor;
  output.config = config;
  SCStream *stream = [[SCStream alloc] initWithFilter:filter configuration:config delegate:output];
  if (![stream addStreamOutput:output type:SCStreamOutputTypeScreen sampleHandlerQueue:output.queue error:NULL]) return NULL;
  dispatch_semaphore_t ready = dispatch_semaphore_create(0);
  __block NSError *startError;
  [stream startCaptureWithCompletionHandler:^(NSError *error) { startError = error; dispatch_semaphore_signal(ready); }];
  if (dispatch_semaphore_wait(ready, dispatch_time(DISPATCH_TIME_NOW, 2*NSEC_PER_SEC)) || startError) {
    [stream stopCaptureWithCompletionHandler:nil];
    [stream removeStreamOutput:output type:SCStreamOutputTypeScreen error:NULL];
    return NULL;
  }
  output.stream = stream;
  atomic_fetch_add(&streams, 1);
  if (output->filtered) atomic_fetch_add(&filteredStreams, 1);
  return (__bridge_retained void *)output;
}

void *nexdesk_capture_open(uint32_t kind, uint64_t id, uint32_t cursor) {
  @autoreleasepool {
    @try {
      if (@available(macOS 12.3, *))
        return openStream(kind, id, cursor != 0, kCVPixelFormatType_32BGRA, 0, 0);
    }
    @catch (NSException *exception) { return NULL; }
  }
  return NULL;
}
int32_t nexdesk_capture_wait(void *handle, uint32_t timeout, NexDeskDesktopFrame *frame) {
  if (!handle || !frame) return 0;
  @autoreleasepool {
    if (@available(macOS 12.3, *)) {
      NexDeskStreamOutput *s = (__bridge NexDeskStreamOutput *)handle;
      CVPixelBufferRef next = NULL;
      int32_t result = [s takeImage:&next timeout:timeout info:NULL];
      if (result != 1) return result;
      if (s->mapped) { CVPixelBufferUnlockBaseAddress(s->mapped,kCVPixelBufferLock_ReadOnly); CVPixelBufferRelease(s->mapped); s->mapped = NULL; }
      if (CVPixelBufferGetPixelFormatType(next) != kCVPixelFormatType_32BGRA ||
          CVPixelBufferLockBaseAddress(next, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) {
        CVPixelBufferRelease(next); return -1;
      }
      s->mapped = next;
      CGRect bounds = s->displayID ? CGDisplayBounds(s->displayID) : s->bounds;
      *frame = (NexDeskDesktopFrame){CVPixelBufferGetBaseAddress(next), (uint32_t)CVPixelBufferGetWidth(next),
        (uint32_t)CVPixelBufferGetHeight(next), (uint32_t)CVPixelBufferGetBytesPerRow(next),
        (int32_t)bounds.origin.x, (int32_t)bounds.origin.y, NEXDESK_CAPTURE_SCK};
      return 1;
    }
  }
  return -1;
}

int32_t nexdesk_macos_capture_available(void) {
  if (@available(macOS 12.3, *)) return 1;
  return 0;
}

void *nexdesk_macos_capture_open(uint32_t kind, uint64_t id, uint32_t cursor,
    uint32_t full_range, uint32_t max_width, uint32_t max_height) {
  @autoreleasepool {
    @try {
      if (@available(macOS 12.3, *)) {
        OSType format = full_range ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                                   : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
        return openStream(kind, id, cursor != 0, format, max_width, max_height);
      }
    } @catch (NSException *exception) { return NULL; }
  }
  return NULL;
}

// The worker holds the only long-lived strong reference. Cancelling or timing
// out drops it, so a late system callback cannot touch the stream or Rust.
@interface NexDeskSnapshot : NSObject
@property(atomic, strong) NSData *pixels;
@end
@implementation NexDeskSnapshot
@end

static NSData *snapshotBGRA(CGImageRef image, size_t w, size_t h) {
  if (CGImageGetWidth(image) != w || CGImageGetHeight(image) != h) return nil;
  NSMutableData *pixels = [NSMutableData dataWithLength:w*h*4];
  if (!pixels) return nil;
  CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  if (!space) return nil;
  CGContextRef context = CGBitmapContextCreate(pixels.mutableBytes, w, h, 8, w*4, space,
      kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
  CGColorSpaceRelease(space);
  if (!context) return nil;
  CGContextSetBlendMode(context, kCGBlendModeCopy);
  CGContextDrawImage(context, CGRectMake(0, 0, w, h), image);
  CGContextRelease(context);
  return pixels;
}

void *nexdesk_macos_snapshot_begin(void *handle, uint32_t w, uint32_t h) {
  if (!handle || !validSize(w, h)) return NULL;
  @autoreleasepool {
    if (@available(macOS 14.0, *)) {
      NexDeskStreamOutput *s = (__bridge NexDeskStreamOutput *)handle;
      SCStreamConfiguration *config = [SCStreamConfiguration new];
      config.width = w; config.height = h;
      config.pixelFormat = kCVPixelFormatType_32BGRA;
      config.colorSpaceName = kCGColorSpaceSRGB;
      config.showsCursor = s.showsCursor;
      NexDeskSnapshot *request = [NexDeskSnapshot new];
      __weak NexDeskSnapshot *weak = request;
      @try {
        // Reuse the exact privacy exclusions and display/window selection.
        [SCScreenshotManager captureImageWithFilter:s.filter configuration:config
            completionHandler:^(CGImageRef image, NSError *error) {
          if (!weak) return;
          if (!image || error) { weak.pixels = [NSData data]; return; }
          CGImageRef retained = CGImageRetain(image);
          dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @autoreleasepool {
              @try {
                if (weak) {
                  NSData *result = snapshotBGRA(retained, w, h);
                  weak.pixels = result ?: [NSData data];
                }
              } @catch (NSException *exception) {
                weak.pixels = [NSData data];
              } @finally {
                CGImageRelease(retained);
              }
            }
          });
        }];
      } @catch (NSException *exception) { return NULL; }
      return (__bridge_retained void *)request;
    }
  }
  return NULL;
}

// Published data is immutable and borrowed until the worker releases the ticket.
int32_t nexdesk_macos_snapshot_poll(void *ticket, const uint8_t **bytes, size_t length) {
  @autoreleasepool {
    NexDeskSnapshot *request = (__bridge NexDeskSnapshot *)ticket;
    NSData *pixels = request.pixels;
    if (!pixels) return 0;
    if (pixels.length != length) return -1;
    *bytes = pixels.bytes;
    return 1;
  }
}

void nexdesk_macos_snapshot_close(void *ticket) {
  if (ticket) CFRelease(ticket);
}

int32_t nexdesk_macos_low_power(void) {
  @autoreleasepool {
    if (@available(macOS 12.0, *)) return [NSProcessInfo.processInfo isLowPowerModeEnabled];
    return 0;
  }
}

void nexdesk_macos_capture_rate(void *handle, uint32_t fps) {
  if (!handle || !fps) return;
  if (@available(macOS 12.3, *)) {
    NexDeskStreamOutput *s = (__bridge NexDeskStreamOutput *)handle;
    dispatch_sync(s.queue, ^{
      if (!s.stream) return;
      s.config.minimumFrameInterval = CMTimeMake(1, fps);
      [s.stream updateConfiguration:s.config completionHandler:nil];
    });
  }
}

void nexdesk_macos_capture_limit(void *handle, uint32_t max_width, uint32_t max_height) {
  if (!handle) return;
  if (@available(macOS 12.3, *)) {
    NexDeskStreamOutput *s = (__bridge NexDeskStreamOutput *)handle;
    dispatch_sync(s.queue, ^{
      if (!s.stream) return;
      s->maxWidth = max_width; s->maxHeight = max_height;
      [s updateSize:s.stream];
    });
  }
}

int32_t nexdesk_macos_capture_wait(void *handle, uint32_t timeout, NexDeskMacDesktopFrame *frame) {
  if (!handle || !frame) return 0;
  @autoreleasepool {
    if (@available(macOS 12.3, *)) {
      NexDeskStreamOutput *s = (__bridge NexDeskStreamOutput *)handle;
      CVPixelBufferRef image = NULL;
      int32_t result = [s takeImage:&image timeout:timeout info:frame];
      frame->pixel_buffer = image;
      return result;
    }
  }
  return -1;
}

int32_t nexdesk_macos_capture_sources(uint32_t kind, NexDeskMacCaptureSource callback, void *context) {
  @autoreleasepool {
    @try {
      if (@available(macOS 12.3, *)) {
        SCShareableContent *content = shareableContent(YES);
        if (!content || !callback || kind > 1) return 0;
        if (!kind) {
          for (SCDisplay *display in content.displays) callback(context, display.displayID, NULL);
        } else {
          for (SCWindow *window in content.windows) callback(context, window.windowID, window.title.UTF8String);
        }
        return 1;
      }
    } @catch (NSException *exception) { return 0; }
  }
  return 0;
}

void nexdesk_capture_close(void *handle) {
  if (!handle) return;
  @autoreleasepool {
    if (@available(macOS 12.3, *)) {
      NexDeskStreamOutput *output = (__bridge_transfer NexDeskStreamOutput *)handle;
      __block SCStream *stream;
      dispatch_sync(output.queue, ^{
        stream = output.stream;
        output.stream = nil;
      });
      if (output->filtered) atomic_fetch_sub(&filteredStreams, 1);
      atomic_fetch_sub(&streams, 1);
      // Detach outside the callback queue: ScreenCaptureKit can wait for it.
      [stream removeStreamOutput:output type:SCStreamOutputTypeScreen error:NULL];
      [stream stopCaptureWithCompletionHandler:nil];
    }
  }
}
