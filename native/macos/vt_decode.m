#include "vt_decode.h"

#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>
#include <VideoToolbox/VideoToolbox.h>
#include <stdlib.h>
#include <string.h>

enum {
    ND_VT_LENGTH_BYTES = 4,
    ND_VT_MAX_NALS = 4096,
    ND_VT_MAX_PARAMETER_SETS = 48,
    ND_VT_MAX_PARAMETER_BYTES = 64 * 1024,
    ND_VT_MAX_INPUT = 16 * 1024 * 1024,
    ND_VT_TIMESCALE = 1000000,
};

struct NexDeskVTDecoder {
    VTDecompressionSessionRef session;
    CMVideoFormatDescriptionRef format;
    uint32_t width;
    uint32_t height;
    uint32_t encoded_width;
    uint32_t encoded_height;
    OSType pixel_format;
    bool hardware;
    bool ready;
};

typedef struct {
    CVPixelBufferRef image;
    CMTime timestamp;
    OSStatus status;
} DecodeResult;

static CMVideoCodecType codec_type(uint32_t codec) {
    switch (codec) {
        case 1: return kCMVideoCodecType_H264;
        case 2: return kCMVideoCodecType_HEVC;
        default: return 0;
    }
}

bool nexdesk_vt_decode_probe(uint32_t codec) {
    CMVideoCodecType type = codec_type(codec);
    return type != 0 && VTIsHardwareDecodeSupported(type);
}

