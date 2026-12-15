#import <AppKit/AppKit.h>
#import <ImageIO/ImageIO.h>

int nexdesk_os_clipboard_format(void) {
  @autoreleasepool {
    @try {
      NSPasteboard *board = NSPasteboard.generalPasteboard;
      if (!board) return -1;
      NSArray *types = board.types;
      if ([types containsObject:NSPasteboardTypeFileURL]) return 3;
      if ([types containsObject:NSPasteboardTypePNG] ||
          [types containsObject:NSPasteboardTypeTIFF]) return 2;
      return [types containsObject:NSPasteboardTypeString] ? 1 : 4;
    } @catch (NSException *exception) {
      return -1;
    }
  }
}

// Query dimensions from the container before requesting any raster data.
static NSData *convertImage(NSData *data, NSString *from, NSString *to, uint64_t limit) {
  if (!data.length) return nil;
  CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
  if (!source) return nil;
  CGImageRef image = NULL;
  CGImageDestinationRef dest = NULL;
  @try {
    if (CGImageSourceGetCount(source) < 1 ||
        ![from isEqualToString:(__bridge NSString *)CGImageSourceGetType(source)]) return nil;
    NSDictionary *properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(
        source, 0, (__bridge CFDictionaryRef)@{(__bridge NSString *)kCGImageSourceShouldCache: @NO}));
    uint64_t width = [properties[(__bridge NSString *)kCGImagePropertyPixelWidth] unsignedLongLongValue];
    uint64_t height = [properties[(__bridge NSString *)kCGImagePropertyPixelHeight] unsignedLongLongValue];
    if (!width || !height || width > limit / height) return nil;
    image = CGImageSourceCreateImageAtIndex(source, 0, (__bridge CFDictionaryRef)@{
      (__bridge NSString *)kCGImageSourceShouldCacheImmediately: @YES
    });
    if (!image || CGImageSourceGetStatusAtIndex(source, 0) != kCGImageStatusComplete ||
        CGImageGetWidth(image) != width || CGImageGetHeight(image) != height) return nil;
    NSMutableData *result = [NSMutableData data];
    dest = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)result,
                                            (__bridge CFStringRef)to, 1, NULL);
    if (!dest) return nil;
    CGImageDestinationAddImage(dest, image, NULL);
    return CGImageDestinationFinalize(dest) ? result : nil;
  } @finally {
    if (dest) CFRelease(dest);
    if (image) CGImageRelease(image);
    CFRelease(source);
  }
}

size_t nexdesk_os_clipboard_read_png(uint8_t *out, size_t capacity, uint64_t limit) {
  @autoreleasepool {
    @try {
      NSPasteboard *board = NSPasteboard.generalPasteboard;
      NSData *data = [board dataForType:NSPasteboardTypePNG];
      if (!data) {
        NSData *tiff = [board dataForType:NSPasteboardTypeTIFF];
        if (tiff.length > limit * 8 + 1024 * 1024) return capacity + 1;
        data = convertImage(tiff, NSPasteboardTypeTIFF, NSPasteboardTypePNG, limit);
      }
      if (!data.length) return 0;
      if (data.length > capacity) return capacity + 1;
      [data getBytes:out length:data.length];
      return data.length;
    } @catch (NSException *exception) {
      return 0;
    }
  }
}

void *nexdesk_os_clipboard_prepare(const uint8_t *png, size_t length, uint64_t limit) {
  @autoreleasepool {
    @try {
      NSData *data = [NSData dataWithBytes:png length:length];
      NSData *tiff = convertImage(data, NSPasteboardTypePNG, NSPasteboardTypeTIFF, limit);
      if (!tiff.length) return NULL;
      NSPasteboardItem *item = [NSPasteboardItem new];
      if (![item setData:data forType:NSPasteboardTypePNG] ||
          ![item setData:tiff forType:NSPasteboardTypeTIFF]) return NULL;
      return (__bridge_retained void *)item;
    } @catch (NSException *exception) {
      return NULL;
    }
  }
}

int nexdesk_os_clipboard_publish(void *prepared, uint64_t expected) {
  @autoreleasepool {
    @try {
      NSArray *items = @[(__bridge NSPasteboardItem *)prepared];
      NSPasteboard *board = NSPasteboard.generalPasteboard;
      if (!board) return -1;
      if ((uint64_t)board.changeCount != expected) return 0;
      NSInteger generation = [board clearContents];
      if (generation != board.changeCount) return 0;
      return [board writeObjects:items] ? 1 : -1;
    } @catch (NSException *exception) {
      return -1;
    }
  }
}

void nexdesk_os_clipboard_free(void *image) {
  @autoreleasepool {
    (void)CFBridgingRelease(image);
  }
}
