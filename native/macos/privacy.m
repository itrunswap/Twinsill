#import "../privacy.h"
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <CoreAudio/CoreAudio.h>
#import <stdatomic.h>
#import <stdbool.h>
#import <stdlib.h>

// AppKit objects and hotkey ownership are confined to the main queue.
static NSMutableArray<NSWindow *> *notices;
static EventHotKeyRef exitKey;
static EventHandlerRef exitHandler;
static id changed;
static atomic_bool visible;

static void dismissNotices(void) {
  if (changed) [NSNotificationCenter.defaultCenter removeObserver:changed];
  changed = nil;
  if (exitKey) UnregisterEventHotKey(exitKey);
  exitKey = NULL;
  if (exitHandler) RemoveEventHandler(exitHandler);
  exitHandler = NULL;
  for (NSWindow *window in notices) [window orderOut:nil];
  notices = nil;
  atomic_store(&visible, false);
}

static OSStatus escapeNotice(EventHandlerCallRef next, EventRef event, void *context) {
  (void)next;
  (void)context;
  EventHotKeyID key;
  if (GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID,
      NULL, sizeof(key), NULL, &key) != noErr || key.signature != 'TwPr' || key.id != 1)
    return eventNotHandledErr;
  dismissNotices();
  return noErr;
}

static BOOL rebuildNotices(void) {
  NSArray<NSScreen *> *screens = NSScreen.screens;
  if (screens.count == 0) return NO;
  NSMutableArray<NSWindow *> *next = [NSMutableArray array];
  for (NSScreen *screen in screens) {
    NSWindow *window = [[NSWindow alloc] initWithContentRect:screen.frame
      styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    if (!window) return NO;
    window.releasedWhenClosed = NO;
    window.opaque = YES;
    window.backgroundColor = NSColor.blackColor;
    window.level = NSScreenSaverWindowLevel;
    window.sharingType = NSWindowSharingNone;
    window.ignoresMouseEvents = YES;
    window.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
        NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorStationary;
    NSTextField *label = [NSTextField labelWithString:@"邻窗 Twinsill 正在远程控制  ·  按 ⌘ + ⌥ + ⌃ + Esc 退出隐私屏"];
    label.textColor = NSColor.whiteColor;
    label.alignment = NSTextAlignmentCenter;
    label.frame = NSMakeRect(0, NSMidY(window.contentView.bounds) - 12,
                             NSWidth(window.contentView.bounds), 24);
    [window.contentView addSubview:label];
    [window setFrame:screen.frame display:YES];
    [next addObject:window];
  }
  for (NSWindow *window in next) {
    [window orderFrontRegardless];
    if (!window.visible) {
      for (NSWindow *created in next) [created orderOut:nil];
      return NO;
    }
  }
  for (NSWindow *window in notices) [window orderOut:nil];
  notices = next;
  return YES;
}

int nexdesk_privacy_supported(void) {
  if (@available(macOS 12.3, *)) return 1;
  return 0;
}

static int showNotices(void) {
  if (notices) return 2;
  EventTypeSpec spec = { kEventClassKeyboard, kEventHotKeyPressed };
  EventHotKeyID key = { 'TwPr', 1 };
  if (InstallApplicationEventHandler(&escapeNotice, 1, &spec, NULL, &exitHandler) != noErr ||
      RegisterEventHotKey(kVK_Escape, cmdKey | optionKey | controlKey, key,
                          GetApplicationEventTarget(), 0, &exitKey) != noErr ||
      !rebuildNotices()) {
    dismissNotices();
    return 0;
  }
  changed = [NSNotificationCenter.defaultCenter
      addObserverForName:NSApplicationDidChangeScreenParametersNotification
      object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        (void)note;
        if (notices && !rebuildNotices()) dismissNotices();
      }];
  atomic_store(&visible, true);
  return 1;
}

int nexdesk_privacy_show(void) {
  if (NSThread.isMainThread) return showNotices();
  // A timed-out request must not put up a notice later if AppKit was busy.
  __block atomic_bool cancelled = false;
  __block int result = 0;
  dispatch_semaphore_t done = dispatch_semaphore_create(0);
  dispatch_async(dispatch_get_main_queue(), ^{
    if (!atomic_load(&cancelled)) result = showNotices();
    dispatch_semaphore_signal(done);
  });
  if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 2*NSEC_PER_SEC))) {
    atomic_store(&cancelled, true);
    dispatch_async(dispatch_get_main_queue(), ^{ if (result == 1) dismissNotices(); });
    return 0;
  }
  return result;
}
int nexdesk_privacy_visible(void) { return atomic_load(&visible); }

void nexdesk_privacy_hide(void) {
  if (NSThread.isMainThread) { dismissNotices(); return; }
  dispatch_semaphore_t done = dispatch_semaphore_create(0);
  dispatch_async(dispatch_get_main_queue(), ^{
    dismissNotices();
    dispatch_semaphore_signal(done);
  });
  dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 2*NSEC_PER_SEC));
}

static const AudioObjectPropertyAddress muteAddress = {
  kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput, kAudioObjectPropertyElementMain
};

static AudioDeviceID outputDevice(void) {
  AudioDeviceID device = kAudioObjectUnknown;
  UInt32 bytes = sizeof(device);
  AudioObjectPropertyAddress address = { kAudioHardwarePropertyDefaultOutputDevice,
    kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
  if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, NULL, &bytes, &device) != noErr)
    return kAudioObjectUnknown;
  return device;
}
void *nexdesk_audio_endpoint(void) {
  AudioDeviceID device = outputDevice();
  Boolean writable = false;
  if (device == kAudioObjectUnknown ||
      AudioObjectIsPropertySettable(device, &muteAddress, &writable) != noErr || !writable) return NULL;
  AudioDeviceID *value = malloc(sizeof(*value));
  if (value) *value = device;
  return value;
}
int nexdesk_audio_current(void *ptr) { return *(AudioDeviceID *)ptr == outputDevice(); }
int nexdesk_audio_read(void *ptr) {
  UInt32 value = 0, size = sizeof(value);
  if (AudioObjectGetPropertyData(*(AudioDeviceID *)ptr, &muteAddress, 0, NULL, &size, &value) != noErr)
    return -1;
  return value != 0;
}
int nexdesk_audio_set(void *ptr, int mute) {
  UInt32 value = mute != 0;
  return AudioObjectSetPropertyData(*(AudioDeviceID *)ptr, &muteAddress, 0, NULL,
                                    sizeof(value), &value) == noErr;
}
void nexdesk_audio_close(void *ptr) { free(ptr); }