static CFDictionaryRef dictionary(const void **keys, const void **values, CFIndex count) {
    return CFDictionaryCreate(NULL, keys, values, count,
                              &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
}

static CFDictionaryRef output_attributes(OSType format) {
    int32_t type = (int32_t)format;
    CFNumberRef pixel_format = CFNumberCreate(NULL, kCFNumberSInt32Type, &type);
    CFDictionaryRef surface = dictionary(NULL, NULL, 0);
    const void *keys[] = {
        kCVPixelBufferPixelFormatTypeKey,
        kCVPixelBufferMetalCompatibilityKey,
        kCVPixelBufferIOSurfacePropertiesKey,
    };
    const void *values[] = {pixel_format, kCFBooleanTrue, surface};
    CFDictionaryRef attributes = pixel_format && surface ? dictionary(keys, values, 3) : NULL;
    if (pixel_format) CFRelease(pixel_format);
    if (surface) CFRelease(surface);
    return attributes;
}

static CMVideoFormatDescriptionRef video_format(CMVideoCodecType type,
                                                const NexDeskVTNal *sets, size_t count) {
    if (!sets || count < 2 || count > ND_VT_MAX_PARAMETER_SETS) return NULL;
    const uint8_t *pointers[ND_VT_MAX_PARAMETER_SETS];
    size_t lengths[ND_VT_MAX_PARAMETER_SETS];
    for (size_t i = 0; i < count; ++i) {
        if (!sets[i].bytes || sets[i].length == 0 || sets[i].length > ND_VT_MAX_PARAMETER_BYTES)
            return NULL;
        pointers[i] = sets[i].bytes;
        lengths[i] = sets[i].length;
    }
    CMVideoFormatDescriptionRef format = NULL;
    OSStatus status = type == kCMVideoCodecType_H264
        ? CMVideoFormatDescriptionCreateFromH264ParameterSets(
            NULL, count, pointers, lengths, ND_VT_LENGTH_BYTES, &format)
        : CMVideoFormatDescriptionCreateFromHEVCParameterSets(
            NULL, count, pointers, lengths, ND_VT_LENGTH_BYTES, NULL, &format);
    if (status == noErr) return format;
    if (format) CFRelease(format);
    return NULL;
}

static void decoded(void *context, void *frame, OSStatus status, VTDecodeInfoFlags flags,
                    CVImageBufferRef image, CMTime timestamp, CMTime duration) {
    (void)context;
    (void)duration;
    DecodeResult *result = frame;
    result->status = status;
    if (!status && image && !(flags & kVTDecodeInfo_FrameDropped) && !result->image) {
        result->timestamp = timestamp;
        result->image = CVPixelBufferRetain(image);
    }
}

static bool start_session(NexDeskVTDecoder *decoder, CFDictionaryRef attributes, bool hardware) {
    const void *keys[] = {hardware ? kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder
                                  : kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder};
    const void *values[] = {hardware ? kCFBooleanTrue : kCFBooleanFalse};
    CFDictionaryRef specification = dictionary(keys, values, 1);
    if (!specification) return false;
    VTDecompressionOutputCallbackRecord callback = {decoded, NULL};
    VTDecompressionSessionRef session = NULL;
    OSStatus status = VTDecompressionSessionCreate(NULL, decoder->format, specification,
        attributes, &callback, &session);
    CFRelease(specification);
    if (status != noErr || !session) {
        if (session) {
            VTDecompressionSessionInvalidate(session);
            CFRelease(session);
        }
        return false;
    }
    decoder->session = session;
    decoder->hardware = hardware;
    return true;
}

int32_t nexdesk_vt_decode_open(uint32_t codec, uint32_t width, uint32_t height, bool full_range,
                              bool prefer_hardware,
                              const NexDeskVTNal *sets, size_t count, NexDeskVTDecoder **output) {
    if (!output) return ND_VT_INVALID;
    *output = NULL;
    CMVideoCodecType type = codec_type(codec);
    if (!type || width < 2 || height < 2 || width > 4096 || height > 4096 ||
        ((width | height) & 1) || width * height > 4096u * 2304u)
        return ND_VT_INVALID;

    CMVideoFormatDescriptionRef format = video_format(type, sets, count);
    if (!format) return ND_VT_INVALID;
    CMVideoDimensions size = CMVideoFormatDescriptionGetDimensions(format);
    CGRect aperture = CMVideoFormatDescriptionGetCleanAperture(format, true);
    // H.264 macroblocks and HEVC coding units can extend below or to the
    // right of the sender's frame. Accept bounded top-left clean apertures;
    // renderers crop that padding without asking VideoToolbox to rescale.
    bool exact = size.width == (int32_t)width && size.height == (int32_t)height;
    bool padded = size.width >= (int32_t)width && size.width <= (int32_t)width + 63 &&
                  size.height >= (int32_t)height && size.height <= (int32_t)height + 63 &&
                  aperture.origin.x == 0 && aperture.origin.y == 0 &&
                  aperture.size.width == width && aperture.size.height == height;
    if (!exact && !padded) {
        CFRelease(format);
        return ND_VT_INVALID;
    }

    NexDeskVTDecoder *decoder = calloc(1, sizeof(*decoder));
    if (!decoder) {
        CFRelease(format);
        return ND_VT_UNAVAILABLE;
    }
    decoder->format = format;
    decoder->width = width;
    decoder->height = height;
    decoder->encoded_width = (uint32_t)size.width;
    decoder->encoded_height = (uint32_t)size.height;
    decoder->pixel_format = full_range ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                                       : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    CFDictionaryRef attributes = output_attributes(decoder->pixel_format);
    bool started = attributes &&
        ((prefer_hardware && start_session(decoder, attributes, true)) ||
         start_session(decoder, attributes, false));
    if (attributes) CFRelease(attributes);
    if (!started) {
        nexdesk_vt_decode_close(decoder);
        return ND_VT_UNAVAILABLE;
    }
    // RealTime is a best-effort latency hint for both decoder paths.
    VTSessionSetProperty(decoder->session, kVTDecompressionPropertyKey_RealTime, kCFBooleanTrue);
    *output = decoder;
    return ND_VT_OK;
}

bool nexdesk_vt_decode_hardware(const NexDeskVTDecoder *decoder) {
    return decoder && decoder->hardware;
}

static size_t sample_length(const NexDeskVTNal *nals, size_t count) {
    if (!nals || !count || count > ND_VT_MAX_NALS) return 0;
    size_t bytes = 0;
    for (size_t i = 0; i < count; ++i) {
        if (!nals[i].bytes || nals[i].length == 0 ||
            ND_VT_MAX_INPUT - bytes < ND_VT_LENGTH_BYTES ||
            nals[i].length > ND_VT_MAX_INPUT - bytes - ND_VT_LENGTH_BYTES)
            return 0;
        bytes += nals[i].length + ND_VT_LENGTH_BYTES;
    }
    return bytes;
}

static CMSampleBufferRef make_sample(CMVideoFormatDescriptionRef format, const NexDeskVTNal *nals,
                                     size_t count, size_t bytes, int64_t timestamp_us,
                                     bool key_frame) {
    CMBlockBufferRef block = NULL;
    OSStatus status = CMBlockBufferCreateWithMemoryBlock(
        NULL, NULL, bytes, kCFAllocatorDefault, NULL, 0, bytes,
        kCMBlockBufferAssureMemoryNowFlag, &block);
    if (status != noErr || !block) {
        if (block) CFRelease(block);
        return NULL;
    }
    char *data = NULL;
    size_t contiguous = 0;
    if (CMBlockBufferGetDataPointer(block, 0, &contiguous, NULL, &data) != noErr ||
        !data || contiguous < bytes) {
        CFRelease(block);
        return NULL;
    }
    uint8_t *cursor = (uint8_t *)data;
    for (size_t i = 0; i < count; ++i) {
        uint32_t length = (uint32_t)nals[i].length;
        cursor[0] = (uint8_t)(length >> 24);
        cursor[1] = (uint8_t)(length >> 16);
        cursor[2] = (uint8_t)(length >> 8);
        cursor[3] = (uint8_t)length;
        memcpy(cursor + ND_VT_LENGTH_BYTES, nals[i].bytes, length);
        cursor += ND_VT_LENGTH_BYTES + length;
    }

    CMSampleTimingInfo timing = {kCMTimeInvalid, CMTimeMake(timestamp_us, ND_VT_TIMESCALE),
                                 kCMTimeInvalid};
    CMSampleBufferRef sample = NULL;
    status = CMSampleBufferCreateReady(NULL, block, format, 1, 1, &timing, 1, &bytes, &sample);
    CFRelease(block);
    if (status != noErr || !sample) {
        if (sample) CFRelease(sample);
        return NULL;
    }
    if (!key_frame) {
        CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sample, true);
        if (attachments && CFArrayGetCount(attachments)) {
            CFMutableDictionaryRef flags = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
            CFDictionarySetValue(flags, kCMSampleAttachmentKey_NotSync, kCFBooleanTrue);
        }
    }
    return sample;
}

