#import "vt_encode.h"

#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreVideo/CVPixelBufferIOSurface.h>
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>
#include <stdlib.h>
#include <string.h>

enum { kTimeScale = 1000000, kMaxParameterSets = 48, kMaxBitrate = 80000000 };

struct NexDeskVTEncoder {
    VTCompressionSessionRef session;
    CMVideoCodecType codec;
    uint32_t width;
    uint32_t height;
    uint32_t fps;
    uint32_t average;
    bool full_range;
    bool hardware;
};

// The completion block owns this object independently of the encoder and the
// calling thread. Even an error from CompleteFrames cannot leave a dangling
// stack refcon or lose a sample reference delivered later by VideoToolbox.
@interface NexDeskEncodedSample : NSObject {
@public
    CMSampleBufferRef sample;
    OSStatus error;
}
@end

@implementation NexDeskEncodedSample
- (void)dealloc {
    if (sample) CFRelease(sample);
}
@end

static OSType pixel_format(bool full_range) {
    return full_range ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                      : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
}

static bool valid_size(uint32_t w, uint32_t h) {
    return w >= 2 && h >= 2 && w <= 8192 && h <= 8192 &&
           ((w | h) & 1) == 0 && w * h <= 8192 * 4320;
}

bool nexdesk_vt_encode_rate(NexDeskVTEncoder *encoder, uint32_t mean, uint32_t peak) {
    if (!encoder || !mean || peak < mean || peak > kMaxBitrate) return false;
    @autoreleasepool {
        NSNumber *average = @(mean);
        // DataRateLimits measures compressed bytes in each decode-time window.
        NSArray *limits = @[@((peak + 7) / 8), @1];
        const CFStringRef average_key = kVTCompressionPropertyKey_AverageBitRate;
        const CFStringRef peak_key = kVTCompressionPropertyKey_DataRateLimits;
        if (!encoder->hardware) {
            // Some software codecs expose AverageBitRate but no peak control.
            // The transport independently enforces the session budget.
            if (VTSessionSetProperty(encoder->session, average_key,
                                     (__bridge CFNumberRef)average) != noErr) return false;
            OSStatus limit = VTSessionSetProperty(encoder->session, peak_key,
                                                  (__bridge CFArrayRef)limits);
            if (limit != noErr && limit != kVTPropertyNotSupportedErr) return false;
            encoder->average = mean;
            return true;
        }
        const bool raise_ceiling = mean > encoder->average;
        OSStatus first = raise_ceiling
            ? VTSessionSetProperty(encoder->session, peak_key, (__bridge CFArrayRef)limits)
            : VTSessionSetProperty(encoder->session, average_key, (__bridge CFNumberRef)average);
        OSStatus second = first != noErr ? first : raise_ceiling
            ? VTSessionSetProperty(encoder->session, average_key, (__bridge CFNumberRef)average)
            : VTSessionSetProperty(encoder->session, peak_key, (__bridge CFArrayRef)limits);
        if (second != noErr) return false;
        encoder->average = mean;
        return true;
    }
}

