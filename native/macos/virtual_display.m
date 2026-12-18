#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#include <stdbool.h>

// Type declarations only. No link-time references to private CoreGraphics classes.
@interface NDDisplayDescriptor : NSObject
@property(nonatomic, strong) NSString *name;
@property(nonatomic, strong) id queue;
@property(nonatomic) unsigned int vendorID, productID, serialNum;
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
            return [screen instancesRespondToSelector:@selector(initWithDescriptor:)] &&
                   [screen instancesRespondToSelector:@selector(displayID)] &&
                   [screen instancesRespondToSelector:@selector(applySettings:)] &&
                   NSClassFromString(@"CGVirtualDisplayDescriptor") &&
                   NSClassFromString(@"CGVirtualDisplaySettings") &&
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
            desc.serialNum = arc4random() | 1;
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
