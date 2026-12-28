#ifndef NEXDESK_FFI_H
#define NEXDESK_FFI_H

#include <stddef.h>
#include <stdbool.h>
#include <stdint.h>
#if defined(__APPLE__)
#include <TargetConditionals.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

enum NexDeskValidationStatus {
    NEXDESK_VALID = 0,
    NEXDESK_INVALID_DEVICE_ID = 1,
    NEXDESK_INVALID_LAN_ADDRESS = 2,
    NEXDESK_INVALID_LAN_PORT = 3,
    NEXDESK_INVALID_TEXT = 4
};

uint32_t nexdesk_abi_version(void);
uint16_t nexdesk_default_lan_port(void);

/* Local desktop only. A nonzero sequence must match throughout a read.
 * Format: 1 text, 2 PNG, 3 files, 4 other. Read returns byte count (PNG
 * or a JSON array of absolute UTF-8 paths for the LOCAL file picker).
 * Errors: -1 unavailable, -2 changed, -3 too large, -4 invalid.
 * A new writer ticket supersedes any pending write across Flutter engines.
 * Call cancel on loss of focus or completion. PNG writes return 1 on success.
 * Caller owns each buffer for the duration of the call. */
uint64_t nexdesk_clipboard_sequence(void);
int32_t nexdesk_clipboard_format(uint64_t sequence);
int32_t nexdesk_clipboard_read(uint64_t sequence, int32_t format,
                               uint8_t *output, size_t capacity);
uint64_t nexdesk_clipboard_writer(void);
void nexdesk_clipboard_cancel(uint64_t ticket);
int32_t nexdesk_clipboard_write_png(uint64_t sequence, uint64_t ticket,
                                    const uint8_t *data, size_t length);

/* Text is UTF-8, at most 128 bytes, and need not be NUL-terminated.
 * A null pointer is valid with a zero length. Buffers remain owned by the caller.
 */
int32_t nexdesk_validate_device_id(const uint8_t *id, size_t id_len);
int32_t nexdesk_validate_lan_endpoint(const uint8_t *address,
                                    size_t address_len, const uint8_t *port,
                                    size_t port_len);

enum NexDeskPreviewStatus {
    NEXDESK_PREVIEW_CONNECTING = 1,
    NEXDESK_PREVIEW_STREAMING = 2,
    NEXDESK_PREVIEW_STOPPED = 3,
    NEXDESK_PREVIEW_REJECTED = 4,
    NEXDESK_PREVIEW_HOST_CHANGED = 5,
    NEXDESK_PREVIEW_UNREACHABLE = 6,
    NEXDESK_PREVIEW_MEDIA_FAILED = 7,
    NEXDESK_PREVIEW_BUSY = 8
};

struct NexDeskPreviewFrame {
    const uint8_t *pixels;
    uint32_t width;
    uint32_t height;
};

uint64_t nexdesk_m1_connect(const uint8_t *address, size_t address_len,
                           uint16_t port, const uint8_t *code, size_t code_len,
                           const uint8_t *identity, size_t identity_len);
uint32_t nexdesk_m1_status(uint64_t id);
void nexdesk_m1_disconnect(uint64_t id);
/* Alias of disconnect. Both force all references closed and drain all callbacks. */
void nexdesk_m1_stop(uint64_t id);
typedef void (*NexDeskFrameCallback)(uint64_t viewer, void *user_data);
/* Optional since Phase 1. Called on a producer thread, without a frame lock.
 * Post a wakeup; never synchronously unregister, replace or stop this viewer
 * from the callback. NULL unregisters. After replacement, unregister or stop
 * returns, the previous context can be freed. Queued UI work must independently
 * validate its attachment. Check the current sequence once after registration. */
void nexdesk_m1_set_frame_callback(uint64_t viewer, NexDeskFrameCallback callback, void *user_data);
/* Independent of the legacy slot. Returns a nonzero viewer-local token, or 0
 * on failure. Same threading rules as above. Never synchronously release this
 * viewer or drain any of its subscriptions from a frame callback. */
uint64_t nexdesk_m1_subscribe_frames(uint64_t viewer, NexDeskFrameCallback callback, void *user_data);
/* Drains only this token before returning. Zero and unknown tokens are ignored.
 * The caller may then free its context. A subscription does not retain a viewer. */
void nexdesk_m1_unsubscribe_frames(uint64_t viewer, uint64_t token);
uint64_t nexdesk_m1_frame_sequence(uint64_t id);
bool nexdesk_m1_set_sharpness(uint64_t id, uint16_t percent);
uint64_t nexdesk_m1_frame_size(uint64_t id);
uint64_t nexdesk_m1_presented_frames(uint64_t id);
uint64_t nexdesk_m1_texture_wait_us(uint64_t id);
const void *nexdesk_m1_acquire_frame(uint64_t id,
                                     struct NexDeskPreviewFrame *output);
