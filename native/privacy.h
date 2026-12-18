#ifndef NEXDESK_PRIVACY_H_
#define NEXDESK_PRIVACY_H_
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// One notice per Agent. Each platform dispatches work to its UI thread.
// Show returns 1 on success, 2 for an existing owner, 0 on failure.
int32_t nexdesk_privacy_supported(void);
int32_t nexdesk_privacy_show(void);
void nexdesk_privacy_hide(void);
int32_t nexdesk_privacy_visible(void);

// Audio helper only. An endpoint is owned by its opening thread and must
// be closed exactly once there. Read returns -1 on failure, otherwise 0/1.
void *nexdesk_audio_endpoint(void);
int32_t nexdesk_audio_read(void *device);
int32_t nexdesk_audio_set(void *device, int32_t mute);
int32_t nexdesk_audio_current(void *device);
void nexdesk_audio_close(void *device);

#ifdef __cplusplus
}
#endif
#endif
