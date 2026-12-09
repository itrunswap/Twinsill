#import <Metal/Metal.h>
#include <stdbool.h>

bool nexdesk_metal_gpu_name(char *out, size_t capacity) {
  @autoreleasepool {
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    return device && [device.name getCString:out maxLength:capacity encoding:NSUTF8StringEncoding];
  }
}
