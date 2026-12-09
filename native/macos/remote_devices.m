#import <AVFoundation/AVFoundation.h>
#import <CoreAudio/CoreAudio.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <stdbool.h>
#include <stdint.h>

static NSString *defaultAudioName(AudioObjectPropertySelector selector) {
  AudioObjectPropertyAddress query = {
    selector, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
  };
  AudioDeviceID device = kAudioObjectUnknown;
  UInt32 size = sizeof(device);
  if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &query, 0, NULL,
                                 &size, &device) != noErr ||
      device == kAudioObjectUnknown) return nil;

  query.mSelector = kAudioObjectPropertyName;
  CFStringRef name = NULL;
  size = sizeof(name);
  if (AudioObjectGetPropertyData(device, &query, 0, NULL, &size, &name) != noErr)
    return nil;
  return CFBridgingRelease(name);
}

bool nexdesk_av_device_name(uint32_t kind, char *out, size_t capacity) {
  if (!out || capacity == 0) return false;
  @autoreleasepool {
    NSString *name = nil;
    switch (kind) {
      case 0: name = defaultAudioName(kAudioHardwarePropertyDefaultOutputDevice); break;
      case 1: name = defaultAudioName(kAudioHardwarePropertyDefaultInputDevice); break;
      case 2: name = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo].localizedName; break;
    }
    return [name getCString:out maxLength:capacity encoding:NSUTF8StringEncoding];
  }
}

bool nexdesk_lock_with_login_framework(void) {
  static dispatch_once_t once;
  static void (*lock)(void);
  dispatch_once(&once, ^{
    // Keep the private framework loaded for the lifetime of the cached symbol.
    void *library = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/A/login",
                          RTLD_LAZY | RTLD_LOCAL);
    if (library) lock = (void (*)(void))dlsym(library, "SACLockScreenImmediate");
  });
  if (!lock) return false;
  lock();
  return true;
}