static NexDeskVTEncoder *open_session(bool hardware, uint32_t codec, uint32_t w, uint32_t h,
                                        uint32_t fps, bool full_range, uint32_t mean,
                                        uint32_t peak) {
    if ((codec != 1 && codec != 2) || !valid_size(w, h) || !fps || fps > 120) return NULL;
    @autoreleasepool {
        NexDeskVTEncoder *encoder = calloc(1, sizeof(*encoder));
        if (!encoder) return NULL;
        encoder->codec = codec == 1 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC;
        encoder->width = w;
        encoder->height = h;
        encoder->fps = fps;
        encoder->full_range = full_range;
        // Both choices are explicit. A successful retry cannot be hardware.
        encoder->hardware = hardware;
        NSDictionary *spec = hardware ? @{
            (__bridge NSString *)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: @YES,
        } : @{
            (__bridge NSString *)kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: @NO,
        };
        NSDictionary *input = @{
            (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(pixel_format(full_range)),
            (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
        };
        OSStatus status = VTCompressionSessionCreate(NULL, w, h, encoder->codec,
            (__bridge CFDictionaryRef)spec, (__bridge CFDictionaryRef)input,
            NULL, NULL, NULL, &encoder->session);
        if (status != noErr || !encoder->session) {
            nexdesk_vt_encode_close(encoder);
            return NULL;
        }
        CFStringRef profile = codec == 1 ? kVTProfileLevel_H264_High_AutoLevel
                                        : kVTProfileLevel_HEVC_Main_AutoLevel;
        CFStringRef matrix = full_range ? kCVImageBufferYCbCrMatrix_ITU_R_709_2
                                        : kCVImageBufferYCbCrMatrix_ITU_R_601_4;
        NSDictionary *properties = @{
            (__bridge NSString *)kVTCompressionPropertyKey_RealTime: @YES,
            (__bridge NSString *)kVTCompressionPropertyKey_AllowFrameReordering: @NO,
            (__bridge NSString *)kVTCompressionPropertyKey_ProfileLevel: (__bridge NSString *)profile,
            (__bridge NSString *)kVTCompressionPropertyKey_ExpectedFrameRate: @(fps),
            (__bridge NSString *)kVTCompressionPropertyKey_MaxKeyFrameInterval: @(INT32_MAX),
            (__bridge NSString *)kVTCompressionPropertyKey_ColorPrimaries:
                (__bridge NSString *)kCVImageBufferColorPrimaries_ITU_R_709_2,
            (__bridge NSString *)kVTCompressionPropertyKey_TransferFunction:
                (__bridge NSString *)kCVImageBufferTransferFunction_ITU_R_709_2,
            (__bridge NSString *)kVTCompressionPropertyKey_YCbCrMatrix: (__bridge NSString *)matrix,
        };
        status = VTSessionSetProperties(encoder->session, (__bridge CFDictionaryRef)properties);
        VTSessionSetProperty(encoder->session, kVTCompressionPropertyKey_AllowOpenGOP, kCFBooleanFalse);
        VTSessionSetProperty(encoder->session, kVTCompressionPropertyKey_MaxFrameDelayCount,
                             (__bridge CFNumberRef)@0);
        if (status != noErr || !nexdesk_vt_encode_rate(encoder, mean, peak) ||
            VTCompressionSessionPrepareToEncodeFrames(encoder->session) != noErr) {
            nexdesk_vt_encode_close(encoder);
            return NULL;
        }
        return encoder;
    }
}

NexDeskVTEncoder *nexdesk_vt_encode_open(uint32_t codec, uint32_t w, uint32_t h,
                                       uint32_t fps, bool full_range, uint32_t mean,
                                       uint32_t peak) {
    NexDeskVTEncoder *encoder = open_session(true, codec, w, h, fps, full_range, mean, peak);
    return encoder ?: open_session(false, codec, w, h, fps, full_range, mean, peak);
}

bool nexdesk_vt_encode_hardware(const NexDeskVTEncoder *encoder) {
    return encoder && encoder->hardware;
}

bool nexdesk_vt_encode_probe(uint32_t codec) {
    NexDeskVTEncoder *encoder = nexdesk_vt_encode_open(codec, 640, 360, 60, true,
                                                      4000000, 8000000);
    if (!encoder) return false;
    nexdesk_vt_encode_close(encoder);
    return true;
}

void nexdesk_vt_encode_close(NexDeskVTEncoder *encoder) {
    if (!encoder) return;
    if (encoder->session) {
        VTCompressionSessionInvalidate(encoder->session);
        CFRelease(encoder->session);
    }
    free(encoder);
}

static OSStatus parameter_set(CMVideoCodecType codec, CMVideoFormatDescriptionRef format,
                              size_t index, const uint8_t **bytes, size_t *length,
                              size_t *count, int *length_bytes) {
    return codec == kCMVideoCodecType_H264
        ? CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, index, bytes, length,
                                                            count, length_bytes)
        : CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, index, bytes, length,
                                                            count, length_bytes);
}

static bool sync_sample(CMSampleBufferRef sample) {
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sample, false);
    if (!attachments || !CFArrayGetCount(attachments)) return true;
    CFDictionaryRef flags = CFArrayGetValueAtIndex(attachments, 0);
    return CFDictionaryGetValue(flags, kCMSampleAttachmentKey_NotSync) != kCFBooleanTrue;
}

static bool write_nal_start(uint8_t *output, size_t capacity, size_t at, size_t length) {
    if (at > capacity || capacity - at < 4 || length > capacity - at - 4 || !length) return false;
    static const uint8_t start[] = {0, 0, 0, 1};
    memcpy(output + at, start, sizeof(start));
    return true;
}

