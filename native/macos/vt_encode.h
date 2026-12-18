#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct NexDeskVTEncoder NexDeskVTEncoder;

typedef struct {
    size_t length;
    bool key_frame;
} NexDeskVTAccessUnit;

enum {
    ND_VT_ENCODE_OK = 0,
    ND_VT_ENCODE_DROPPED = 1,
    ND_VT_ENCODE_FAILED = -1,
};

// All calls on an encoder run on its owning worker. Codec 1 is H.264 High;
// codec 2 is HEVC Main. A failed hardware session is retried in software.
bool nexdesk_vt_encode_hardware(const NexDeskVTEncoder *encoder);
bool nexdesk_vt_encode_probe(uint32_t codec);
NexDeskVTEncoder *nexdesk_vt_encode_open(uint32_t codec, uint32_t width, uint32_t height,
                                        uint32_t fps, bool full_range, uint32_t mean_bps,
                                        uint32_t peak_bps);
bool nexdesk_vt_encode_rate(NexDeskVTEncoder *encoder, uint32_t mean_bps, uint32_t peak_bps);

// The input is a borrowed IOSurface-backed NV12 CVPixelBufferRef. VideoToolbox
// retains it until consumption. Only the compressed Annex-B bytes are copied
// to the caller's output storage. Each successful call returns one access unit.
int32_t nexdesk_vt_encode_push(NexDeskVTEncoder *encoder, void *input, int64_t timestamp_us,
                              bool force_key_frame, uint8_t *bytes, size_t capacity,
                              NexDeskVTAccessUnit *output);
void nexdesk_vt_encode_close(NexDeskVTEncoder *encoder);

// Synthetic capture source used by the existing pattern mode and codec tests.
// The returned CoreVideo buffer owns one reference.
void *nexdesk_vt_encode_pattern(uint32_t width, uint32_t height, bool full_range, uint32_t frame);
