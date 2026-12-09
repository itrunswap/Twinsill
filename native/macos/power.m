#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <stdbool.h>

bool nexdesk_prevent_idle_sleep(IOPMAssertionID *assertion) {
  return IOPMAssertionCreateWithName(
             kIOPMAssertionTypePreventUserIdleSystemSleep,
             kIOPMAssertionLevelOn, CFSTR("Twinsill remote access"), assertion) ==
         kIOReturnSuccess;
}

bool nexdesk_prevent_idle_display_sleep(IOPMAssertionID *assertion) {
  return IOPMAssertionCreateWithName(
             kIOPMAssertionTypePreventUserIdleDisplaySleep,
             kIOPMAssertionLevelOn, CFSTR("Twinsill active remote session"), assertion) ==
         kIOReturnSuccess;
}