static bool parameter_color_matches(const NexDeskVTEncoder *encoder, const uint8_t **sets,
                                    size_t *lengths, size_t count) {
    // Inspect a description rebuilt solely from the encoded parameter sets.
    // Session metadata by itself does not prove the bitstream has a range VUI.
    CMVideoFormatDescriptionRef description = NULL;
    OSStatus status = encoder->codec == kCMVideoCodecType_H264
        ? CMVideoFormatDescriptionCreateFromH264ParameterSets(NULL, count, sets, lengths, 4,
                                                             &description)
        : CMVideoFormatDescriptionCreateFromHEVCParameterSets(NULL, count, sets, lengths, 4,
                                                             NULL, &description);
    bool valid = false;
    if (status == noErr && description) {
        CFTypeRef full = CMFormatDescriptionGetExtension(description,
                                                        kCMFormatDescriptionExtension_FullRangeVideo);
        CFTypeRef matrix = CMFormatDescriptionGetExtension(description,
                                                          kCMFormatDescriptionExtension_YCbCrMatrix);
        valid = (full == kCFBooleanTrue) == encoder->full_range &&
                (!encoder->full_range || (matrix && CFEqual(matrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)));
    }
    if (description) CFRelease(description);
    return valid;
}

static int32_t write_access_unit(const NexDeskVTEncoder *encoder, CMSampleBufferRef sample,
                                 bool force_key, uint8_t *bytes, size_t capacity,
                                 NexDeskVTAccessUnit *output) {
    CMVideoFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sample);
    CMBlockBufferRef data = CMSampleBufferGetDataBuffer(sample);
    if (!format || !data || CMSampleBufferGetNumSamples(sample) != 1) return ND_VT_ENCODE_FAILED;
    size_t count = 0;
    int prefix = 0;
    if (parameter_set(encoder->codec, format, 0, NULL, NULL, &count, &prefix) != noErr ||
        count < 2 || count > kMaxParameterSets || prefix < 1 || prefix > 4)
        return ND_VT_ENCODE_FAILED;
    bool key = sync_sample(sample);
    if (force_key && !key) return ND_VT_ENCODE_DROPPED;
    size_t written = 0;
    if (key) {
        const uint8_t *sets[kMaxParameterSets];
        size_t lengths[kMaxParameterSets];
        bool high_profile = encoder->codec != kCMVideoCodecType_H264;
        for (size_t i = 0; i < count; ++i) {
            if (parameter_set(encoder->codec, format, i, &sets[i], &lengths[i], NULL, NULL) != noErr ||
                !sets[i] || !lengths[i]) return ND_VT_ENCODE_FAILED;
            if (!write_nal_start(bytes, capacity, written, lengths[i])) return ND_VT_ENCODE_DROPPED;
            if ((sets[i][0] & 31) == 7 && lengths[i] > 1 && sets[i][1] == 100) high_profile = true;
            memcpy(bytes + written + 4, sets[i], lengths[i]);
            written += 4 + lengths[i];
        }
        if (!high_profile || !parameter_color_matches(encoder, sets, lengths, count))
            return ND_VT_ENCODE_FAILED;
    }
    const size_t total = CMBlockBufferGetDataLength(data);
    bool random_access = false;
    for (size_t at = 0; at < total;) {
        uint8_t length_bytes[4];
        if (total - at < (size_t)prefix ||
            CMBlockBufferCopyDataBytes(data, at, prefix, length_bytes) != noErr)
            return ND_VT_ENCODE_FAILED;
        size_t length = 0;
        for (int i = 0; i < prefix; ++i) length = (length << 8) | length_bytes[i];
        at += prefix;
        if (!length || length > total - at) return ND_VT_ENCODE_FAILED;
        if (!write_nal_start(bytes, capacity, written, length)) return ND_VT_ENCODE_DROPPED;
        uint8_t *nal = bytes + written + 4;
        if (CMBlockBufferCopyDataBytes(data, at, length, nal) != noErr) return ND_VT_ENCODE_FAILED;
        if (encoder->codec == kCMVideoCodecType_H264) {
            random_access |= (nal[0] & 31) == 5;
        } else {
            uint8_t type = (nal[0] >> 1) & 63;
            random_access |= type >= 16 && type <= 21;
        }
        written += 4 + length;
        at += length;
    }
    if (!total || key != random_access) return ND_VT_ENCODE_FAILED;
    *output = (NexDeskVTAccessUnit){written, key};
    return ND_VT_ENCODE_OK;
}