#ifdef _WIN32
enum NexDeskVideoColorSpace {
  NEXDESK_VIDEO_BT601_STUDIO = 0,
  NEXDESK_VIDEO_BT709_FULL = 1,
};
// Windows raster input. Per-plane pointers are immutable until release_frame.
// Layout: RGBA=0, NV12=1, I420=2, I444=3, I422=4.
struct NexDeskRenderFrame {
  const uint8_t *planes[3];
  uint32_t strides[3], width, height, layout, sharpness;
  uint64_t sequence;
};
const void *nexdesk_m1_acquire_render_frame(uint64_t id, struct NexDeskRenderFrame *output);
// Optional color-aware entry point. On success color_space receives the NV12/planar matrix.
const void *nexdesk_m1_acquire_render_frame_v2(uint64_t id, struct NexDeskRenderFrame *output,
                                              uint32_t *color_space);
// Optional Windows native renderer ABI. The opaque ID3D11Texture2D and its
// NV12 array slice are read-only. Keep the returned lease through GPU completion.
// x, y, width and height describe the visible rectangle in the coded texture.
struct NexDeskD3D11RenderFrame {
  void *texture;
  uint32_t subresource, x, y, width, height, sharpness;
  uint64_t sequence;
};
const void *nexdesk_m1_acquire_d3d11_render_frame(uint64_t id, struct NexDeskD3D11RenderFrame *output);
const void *nexdesk_m1_acquire_d3d11_render_frame_v2(uint64_t id, struct NexDeskD3D11RenderFrame *output,
                                                    uint32_t *color_space);
// Native BT.709 full-range Y, U and V textures. Hold the frame lease through the draw fence.
struct NexDeskD3D11PlanarFrame {
  void *planes[3];
  uint32_t width, height, sharpness;
  uint64_t sequence;
};
const void *nexdesk_m1_acquire_d3d11_planar_frame(uint64_t id, struct NexDeskD3D11PlanarFrame *output);
void nexdesk_m1_report_d3d11_render(uint64_t id, const void *frame, uint64_t sequence, uint32_t render_us);
#endif
#ifdef __APPLE__
// A successful call returns both an Arc lease and one retained CVPixelBuffer.
const void *nexdesk_m1_acquire_cv_render_frame(uint64_t id, const void **image, uint64_t *sequence,
                                             int32_t *color, uint32_t *sharpness);
// Same ownership. visible_size packs width in the high 32 bits and height in
// the low 32 bits, from the same lease as image. Ignore the coded right/bottom
// padding when drawing.
const void *nexdesk_m1_acquire_cv_render_frame_v2(uint64_t id, const void **image, uint64_t *sequence,
                                                int32_t *color, uint32_t *sharpness,
                                                uint64_t *visible_size);
#endif
#if defined(_WIN32) || defined(__APPLE__)
void nexdesk_m1_report_gpu_render(uint64_t id, const void *frame, uint64_t sequence, uint32_t render_us);
#endif
/* Each acquisition pins an independent immutable frame lease, even when two
 * handles compare equal. Release each once, after any GPU reads have finished. */
void nexdesk_m1_release_frame(const void *frame);
#if defined(__APPLE__) && TARGET_OS_OSX
/* Write the newest frame into a caller-locked BGRA texture. No pointer is
 * retained. False means no frame, changed dimensions, or invalid storage. */
bool nexdesk_m1_copy_bgra(uint64_t id, uint32_t width, uint32_t height,
                         uint8_t *destination, uint32_t stride, size_t length);
#endif

/* M2 viewer IDs also use the status, disconnect and texture operations above.
 * Routed connection errors include 17 (device offline), 18 (directory unavailable), and 19 (TURN unavailable).
 * Status 20 means the local device authorization key could not be loaded or created.
 * Status 21 means the OS password store is unavailable. Status 22 requires a protocol upgrade.
 * Statuses 23 and 24 mean engine mismatch and WebRTC unavailable respectively.
 * Statuses 56, 57 and 58 identify directory rate limiting, an unready registry
 * and a temporary forwarding or host failure, respectively.
 * Statuses 52 and 53 identify explicit desktop denial and approval timeout.
 * Status 10 remains an ambiguous refusal when the peer provides no reason.
 * Statuses 25–36 identify Native UDP failures. Status 37 means engine settings are unavailable.
 * flags: 1 requests control, 2 remembers the credential, 4 uses a stored credential.
 * Passwords are matched automatically. Bit 32 is a compatibility hint for old hosts only.
 * 64 advertises local cursor rendering. Use only if nexdesk_m2_cursor_port is present.
 * 16 accepts a password-authenticated host on first use when identity storage is available.
 * An existing host identity is always verified. Flag 8 uses device authorization with M3/M4.
 * Choose at most one of 128 (Native UDP only) or 256 (WebRTC only) with M2/M3/M4.
 * Omitting both uses the saved transport engine. Reconnects use the original engine.
 * JSON outputs are UTF-8 and not NUL terminated. Zero means no output.
 */
uint64_t nexdesk_m2_connect(const uint8_t *address, size_t address_len,
                            uint16_t port, const uint8_t *code, size_t code_len,
                            uint32_t flags);
