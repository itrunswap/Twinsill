// Standalone process: a regression that aborts inside a dispatch callback must
// fail this test without bringing down the rest of the test runner.
#import "system_cursor.m"
#include <assert.h>

// No window server, recording permission, or real cursor changes are needed.
// Distinct objects with no bitmap exercise the identity matching path.
static NSCursor *arrow, *hand, *forbidden, *diagonal, *current;
static BOOL throwArrow;
static unsigned arrowReads;

@interface TestCursors : NSObject
@end

@implementation TestCursors
- (NSImage *)image { return nil; }
+ (NSCursor *)currentSystemCursor { return current; }
+ (NSCursor *)arrowCursor {
  ++arrowReads;
  if (throwArrow) [NSException raise:NSInvalidArgumentException format:@"missing arrow"];
  return arrow;
}
+ (NSCursor *)IBeamCursor { return nil; }
+ (NSCursor *)IBeamCursorForVerticalLayout {
  [NSException raise:NSInvalidArgumentException format:@"unavailable cursor"];
  return nil;
}
+ (NSCursor *)pointingHandCursor { return hand; }
+ (NSCursor *)openHandCursor { return nil; }
+ (NSCursor *)closedHandCursor { return nil; }
+ (NSCursor *)crosshairCursor { return nil; }
+ (NSCursor *)resizeUpDownCursor { return nil; }
+ (NSCursor *)resizeDownCursor { return nil; }
+ (NSCursor *)resizeUpCursor { return nil; }
+ (NSCursor *)resizeLeftRightCursor { return nil; }
+ (NSCursor *)resizeLeftCursor { return nil; }
+ (NSCursor *)resizeRightCursor { return nil; }
+ (NSCursor *)operationNotAllowedCursor { return forbidden; }
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 150000
+ (NSCursor *)frameResizeCursorFromPosition:(NSCursorFrameResizePosition)position
                              inDirections:(NSCursorFrameResizeDirections)directions API_AVAILABLE(macos(15.0)) {
  assert(directions == NSCursorFrameResizeDirectionsAll);
  return position == NSCursorFrameResizePositionTopRight ? diagonal : nil;
}
#endif
@end

static void checkCursors(void) {
  // Keep the integer boundary in sync with cursor_macos.rs. These failures
  // must short-circuit before any call to AppKit or Quartz in a headless agent.
  agentAppStatus = CursorNoGUISession;
  assert(nexdesk_system_cursor() == -5);
  agentAppStatus = CursorAppKitUnavailable;
  assert(nexdesk_system_cursor() == -6);
  agentAppStatus = CursorAppKitException;
  assert(nexdesk_system_cursor() == -7);
  agentAppStatus = CursorOK;

  Class source = TestCursors.class;
  hand = (NSCursor *)[TestCursors new];
  forbidden = (NSCursor *)[TestCursors new];
  diagonal = (NSCursor *)[TestCursors new];
  current = hand;

  // v1.0.2 crashed constructing objects[0] even with a valid current cursor.
  assert(shape(source, YES) == -1);
  assert(shape(source, NO) == -1);
  throwArrow = YES;
  assert(shape(source, YES) == -2);
  throwArrow = NO;
  arrow = (NSCursor *)[TestCursors new];

  // A failed open can be retried. Optional holes must not renumber shapes.
  assert(shape(source, NO) == 11);
  assert(shape(source, YES) == 2);
  current = forbidden;
  assert(shape(source, YES) == 10);
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 150000
  if (@available(macOS 15.0, *)) {
    current = diagonal;
    assert(shape(source, YES) == 8);
  }
#endif
  current = nil;
  assert(shape(source, YES) == -3);
  current = arrow;
  assert(shape(source, YES) == 0);
  assert(arrowReads == 4);

  // A different application's cursor can be a distinct bitmap snapshot.
  CursorStatus status;
  CursorTable *table = buildCursorTable(source, &status);
  assert(status == CursorOK);
  assert(table.count >= 3);
  const uint8_t mask[] = { 1, 2, 1, 0, 0 };
  NSData *image = [NSData dataWithBytes:mask length:sizeof(mask)];
  table[2]->pixels = image;
  assert(matchSignature(image, table) == 10);
}

int main(void) {
  @autoreleasepool {
    checkCursors();
  }
  return 0;
}