int32_t nexdesk_vt_encode_push(NexDeskVTEncoder *encoder, void *input, int64_t timestamp,
                              bool force_key, uint8_t *bytes, size_t capacity,
                              NexDeskVTAccessUnit *output) {
    if (!output) return ND_VT_ENCODE_FAILED;
    *output = (NexDeskVTAccessUnit){0};
    CVPixelBufferRef image = input;
    if (!encoder || !image || !bytes || !capacity || timestamp < 0 ||
        CVPixelBufferGetWidth(image) != encoder->width ||
        CVPixelBufferGetHeight(image) != encoder->height ||
        CVPixelBufferGetPixelFormatType(image) != pixel_format(encoder->full_range) ||
        !CVPixelBufferGetIOSurface(image)) return ND_VT_ENCODE_FAILED;
    @autoreleasepool {
        const CMTime time = CMTimeMake(timestamp, kTimeScale);
        NSDictionary *options = force_key ? @{
            (__bridge NSString *)kVTEncodeFrameOptionKey_ForceKeyFrame: @YES,
        } : nil;
        NexDeskEncodedSample *result = [NexDeskEncodedSample new];
        VTEncodeInfoFlags flags = 0;
        OSStatus status = VTCompressionSessionEncodeFrameWithOutputHandler(encoder->session, image,
            time, CMTimeMake(1, encoder->fps), (__bridge CFDictionaryRef)options, &flags,
            ^(OSStatus code, VTEncodeInfoFlags info, CMSampleBufferRef sample) {
                @synchronized (result) {
                    result->error = code;
                    if (code == noErr && !(info & kVTEncodeInfo_FrameDropped) && sample && !result->sample)
                        result->sample = (CMSampleBufferRef)CFRetain(sample);
                }
            });
        if (status != noErr) return ND_VT_ENCODE_FAILED;
        if (flags & kVTEncodeInfo_FrameDropped) return ND_VT_ENCODE_DROPPED;
        if (VTCompressionSessionCompleteFrames(encoder->session, time) != noErr)
            return ND_VT_ENCODE_FAILED;
        @synchronized (result) {
            if (result->error != noErr) return ND_VT_ENCODE_FAILED;
            if (!result->sample) return ND_VT_ENCODE_DROPPED;
            if (CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(result->sample), time) != 0)
                return ND_VT_ENCODE_FAILED;
            return write_access_unit(encoder, result->sample, force_key, bytes, capacity, output);
        }
    }
}

void *nexdesk_vt_encode_pattern(uint32_t width, uint32_t height, bool full_range, uint32_t frame) {
    if (!valid_size(width, height)) return NULL;
    @autoreleasepool {
        NSDictionary *attributes = @{
            (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
        };
        CVPixelBufferRef image = NULL;
        if (CVPixelBufferCreate(NULL, width, height, pixel_format(full_range),
                                (__bridge CFDictionaryRef)attributes, &image) != kCVReturnSuccess)
            return NULL;
        if (CVPixelBufferLockBaseAddress(image, 0) != kCVReturnSuccess) {
            CVPixelBufferRelease(image);
            return NULL;
        }
        const uint8_t black = full_range ? 0 : 16;
        const uint8_t white = full_range ? 255 : 235;
        uint8_t *y = CVPixelBufferGetBaseAddressOfPlane(image, 0);
        const size_t y_stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0);
        for (uint32_t row = 0; row < height; ++row) {
            memset(y + row * y_stride, black, width / 2);
            memset(y + row * y_stride + width / 2, white, width / 2);
            if (row >= height / 2 && row < height / 2 + height / 8) {
                const uint32_t marker = (frame * 12) % (width / 2);
                memset(y + row * y_stride + marker, 180, width / 8);
            }
        }
        uint8_t *uv = CVPixelBufferGetBaseAddressOfPlane(image, 1);
        const size_t uv_stride = CVPixelBufferGetBytesPerRowOfPlane(image, 1);
        memset(uv, 128, (height / 2) * uv_stride);
        CVPixelBufferUnlockBaseAddress(image, 0);
        return image;
    }
}
