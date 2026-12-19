#ifndef NEXDESK_EVENT_CAPTURE_H_
#define NEXDESK_EVENT_CAPTURE_H_
#include <stdint.h>
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif
// This process-local preference affects only new capture streams.
void nexdesk_prefer_private_capture(int32_t enabled);
enum NexDeskCaptureBackend {
  NEXDESK_CAPTURE_DXGI = 1,
  NEXDESK_CAPTURE_WGC = 2,
  NEXDESK_CAPTURE_SCK = 3,
};
typedef struct {
  const uint8_t *pixels;
  uint32_t width, height, stride;
  int32_t left, top;
  uint32_t backend;
} NexDeskDesktopFrame;
// All calls for a handle occur on its owning capture worker. kind 0 = monitor,
// 1 = window. Only the expressly selected native source may be opened.
void *nexdesk_capture_open(uint32_t kind, uint64_t id, uint32_t cursor);
// 1 = newest frame, 0 = deadline, -1 = use SDK fallback, -2 = source ended.
// 2 invalidates the previous image (geometry changed). A timeout preserves it.
// BGRA is borrowed until the next nonzero result or close on the same worker.
int32_t nexdesk_capture_wait(void *capture, uint32_t timeout_ms, NexDeskDesktopFrame *frame);
void nexdesk_capture_close(void *capture);
#ifdef __APPLE__
int32_t nexdesk_private_capture_ready(void);
typedef struct {
  void *pixel_buffer;  // Owned CVPixelBufferRef, released by the caller.
  uint32_t width, height;
  uint32_t source_width, source_height;
  int32_t left, top;
} NexDeskMacDesktopFrame;
int32_t nexdesk_macos_capture_available(void);
void *nexdesk_macos_capture_open(uint32_t kind, uint64_t id, uint32_t cursor,
    uint32_t full_range, uint32_t max_width, uint32_t max_height);
// Limits are the landscape bounds; both zero request the native size within
// NMP limits. Updates and waits run only on the capture owner.
int32_t nexdesk_macos_low_power(void);
void nexdesk_macos_capture_rate(void *capture, uint32_t fps);
// The owner polls off the main thread. A successful poll borrows immutable
// BGRA bytes until close. Closing a pending snapshot cancels publication.
void *nexdesk_macos_snapshot_begin(void *capture, uint32_t width, uint32_t height);
int32_t nexdesk_macos_snapshot_poll(void *ticket, const uint8_t **bytes, size_t length);
void nexdesk_macos_snapshot_close(void *ticket);
void nexdesk_macos_capture_limit(void *capture, uint32_t max_width, uint32_t max_height);
int32_t nexdesk_macos_capture_wait(void *capture, uint32_t timeout_ms, NexDeskMacDesktopFrame *frame);
typedef void (*NexDeskMacCaptureSource)(void *context, uint32_t id, const char *name);
int32_t nexdesk_macos_capture_sources(uint32_t kind, NexDeskMacCaptureSource source, void *context);
#endif
#ifdef _WIN32
// GPU wait returns geometry only. Convert leases an NV12 surface, while
// Snapshot borrows BGRA until unmap. Use Capture close for both kinds.
void *nexdesk_gpu_capture_open(uint32_t kind, uint64_t id, uint32_t cursor);
int32_t nexdesk_gpu_capture_convert(void *capture, uint32_t width, uint32_t height,
    uint32_t coded_width, uint32_t coded_height, void **frame);
int32_t nexdesk_gpu_capture_convert_with_color(void *capture, uint32_t width, uint32_t height,
    uint32_t coded_width, uint32_t coded_height, uint32_t preferred_color, void **frame);
int32_t nexdesk_gpu_capture_convert_444(void *capture, uint32_t width, uint32_t height,
    uint32_t coded_width, uint32_t coded_height, void **frame);
int32_t nexdesk_gpu_capture_snapshot(void *capture, NexDeskDesktopFrame *frame);
void nexdesk_gpu_capture_unmap(void *capture);
#endif
#ifdef __cplusplus
}
#endif
#endif
