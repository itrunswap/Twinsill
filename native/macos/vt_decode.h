#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct NexDeskVTDecoder NexDeskVTDecoder;

typedef struct {
    const uint8_t *bytes;
    size_t length;
} NexDeskVTNal;

typedef struct {
    void *pixel_buffer;  // On success, one owned CVPixelBufferRef.
    int64_t timestamp_us;
} NexDeskVTPicture;

enum {
    ND_VT_OK = 0,
    ND_VT_INVALID = -1,
    ND_VT_NEEDS_KEY_FRAME = -2,
    ND_VT_UNAVAILABLE = -3,
};

// All session functions run on one decode worker. NAL views are borrowed only
// for the call. The caller releases a returned picture with CFRelease.
bool nexdesk_vt_decode_probe(uint32_t codec);
int32_t nexdesk_vt_decode_open(uint32_t codec, uint32_t width, uint32_t height, bool full_range,
                              bool prefer_hardware,
                              const NexDeskVTNal *sets, size_t count, NexDeskVTDecoder **output);
bool nexdesk_vt_decode_hardware(const NexDeskVTDecoder *decoder);
int32_t nexdesk_vt_decode_push(NexDeskVTDecoder *decoder, const NexDeskVTNal *nals, size_t count,
                              int64_t timestamp_us, bool key_frame, NexDeskVTPicture *output);
void nexdesk_vt_decode_close(NexDeskVTDecoder *decoder);