bool nexdesk_m2_trust(uint64_t id);
bool nexdesk_m2_viewers_full(void);
/* A new viewer has one owner. Retain fails after the last release or disconnect.
 * Release returns true only for the last owner, which also drains all callbacks. */
bool nexdesk_m2_retain_viewer(uint64_t id);
bool nexdesk_m2_release_viewer(uint64_t id);
/* Pause/resume video demand for this desktop session without disconnecting. */
bool nexdesk_m2_video_visible(uint64_t id, bool visible);
/* OR of explicit subscription votes and the legacy viewer vote. No votes means
 * visible. Unsubscribe removes the vote. Invalid or retired tokens return false. */
bool nexdesk_m2_subscription_visible(uint64_t id, uint64_t token, bool visible);
bool nexdesk_m2_action(uint64_t id, int32_t kind, uint64_t generation,
                       int32_t x, int32_t y, uint32_t code, bool down,
                       const uint8_t *display, size_t length);
/* Dart_PostCObject VM entry, native port scoped to one surface. NULL unsubscribes. */
bool nexdesk_m2_cursor_port(uint64_t viewer, int64_t port, bool (*post)(int64_t, void *));
/* Set the main Dart port for completed download directories. Pass NULL to unsubscribe. */
bool nexdesk_m3_download_directory_port(int64_t port, bool (*post)(int64_t, void *));
bool nexdesk_m3_download_root_port(int64_t port, bool (*post)(int64_t, void *));
bool nexdesk_m3_transfer_history_port(int64_t port, bool (*post)(int64_t, void *));
/* Zero for a missing viewer. Read before fetching m2/m3 JSON snapshots. */
uint64_t nexdesk_m2_info_revision(uint64_t id);
size_t nexdesk_m2_info(uint64_t id, uint8_t *output, size_t capacity);
/* Transfer history operations on the local store:
 * append_transfer_history (entry), list_transfer_history (before_id, limit),
 * and clear_transfer_history. Pages contain at most 24 entries, newest first. */
size_t nexdesk_m2_local(const uint8_t *request, size_t length,
                        uint8_t *output, size_t capacity);
/* Optional snapshot API. A query executes once and returns an owned result.
 * Null means no snapshot. Read returns the byte count without consuming the
 * result and copies only when the buffer fits. Release each result once. */
typedef struct nexdesk_json_snapshot nexdesk_json_snapshot;
nexdesk_json_snapshot *nexdesk_m2_info_snapshot(uint64_t id);
nexdesk_json_snapshot *nexdesk_m2_local_snapshot(const uint8_t *request, size_t length);
size_t nexdesk_json_read(const nexdesk_json_snapshot *snapshot, uint8_t *output, size_t capacity);
void nexdesk_json_release(nexdesk_json_snapshot *snapshot);

/* M3 uses the M2 control, trust and frame ABI. Request capabilities by bit:
 * 1 system audio, 2 clipboard, 4 file read, 8 file write, 16 display mode,
 * 32 committed text. The host grants a subset after local consent.
 * Set flag 512 on M3 or M4 with only file capabilities for a data-only session.
 * Requests and replies use bounded UTF-8 JSON. Poll removes a returned reply.
 */
uint64_t nexdesk_m3_connect(const uint8_t *address, size_t address_len,
                            uint16_t port, const uint8_t *code, size_t code_len,
                            uint32_t flags, uint32_t capabilities);
uint64_t nexdesk_m3_request(uint64_t id, const uint8_t *request, size_t length);
/* Posts to a Dart native port after publishing the reply. Closed ports are safe. */
uint64_t nexdesk_m3_request_notify(uint64_t id, const uint8_t *request, size_t length,
                                   int64_t port, bool (*post)(int64_t, void *));
size_t nexdesk_m3_poll(uint64_t id, uint64_t request, uint8_t *output, size_t capacity);
/* A required length greater than capacity leaves the reply pending. A null
 * output queries the length. Zero means the reply is unavailable. */
size_t nexdesk_m3_poll_sized(uint64_t id, uint64_t request, uint8_t *output, size_t capacity);
size_t nexdesk_m3_info(uint64_t id, uint8_t *output, size_t capacity);
nexdesk_json_snapshot *nexdesk_m3_info_snapshot(uint64_t id);
/* Low byte holds the volume. The remaining bits hold capabilities + 1,
 * or zero while capabilities are unavailable. */
uint64_t nexdesk_m3_toolbar_state(uint64_t id);

/* ID connection request JSON contains origin, device, code, flags, capabilities,
 * and an optional force_relay boolean that defaults to false.
 */
uint64_t nexdesk_m4_connect(const uint8_t *request, size_t length);
/* Opens a file-only sibling of an authenticated desktop viewer. Returns 0
 * when the source is unavailable or has no file permissions. */
uint64_t nexdesk_m4_connect_files(uint64_t source);
/* Explicit file-manager action only. If the desktop has no file grant,
 * request one on a separate connection subject to the host's approval policy.
 * A partial grant remains partial. Does not modify the desktop grant. */
uint64_t nexdesk_m4_request_files(uint64_t source);

#ifdef __cplusplus
}
#endif

#endif
