#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#include <stdbool.h>
#include <stdlib.h>

// Type declarations only. No link-time references to private CoreGraphics classes.
@interface NDDisplayDescriptor : NSObject
@property(nonatomic, strong) NSString *name;
@property(nonatomic, strong) id queue;
@property(nonatomic) unsigned int vendorID, productID, serialNum, serialNumber;
@property(nonatomic) unsigned int maxPixelsWide, maxPixelsHigh;
@property(nonatomic) CGSize sizeInMillimeters;
@property(nonatomic) CGPoint whitePoint, redPrimary, greenPrimary, bluePrimary;
@end

@interface NDDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height
                  refreshRate:(double)rate;
@end

@interface NDDisplaySettings : NSObject
@property(nonatomic) unsigned int hiDPI;
@property(nonatomic, strong) NSArray *modes;
@end

@interface NDVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(id)descriptor;
- (BOOL)applySettings:(id)settings;
@property(nonatomic, readonly) CGDirectDisplayID displayID;
@end

bool nexdesk_virtual_available(void) {
    @autoreleasepool {
        if (@available(macOS 14.0, *)) {
            Class screen = NSClassFromString(@"CGVirtualDisplay");
            Class descriptor = NSClassFromString(@"CGVirtualDisplayDescriptor");
            Class settings = NSClassFromString(@"CGVirtualDisplaySettings");
            // Reject incompatible private class layouts at probe time, before
            // allocating a screen. macOS revisions expose either serial setter.
            const SEL required[] = {
                @selector(setName:), @selector(setQueue:), @selector(setVendorID:),
                @selector(setProductID:), @selector(setMaxPixelsWide:),
                @selector(setMaxPixelsHigh:), @selector(setSizeInMillimeters:),
                @selector(setWhitePoint:), @selector(setRedPrimary:),
                @selector(setGreenPrimary:), @selector(setBluePrimary:)
            };
            for (size_t i = 0; i < sizeof(required) / sizeof(required[0]); ++i) {
                if (![descriptor instancesRespondToSelector:required[i]]) return false;
            }
            return [screen instancesRespondToSelector:@selector(initWithDescriptor:)] &&
                   [screen instancesRespondToSelector:@selector(displayID)] &&
                   [screen instancesRespondToSelector:@selector(applySettings:)] &&
                   ([descriptor instancesRespondToSelector:@selector(setSerialNum:)] ||
                    [descriptor instancesRespondToSelector:@selector(setSerialNumber:)]) &&
                   [settings instancesRespondToSelector:@selector(setHiDPI:)] &&
                   [settings instancesRespondToSelector:@selector(setModes:)] &&
                   [NSClassFromString(@"CGVirtualDisplayMode")
                       instancesRespondToSelector:@selector(initWithWidth:height:refreshRate:)];
        }
        return false;
    }
}

void *nexdesk_virtual_create(uint32_t width, uint32_t height, uint32_t fps,
                             bool hidpi, CGDirectDisplayID *outID) {
    @autoreleasepool {
        if (!outID || !nexdesk_virtual_available()) return NULL;
        @try {
            NDDisplayDescriptor *desc = [NSClassFromString(@"CGVirtualDisplayDescriptor") new];
            NDDisplaySettings *settings = [NSClassFromString(@"CGVirtualDisplaySettings") new];
            if (!desc || !settings) return NULL;
            desc.name = @"Twinsill";
            desc.queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
            desc.vendorID = 0x5457;
            desc.productID = 1;
            const uint32_t serial = arc4random() | 1;
            if ([desc respondsToSelector:@selector(setSerialNum:)]) desc.serialNum = serial;
            if ([desc respondsToSelector:@selector(setSerialNumber:)]) desc.serialNumber = serial;
            desc.maxPixelsWide = width;
            desc.maxPixelsHigh = height;
            const unsigned int factor = hidpi ? 2 : 1;
            const double mm = 25.4 / (110 * factor);
            desc.sizeInMillimeters = CGSizeMake(width * mm, height * mm);
            desc.whitePoint = CGPointMake(0.3127, 0.3290);
            desc.redPrimary = CGPointMake(0.64, 0.33);
            desc.greenPrimary = CGPointMake(0.30, 0.60);
            desc.bluePrimary = CGPointMake(0.15, 0.06);
            NDDisplayMode *mode = [(NDDisplayMode *)[NSClassFromString(@"CGVirtualDisplayMode") alloc]
                                    initWithWidth:width / factor height:height / factor refreshRate:fps];
            if (!mode) return NULL;
            settings.hiDPI = hidpi;
            settings.modes = @[mode];
            NDVirtualDisplay *screen = [(NDVirtualDisplay *)[NSClassFromString(@"CGVirtualDisplay") alloc]
                                         initWithDescriptor:desc];
            if (!screen || ![screen applySettings:settings] || !screen.displayID) return NULL;
            *outID = screen.displayID;
            return (__bridge_retained void *)screen;
        } @catch (NSException *exception) {
            return NULL;
        }
    }
}

void nexdesk_virtual_release(void *handle) {
    @autoreleasepool {
        (void)CFBridgingRelease(handle);
    }
}