int32_t nexdesk_vt_decode_push(NexDeskVTDecoder *decoder, const NexDeskVTNal *nals, size_t count,
                              int64_t timestamp_us, bool key_frame, NexDeskVTPicture *output) {
    if (!output) return ND_VT_INVALID;
    *output = (NexDeskVTPicture){0};
    size_t bytes = sample_length(nals, count);
    if (!decoder || !bytes || timestamp_us < 0) return ND_VT_INVALID;
    if (!decoder->ready && !key_frame) return ND_VT_NEEDS_KEY_FRAME;

    CMSampleBufferRef sample = make_sample(decoder->format, nals, count, bytes, timestamp_us, key_frame);
    if (!sample) return ND_VT_INVALID;
    DecodeResult result = {0};
    // No async-decompression or temporal-processing flags. VideoToolbox invokes
    // the output callback before this function returns, so the stack refcon is live.
    OSStatus status = VTDecompressionSessionDecodeFrame(decoder->session, sample, 0, &result, NULL);
    CFRelease(sample);
    OSStatus error = status != noErr ? status : result.status;
    size_t width = result.image ? CVPixelBufferGetWidth(result.image) : 0;
    size_t height = result.image ? CVPixelBufferGetHeight(result.image) : 0;
    if (error != noErr || !result.image ||
        !CMTIME_IS_NUMERIC(result.timestamp) ||
        CVPixelBufferGetPixelFormatType(result.image) != decoder->pixel_format ||
        CVPixelBufferGetPlaneCount(result.image) != 2 ||
        width < decoder->width || width > decoder->encoded_width ||
        height < decoder->height || height > decoder->encoded_height) {
        if (result.image) CVPixelBufferRelease(result.image);
        decoder->ready = false;
        return error == kVTInvalidSessionErr || error == kVTVideoDecoderNotAvailableNowErr
            ? ND_VT_UNAVAILABLE : ND_VT_INVALID;
    }
    decoder->ready = true;
    output->pixel_buffer = result.image;
    output->timestamp_us = CMTimeConvertScale(result.timestamp, ND_VT_TIMESCALE,
                                               kCMTimeRoundingMethod_Default).value;
    return ND_VT_OK;
}

void nexdesk_vt_decode_close(NexDeskVTDecoder *decoder) {
    if (!decoder) return;
    if (decoder->session) {
        VTDecompressionSessionInvalidate(decoder->session);
        CFRelease(decoder->session);
    }
    CFRelease(decoder->format);
    free(decoder);
}
