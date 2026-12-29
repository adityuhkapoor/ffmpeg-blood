// Thin macOS VideoToolbox hardware decoder shim for ffmpeg-blood.
// On non-Apple platforms, compiles to clean unsupported stubs so callers fall back
// transparently to upstream ffmpeg.

#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(__APPLE__)

#include <CoreFoundation/CoreFoundation.h>
#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>
#include <VideoToolbox/VideoToolbox.h>
#include <pthread.h>
#include <time.h>

static uint64_t fb_vt_now_us(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000ULL + (uint64_t)ts.tv_nsec / 1000ULL;
}

typedef struct fb_vt_target {
    int64_t tag;
    uint8_t *rgb;
    size_t byte_len;
    uint32_t width;
    uint32_t height;
    int32_t ready;
} fb_vt_target;

typedef struct fb_vt_decoder {
    CMVideoFormatDescriptionRef fmt_desc;
    VTDecompressionSessionRef session;
    pthread_mutex_t mu;
    int32_t codec_id;
    int32_t width;
    int32_t height;
    int32_t yuv_mode;
    int32_t trace;
    int32_t using_hw;
    uint64_t open_us;
    uint64_t feed_us;
    uint64_t flush_us;
    uint64_t conv_us;
    uint64_t samples_fed;
    uint64_t frames_converted;
    fb_vt_target *targets;
    size_t target_count;
    size_t target_cap;
    int32_t decode_err;
} fb_vt_decoder;

static inline uint8_t fb_clamp_u8(int32_t v) {
    if (v <= 0) return 0u;
    if (v >= 255) return 255u;
    return (uint8_t)v;
}

static void fb_vt_clear_targets_locked(fb_vt_decoder *dec) {
    for (size_t i = 0; i < dec->target_count; ++i) {
        free(dec->targets[i].rgb);
        dec->targets[i].rgb = NULL;
        dec->targets[i].byte_len = 0;
        dec->targets[i].width = 0;
        dec->targets[i].height = 0;
        dec->targets[i].ready = 0;
    }
    dec->target_count = 0;
    dec->decode_err = 0;
}

// Convert NV12 (420YpCbCr8BiPlanar) directly to tightly packed planar I420 (yuv420p):
// Y plane (out_w * out_h), U plane ((out_w/2) * (out_h/2)), V plane ((out_w/2) * (out_h/2)).
static void fb_nv12_to_i420(
    const uint8_t *y_plane, size_t y_bpr,
    const uint8_t *uv_plane, size_t uv_bpr,
    size_t out_w, size_t out_h,
    uint8_t *dst
) {
    size_t y_size = out_w * out_h;
    size_t cw = out_w >> 1;
    size_t ch = out_h >> 1;
    size_t c_size = cw * ch;

    if (y_bpr == out_w) {
        memcpy(dst, y_plane, y_size);
    } else {
        for (size_t y = 0; y < out_h; ++y) {
            memcpy(dst + y * out_w, y_plane + y * y_bpr, out_w);
        }
    }

    uint8_t *u_dst = dst + y_size;
    uint8_t *v_dst = u_dst + c_size;
    for (size_t y = 0; y < ch; ++y) {
        const uint8_t *uvr = uv_plane + y * uv_bpr;
        uint8_t *ur = u_dst + y * cw;
        uint8_t *vr = v_dst + y * cw;
        for (size_t x = 0; x < cw; ++x) {
            ur[x] = uvr[x * 2u];
            vr[x] = uvr[x * 2u + 1u];
        }
    }
}

// Convert NV12 (420YpCbCr8BiPlanar VideoRange or FullRange) directly to RGB8
// using exact fixed-point ITU-R BT.601 / BT.709 / BT.2020 matrices matching libswscale.
// Unrolled 2x2 so each Cb/Cr pair is loaded and multiplied once per 4 luma pixels.
static void fb_nv12_to_rgb(
    const uint8_t *y_plane, size_t y_bpr,
    const uint8_t *uv_plane, size_t uv_bpr,
    size_t out_w, size_t out_h,
    int full_range,
    int matrix_id, // 0 = BT.601, 1 = BT.709, 2 = BT.2020
    uint8_t *rgb
) {
    int32_t c_y, c_rv, c_gu, c_gv, c_bu, y_off;
    if (full_range) {
        y_off = 0;
        c_y = 256;
        if (matrix_id == 1) { // BT.709 full
            c_rv = 403; c_gu = 48; c_gv = 120; c_bu = 475;
        } else if (matrix_id == 2) { // BT.2020 full
            c_rv = 377; c_gu = 42; c_gv = 146; c_bu = 482;
        } else { // BT.601 full
            c_rv = 359; c_gu = 88; c_gv = 183; c_bu = 454;
        }
    } else {
        y_off = 16;
        c_y = 298;
        if (matrix_id == 1) { // BT.709 limited
            c_rv = 459; c_gu = 55; c_gv = 136; c_bu = 541;
        } else if (matrix_id == 2) { // BT.2020 limited
            c_rv = 430; c_gu = 48; c_gv = 167; c_bu = 548;
        } else { // BT.601 limited
            c_rv = 409; c_gu = 100; c_gv = 208; c_bu = 516;
        }
    }

    size_t row_stride = out_w * 3u;
    size_t pair_w = out_w >> 1;
    size_t y = 0;
    for (; y + 1u < out_h; y += 2u) {
        const uint8_t *yr0 = y_plane + y * y_bpr;
        const uint8_t *yr1 = yr0 + y_bpr;
        const uint8_t *uvr = uv_plane + (y >> 1) * uv_bpr;
        uint8_t *d0 = rgb + y * row_stride;
        uint8_t *d1 = d0 + row_stride;
        for (size_t px = 0; px < pair_w; ++px) {
            size_t lx = px << 1;
            int32_t u = (int32_t)uvr[lx] - 128;
            int32_t v = (int32_t)uvr[lx + 1u] - 128;
            int32_t r_off = c_rv * v;
            int32_t g_off = -c_gu * u - c_gv * v;
            int32_t b_off = c_bu * u;

            int32_t y00 = ((int32_t)yr0[lx] - y_off) * c_y + 128;
            int32_t y01 = ((int32_t)yr0[lx + 1u] - y_off) * c_y + 128;
            int32_t y10 = ((int32_t)yr1[lx] - y_off) * c_y + 128;
            int32_t y11 = ((int32_t)yr1[lx + 1u] - y_off) * c_y + 128;

            d0[0] = fb_clamp_u8((y00 + r_off) >> 8);
            d0[1] = fb_clamp_u8((y00 + g_off) >> 8);
            d0[2] = fb_clamp_u8((y00 + b_off) >> 8);
            d0[3] = fb_clamp_u8((y01 + r_off) >> 8);
            d0[4] = fb_clamp_u8((y01 + g_off) >> 8);
            d0[5] = fb_clamp_u8((y01 + b_off) >> 8);

            d1[0] = fb_clamp_u8((y10 + r_off) >> 8);
            d1[1] = fb_clamp_u8((y10 + g_off) >> 8);
            d1[2] = fb_clamp_u8((y10 + b_off) >> 8);
            d1[3] = fb_clamp_u8((y11 + r_off) >> 8);
            d1[4] = fb_clamp_u8((y11 + g_off) >> 8);
            d1[5] = fb_clamp_u8((y11 + b_off) >> 8);

            d0 += 6;
            d1 += 6;
        }
        if (out_w & 1u) {
            size_t lx = out_w - 1u;
            size_t cx = (lx >> 1) * 2u;
            int32_t u = (int32_t)uvr[cx] - 128;
            int32_t v = (int32_t)uvr[cx + 1u] - 128;
            int32_t r_off = c_rv * v;
            int32_t g_off = -c_gu * u - c_gv * v;
            int32_t b_off = c_bu * u;
            int32_t y0 = ((int32_t)yr0[lx] - y_off) * c_y + 128;
            int32_t y1 = ((int32_t)yr1[lx] - y_off) * c_y + 128;
            d0[0] = fb_clamp_u8((y0 + r_off) >> 8);
            d0[1] = fb_clamp_u8((y0 + g_off) >> 8);
            d0[2] = fb_clamp_u8((y0 + b_off) >> 8);
            d1[0] = fb_clamp_u8((y1 + r_off) >> 8);
            d1[1] = fb_clamp_u8((y1 + g_off) >> 8);
            d1[2] = fb_clamp_u8((y1 + b_off) >> 8);
        }
    }
    if (y < out_h) {
        const uint8_t *yr = y_plane + y * y_bpr;
        const uint8_t *uvr = uv_plane + (y >> 1) * uv_bpr;
        uint8_t *dst = rgb + y * row_stride;
        for (size_t x = 0; x < out_w; ++x) {
            size_t cx = (x >> 1) * 2u;
            int32_t yy = ((int32_t)yr[x] - y_off) * c_y + 128;
            int32_t u = (int32_t)uvr[cx] - 128;
            int32_t v = (int32_t)uvr[cx + 1u] - 128;
            dst[0] = fb_clamp_u8((yy + c_rv * v) >> 8);
            dst[1] = fb_clamp_u8((yy - c_gu * u - c_gv * v) >> 8);
            dst[2] = fb_clamp_u8((yy + c_bu * u) >> 8);
            dst += 3;
        }
    }
}

static int fb_detect_matrix_id(CVImageBufferRef imageBuffer) {
    CFStringRef matrix = (CFStringRef)CVBufferGetAttachment(
        imageBuffer,
        kCVImageBufferYCbCrMatrixKey,
        NULL
    );
    if (matrix != NULL) {
        if (CFStringCompare(matrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2, 0) == kCFCompareEqualTo) {
            return 1;
        }
        if (CFStringCompare(matrix, kCVImageBufferYCbCrMatrix_ITU_R_2020, 0) == kCFCompareEqualTo) {
            return 2;
        }
        if (CFStringCompare(matrix, kCVImageBufferYCbCrMatrix_ITU_R_601_4, 0) == kCFCompareEqualTo) {
            return 0;
        }
    }
    // Match libswscale default for untagged streams (BT.601).
    return 0;
}

static void fb_vt_output_callback(
    void *decompressionOutputRefCon,
    void *sourceFrameRefCon,
    OSStatus status,
    VTDecodeInfoFlags infoFlags,
    CVImageBufferRef imageBuffer,
    CMTime presentationTimeStamp,
    CMTime presentationDuration
) {
    (void)infoFlags;
    (void)presentationTimeStamp;
    (void)presentationDuration;

    fb_vt_decoder *dec = (fb_vt_decoder *)decompressionOutputRefCon;
    if (!dec) {
        return;
    }
    int64_t tag = (int64_t)(intptr_t)sourceFrameRefCon;

    pthread_mutex_lock(&dec->mu);
    int32_t yuv_mode = dec->yuv_mode;
    size_t found = dec->target_count;
    if (!yuv_mode) {
        for (size_t i = 0; i < dec->target_count; ++i) {
            if (dec->targets[i].tag == tag) {
                found = i;
                break;
            }
        }
        if (found >= dec->target_count) {
            pthread_mutex_unlock(&dec->mu);
            return;
        }
    }
    if (status != noErr || imageBuffer == NULL) {
        dec->decode_err = status != noErr ? (int32_t)status : -1;
        pthread_mutex_unlock(&dec->mu);
        return;
    }
    int32_t coded_w = dec->width;
    int32_t coded_h = dec->height;
    int32_t trace = dec->trace;
    pthread_mutex_unlock(&dec->mu);

    uint64_t tc0 = trace ? fb_vt_now_us() : 0ULL;

    if (CVPixelBufferLockBaseAddress(imageBuffer, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) {
        pthread_mutex_lock(&dec->mu);
        dec->decode_err = -2;
        pthread_mutex_unlock(&dec->mu);
        return;
    }

    size_t pb_w = CVPixelBufferGetWidth(imageBuffer);
    size_t pb_h = CVPixelBufferGetHeight(imageBuffer);
    size_t out_w = pb_w;
    size_t out_h = pb_h;
    if (coded_w > 0 && pb_w > (size_t)coded_w && pb_w <= (size_t)coded_w + 64u) {
        out_w = (size_t)coded_w;
    }
    if (coded_h > 0 && pb_h > (size_t)coded_h && pb_h <= (size_t)coded_h + 64u) {
        out_h = (size_t)coded_h;
    }

    if (out_w == 0 || out_h == 0 || out_w > 16384u || out_h > 16384u ||
        (yuv_mode && ((out_w & 1u) != 0u || (out_h & 1u) != 0u))) {
        CVPixelBufferUnlockBaseAddress(imageBuffer, kCVPixelBufferLock_ReadOnly);
        pthread_mutex_lock(&dec->mu);
        dec->decode_err = -3;
        pthread_mutex_unlock(&dec->mu);
        return;
    }

    uint64_t npix = (uint64_t)out_w * (uint64_t)out_h;
    if (npix > 67108864ULL) {
        CVPixelBufferUnlockBaseAddress(imageBuffer, kCVPixelBufferLock_ReadOnly);
        pthread_mutex_lock(&dec->mu);
        dec->decode_err = -4;
        pthread_mutex_unlock(&dec->mu);
        return;
    }

    size_t out_bytes = yuv_mode ? (size_t)(npix + 2ULL * ((uint64_t)(out_w >> 1) * (uint64_t)(out_h >> 1))) : (size_t)(npix * 3ULL);
    uint8_t *buf = (uint8_t *)malloc(out_bytes);
    if (!buf) {
        CVPixelBufferUnlockBaseAddress(imageBuffer, kCVPixelBufferLock_ReadOnly);
        pthread_mutex_lock(&dec->mu);
        dec->decode_err = -5;
        pthread_mutex_unlock(&dec->mu);
        return;
    }

    OSType pix_fmt = CVPixelBufferGetPixelFormatType(imageBuffer);
    int converted = 0;

    if ((pix_fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
         pix_fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) &&
        CVPixelBufferGetPlaneCount(imageBuffer) >= 2) {
        const uint8_t *y_plane = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(imageBuffer, 0);
        const uint8_t *uv_plane = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(imageBuffer, 1);
        size_t y_bpr = CVPixelBufferGetBytesPerRowOfPlane(imageBuffer, 0);
        size_t uv_bpr = CVPixelBufferGetBytesPerRowOfPlane(imageBuffer, 1);
        size_t uv_h = CVPixelBufferGetHeightOfPlane(imageBuffer, 1);
        size_t uv_w = CVPixelBufferGetWidthOfPlane(imageBuffer, 1);
        size_t need_uv_h = (out_h + 1u) >> 1;
        size_t need_uv_bytes = ((out_w + 1u) >> 1) * 2u;
        if (y_plane && uv_plane && y_bpr >= out_w && uv_bpr >= need_uv_bytes && uv_h >= need_uv_h && uv_w >= ((out_w + 1u) >> 1)) {
            if (yuv_mode) {
                fb_nv12_to_i420(y_plane, y_bpr, uv_plane, uv_bpr, out_w, out_h, buf);
            } else {
                int full_range = (pix_fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) ? 1 : 0;
                int matrix_id = fb_detect_matrix_id(imageBuffer);
                fb_nv12_to_rgb(y_plane, y_bpr, uv_plane, uv_bpr, out_w, out_h, full_range, matrix_id, buf);
            }
            converted = 1;
        }
    } else if (!yuv_mode && pix_fmt == kCVPixelFormatType_32BGRA) {
        const uint8_t *base = (const uint8_t *)CVPixelBufferGetBaseAddress(imageBuffer);
        size_t bpr = CVPixelBufferGetBytesPerRow(imageBuffer);
        if (base && bpr >= out_w * 4u) {
            for (size_t y = 0; y < out_h; ++y) {
                const uint8_t *src = base + y * bpr;
                uint8_t *dst = buf + y * out_w * 3u;
                for (size_t x = 0; x < out_w; ++x) {
                    dst[0] = src[2];
                    dst[1] = src[1];
                    dst[2] = src[0];
                    src += 4;
                    dst += 3;
                }
            }
            converted = 1;
        }
    }

    CVPixelBufferUnlockBaseAddress(imageBuffer, kCVPixelBufferLock_ReadOnly);

    uint64_t tc1 = trace ? fb_vt_now_us() : 0ULL;

    pthread_mutex_lock(&dec->mu);
    if (!converted) {
        free(buf);
        dec->decode_err = -6;
    } else if (yuv_mode) {
        if (dec->target_count >= dec->target_cap) {
            size_t new_cap = dec->target_cap == 0 ? 32 : dec->target_cap * 2;
            fb_vt_target *nt = (fb_vt_target *)realloc(dec->targets, new_cap * sizeof(fb_vt_target));
            if (!nt) {
                free(buf);
                dec->decode_err = -7;
                pthread_mutex_unlock(&dec->mu);
                return;
            }
            dec->targets = nt;
            dec->target_cap = new_cap;
        }
        fb_vt_target *slot = &dec->targets[dec->target_count++];
        slot->tag = tag;
        slot->rgb = buf;
        slot->byte_len = out_bytes;
        slot->width = (uint32_t)out_w;
        slot->height = (uint32_t)out_h;
        slot->ready = 1;
        if (trace) {
            dec->conv_us += (tc1 - tc0);
            dec->frames_converted += 1;
        }
    } else if (found < dec->target_count && dec->targets[found].tag == tag) {
        free(dec->targets[found].rgb);
        dec->targets[found].rgb = buf;
        dec->targets[found].byte_len = out_bytes;
        dec->targets[found].width = (uint32_t)out_w;
        dec->targets[found].height = (uint32_t)out_h;
        dec->targets[found].ready = 1;
        if (trace) {
            dec->conv_us += (tc1 - tc0);
            dec->frames_converted += 1;
        }
    } else {
        free(buf);
    }
    pthread_mutex_unlock(&dec->mu);
}

int32_t fb_vt_available(void) {
    return 1;
}

static uint64_t fb_vt_open_impl(
    int32_t codec_id,
    const uint8_t *cfg_ptr,
    size_t cfg_len,
    int32_t width,
    int32_t height,
    int32_t yuv_mode
) {
    if (!cfg_ptr || cfg_len == 0 || width <= 0 || height <= 0) {
        return 0ULL;
    }
    if (width > 16384 || height > 16384) {
        return 0ULL;
    }
    int32_t trace = 0;
    const char *tr = getenv("FFMPEG_BLOOD_TRACE");
    if (tr && tr[0] == '1') {
        trace = 1;
    }
    uint64_t t0 = trace ? fb_vt_now_us() : 0ULL;

    CMVideoCodecType codec_type = 0;
    CFStringRef atom_key = NULL;
    if (codec_id == 1) {
        codec_type = kCMVideoCodecType_H264;
        atom_key = CFSTR("avcC");
    } else if (codec_id == 2) {
        codec_type = kCMVideoCodecType_HEVC;
        atom_key = CFSTR("hvcC");
    } else if (codec_id == 3) {
        codec_type = (CMVideoCodecType)0x61763031u; /* 'av01' / kCMVideoCodecType_AV1 */
        atom_key = CFSTR("av1C");
    } else {
        return 0ULL;
    }

    CFDataRef cfg_data = CFDataCreate(kCFAllocatorDefault, cfg_ptr, (CFIndex)cfg_len);
    if (!cfg_data) {
        return 0ULL;
    }

    const void *atom_keys[1] = { atom_key };
    const void *atom_vals[1] = { cfg_data };
    CFDictionaryRef atoms = CFDictionaryCreate(
        kCFAllocatorDefault,
        atom_keys,
        atom_vals,
        1,
        &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks
    );
    CFRelease(cfg_data);
    if (!atoms) {
        return 0ULL;
    }

    const void *ext_keys[1] = { kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms };
    const void *ext_vals[1] = { atoms };
    CFDictionaryRef extensions = CFDictionaryCreate(
        kCFAllocatorDefault,
        ext_keys,
        ext_vals,
        1,
        &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks
    );
    CFRelease(atoms);
    if (!extensions) {
        return 0ULL;
    }

    CMVideoFormatDescriptionRef fmt_desc = NULL;
    OSStatus st = CMVideoFormatDescriptionCreate(
        kCFAllocatorDefault,
        codec_type,
        width,
        height,
        extensions,
        &fmt_desc
    );
    CFRelease(extensions);
    if (st != noErr || fmt_desc == NULL) {
        return 0ULL;
    }

    fb_vt_decoder *dec = (fb_vt_decoder *)calloc(1, sizeof(fb_vt_decoder));
    if (!dec) {
        CFRelease(fmt_desc);
        return 0ULL;
    }
    dec->fmt_desc = fmt_desc;
    dec->codec_id = codec_id;
    dec->width = width;
    dec->height = height;
    dec->yuv_mode = yuv_mode;
    dec->trace = trace;
    if (pthread_mutex_init(&dec->mu, NULL) != 0) {
        CFRelease(fmt_desc);
        free(dec);
        return 0ULL;
    }

    // Request Apple Silicon Media Engine HW acceleration while permitting VT software
    // fallback for tiny synthetic dimensions or unsupported hardware profiles.
    const void *spec_keys[1] = { kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder };
    const void *spec_vals[1] = { kCFBooleanTrue };
    CFDictionaryRef decoder_spec = CFDictionaryCreate(
        kCFAllocatorDefault,
        spec_keys,
        spec_vals,
        1,
        &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks
    );

    // Output native NV12 directly so VideoToolbox skips GPU BGRA colorspace conversion
    // and we preserve exact ITU-R BT.601 / BT.709 / BT.2020 YCbCr->RGB fidelity.
    int32_t nv12_fmt = (int32_t)kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    CFNumberRef pix_fmt_num = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &nv12_fmt);
    CFDictionaryRef empty_io_props = CFDictionaryCreate(
        kCFAllocatorDefault,
        NULL,
        NULL,
        0,
        &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks
    );
    const void *dst_keys[2] = {
        kCVPixelBufferPixelFormatTypeKey,
        kCVPixelBufferIOSurfacePropertiesKey
    };
    const void *dst_vals[2] = { pix_fmt_num, empty_io_props };
    CFDictionaryRef dst_attrs = CFDictionaryCreate(
        kCFAllocatorDefault,
        dst_keys,
        dst_vals,
        2,
        &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks
    );
    if (pix_fmt_num) CFRelease(pix_fmt_num);
    if (empty_io_props) CFRelease(empty_io_props);

    VTDecompressionOutputCallbackRecord cb;
    cb.decompressionOutputCallback = fb_vt_output_callback;
    cb.decompressionOutputRefCon = dec;

    VTDecompressionSessionRef session = NULL;
    st = VTDecompressionSessionCreate(
        kCFAllocatorDefault,
        fmt_desc,
        decoder_spec,
        dst_attrs,
        &cb,
        &session
    );
    if (decoder_spec) CFRelease(decoder_spec);
    if (dst_attrs) CFRelease(dst_attrs);

    if (st != noErr || session == NULL) {
        pthread_mutex_destroy(&dec->mu);
        CFRelease(fmt_desc);
        free(dec);
        return 0ULL;
    }

    (void)VTSessionSetProperty(session, kVTDecompressionPropertyKey_RealTime, kCFBooleanFalse);
    CFBooleanRef hw_used = NULL;
    if (VTSessionCopyProperty(
            session,
            kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
            kCFAllocatorDefault,
            &hw_used
        ) == noErr && hw_used != NULL) {
        dec->using_hw = CFBooleanGetValue(hw_used) ? 1 : 0;
        CFRelease(hw_used);
    }
    dec->session = session;
    if (trace) {
        dec->open_us = fb_vt_now_us() - t0;
    }
    return (uint64_t)(uintptr_t)dec;
}

uint64_t fb_vt_open(
    int32_t codec_id,
    const uint8_t *cfg_ptr,
    size_t cfg_len,
    int32_t width,
    int32_t height
) {
    return fb_vt_open_impl(codec_id, cfg_ptr, cfg_len, width, height, 0);
}

uint64_t fb_vt_open_yuv(
    int32_t codec_id,
    const uint8_t *cfg_ptr,
    size_t cfg_len,
    int32_t width,
    int32_t height
) {
    if ((width & 1) != 0 || (height & 1) != 0) {
        return 0ULL;
    }
    return fb_vt_open_impl(codec_id, cfg_ptr, cfg_len, width, height, 1);
}

int32_t fb_vt_wait_async(uint64_t handle) {
    fb_vt_decoder *dec = (fb_vt_decoder *)(uintptr_t)handle;
    if (!dec || !dec->session) {
        return 0;
    }
    OSStatus st = VTDecompressionSessionWaitForAsynchronousFrames(dec->session);
    pthread_mutex_lock(&dec->mu);
    int32_t err = dec->decode_err;
    pthread_mutex_unlock(&dec->mu);
    return (st == noErr && err == 0) ? 1 : 0;
}

// Pop a single streaming I420 frame matching `target_tag` into `dst_ptr`, freeing its
// C buffer immediately. Returns 1 on success, 0 if not yet ready, -1 on error.
int32_t fb_vt_pop_yuv_frame(
    uint64_t handle,
    int64_t target_tag,
    int32_t *out_w,
    int32_t *out_h,
    uint8_t *dst_ptr,
    size_t dst_len
) {
    fb_vt_decoder *dec = (fb_vt_decoder *)(uintptr_t)handle;
    if (!dec || !out_w || !out_h || !dst_ptr) {
        return -1;
    }
    *out_w = 0;
    *out_h = 0;
    pthread_mutex_lock(&dec->mu);
    if (dec->decode_err != 0) {
        pthread_mutex_unlock(&dec->mu);
        return -1;
    }
    size_t found = dec->target_count;
    for (size_t i = 0; i < dec->target_count; ++i) {
        if (dec->targets[i].ready && dec->targets[i].tag == target_tag) {
            found = i;
            break;
        }
    }
    if (found >= dec->target_count) {
        pthread_mutex_unlock(&dec->mu);
        return 0;
    }
    fb_vt_target slot = dec->targets[found];
    size_t last = dec->target_count - 1u;
    if (found != last) {
        dec->targets[found] = dec->targets[last];
    }
    dec->target_count = last;
    pthread_mutex_unlock(&dec->mu);

    int32_t rc = -1;
    if (slot.rgb != NULL && slot.byte_len > 0 && dst_len >= slot.byte_len) {
        memcpy(dst_ptr, slot.rgb, slot.byte_len);
        *out_w = (int32_t)slot.width;
        *out_h = (int32_t)slot.height;
        rc = 1;
    }
    free(slot.rgb);
    return rc;
}

int32_t fb_vt_reset_targets(uint64_t handle) {
    fb_vt_decoder *dec = (fb_vt_decoder *)(uintptr_t)handle;
    if (!dec) {
        return 0;
    }
    pthread_mutex_lock(&dec->mu);
    fb_vt_clear_targets_locked(dec);
    pthread_mutex_unlock(&dec->mu);
    return 1;
}

int32_t fb_vt_add_target(uint64_t handle, int64_t frame_tag) {
    fb_vt_decoder *dec = (fb_vt_decoder *)(uintptr_t)handle;
    if (!dec) {
        return 0;
    }
    pthread_mutex_lock(&dec->mu);
    if (dec->target_count >= dec->target_cap) {
        size_t new_cap = dec->target_cap == 0 ? 16 : dec->target_cap * 2;
        fb_vt_target *nt = (fb_vt_target *)realloc(dec->targets, new_cap * sizeof(fb_vt_target));
        if (!nt) {
            pthread_mutex_unlock(&dec->mu);
            return 0;
        }
        dec->targets = nt;
        dec->target_cap = new_cap;
    }
    fb_vt_target *slot = &dec->targets[dec->target_count++];
    slot->tag = frame_tag;
    slot->rgb = NULL;
    slot->width = 0;
    slot->height = 0;
    slot->ready = 0;
    pthread_mutex_unlock(&dec->mu);
    return 1;
}

int32_t fb_vt_decode_sample(
    uint64_t handle,
    const uint8_t *sample_ptr,
    size_t sample_len,
    int64_t pts_us,
    int64_t dts_us,
    int64_t dur_us,
    int64_t frame_tag,
    int32_t keep_frame
) {
    fb_vt_decoder *dec = (fb_vt_decoder *)(uintptr_t)handle;
    if (!dec || !dec->session) {
        return 0;
    }
    if (!sample_ptr || sample_len == 0) {
        return 1;
    }
    uint64_t t0 = dec->trace ? fb_vt_now_us() : 0ULL;

    CMBlockBufferRef block = NULL;
    OSStatus st = CMBlockBufferCreateWithMemoryBlock(
        kCFAllocatorDefault,
        NULL,
        sample_len,
        kCFAllocatorDefault,
        NULL,
        0,
        sample_len,
        kCMBlockBufferAssureMemoryNowFlag,
        &block
    );
    if (st != noErr || block == NULL) {
        return 0;
    }
    st = CMBlockBufferReplaceDataBytes(sample_ptr, block, 0, sample_len);
    if (st != noErr) {
        CFRelease(block);
        return 0;
    }

    CMSampleTimingInfo timing;
    timing.duration = dur_us > 0 ? CMTimeMake(dur_us, 1000000) : kCMTimeInvalid;
    timing.presentationTimeStamp = CMTimeMake(pts_us, 1000000);
    timing.decodeTimeStamp = CMTimeMake(dts_us, 1000000);

    size_t sz = sample_len;
    CMSampleBufferRef sbuf = NULL;
    st = CMSampleBufferCreateReady(
        kCFAllocatorDefault,
        block,
        dec->fmt_desc,
        1,
        1,
        &timing,
        1,
        &sz,
        &sbuf
    );
    CFRelease(block);
    if (st != noErr || sbuf == NULL) {
        return 0;
    }

    VTDecodeFrameFlags flags = kVTDecodeFrame_EnableAsynchronousDecompression;
    if (!keep_frame) {
        flags |= kVTDecodeFrame_DoNotOutputFrame;
    }
    VTDecodeInfoFlags info_flags = 0;
    st = VTDecompressionSessionDecodeFrame(
        dec->session,
        sbuf,
        flags,
        (void *)(intptr_t)frame_tag,
        &info_flags
    );
    CFRelease(sbuf);
    if (dec->trace) {
        dec->feed_us += (fb_vt_now_us() - t0);
        dec->samples_fed += 1;
    }
    return st == noErr ? 1 : 0;
}

int32_t fb_vt_flush(uint64_t handle) {
    fb_vt_decoder *dec = (fb_vt_decoder *)(uintptr_t)handle;
    if (!dec || !dec->session) {
        return 0;
    }
    uint64_t t0 = dec->trace ? fb_vt_now_us() : 0ULL;
    OSStatus st1 = VTDecompressionSessionFinishDelayedFrames(dec->session);
    OSStatus st2 = VTDecompressionSessionWaitForAsynchronousFrames(dec->session);
    if (dec->trace) {
        dec->flush_us += (fb_vt_now_us() - t0);
    }
    pthread_mutex_lock(&dec->mu);
    int32_t err = dec->decode_err;
    pthread_mutex_unlock(&dec->mu);
    return (st1 == noErr && st2 == noErr && err == 0) ? 1 : 0;
}

int32_t fb_vt_get_frame_info(uint64_t handle, uint64_t slot_idx, int32_t *out_w, int32_t *out_h) {
    fb_vt_decoder *dec = (fb_vt_decoder *)(uintptr_t)handle;
    if (!dec || !out_w || !out_h) {
        return 0;
    }
    *out_w = 0;
    *out_h = 0;
    pthread_mutex_lock(&dec->mu);
    int32_t ok = 0;
    if (slot_idx < dec->target_count && dec->targets[slot_idx].ready && dec->targets[slot_idx].rgb != NULL) {
        *out_w = (int32_t)dec->targets[slot_idx].width;
        *out_h = (int32_t)dec->targets[slot_idx].height;
        ok = 1;
    }
    pthread_mutex_unlock(&dec->mu);
    return ok;
}

int32_t fb_vt_copy_frame(uint64_t handle, uint64_t slot_idx, uint8_t *dst_ptr, size_t dst_len) {
    fb_vt_decoder *dec = (fb_vt_decoder *)(uintptr_t)handle;
    if (!dec || !dst_ptr) {
        return 0;
    }
    pthread_mutex_lock(&dec->mu);
    int32_t ok = 0;
    if (slot_idx < dec->target_count && dec->targets[slot_idx].ready && dec->targets[slot_idx].rgb != NULL) {
        size_t need = dec->targets[slot_idx].byte_len;
        if (need == 0) {
            need = (size_t)dec->targets[slot_idx].width * (size_t)dec->targets[slot_idx].height * 3u;
        }
        if (dst_len >= need) {
            memcpy(dst_ptr, dec->targets[slot_idx].rgb, need);
            ok = 1;
        }
    }
    pthread_mutex_unlock(&dec->mu);
    return ok;
}

void fb_vt_close(uint64_t handle) {
    fb_vt_decoder *dec = (fb_vt_decoder *)(uintptr_t)handle;
    if (!dec) {
        return;
    }
    if (dec->trace) {
        fprintf(
            stderr,
            "[ffmpeg-blood] vt hw=%d open_us=%llu feed_us=%llu flush_us=%llu conv_us=%llu samples=%llu kept=%llu\n",
            dec->using_hw,
            (unsigned long long)dec->open_us,
            (unsigned long long)dec->feed_us,
            (unsigned long long)dec->flush_us,
            (unsigned long long)dec->conv_us,
            (unsigned long long)dec->samples_fed,
            (unsigned long long)dec->frames_converted
        );
    }
    if (dec->session) {
        (void)VTDecompressionSessionWaitForAsynchronousFrames(dec->session);
        VTDecompressionSessionInvalidate(dec->session);
        CFRelease(dec->session);
        dec->session = NULL;
    }
    pthread_mutex_lock(&dec->mu);
    fb_vt_clear_targets_locked(dec);
    free(dec->targets);
    dec->targets = NULL;
    dec->target_cap = 0;
    pthread_mutex_unlock(&dec->mu);
    pthread_mutex_destroy(&dec->mu);
    if (dec->fmt_desc) {
        CFRelease(dec->fmt_desc);
        dec->fmt_desc = NULL;
    }
    free(dec);
}

#else // !defined(__APPLE__)

int32_t fb_vt_available(void) {
    return 0;
}

static uint64_t fb_vt_open_impl(
    int32_t codec_id,
    const uint8_t *cfg_ptr,
    size_t cfg_len,
    int32_t width,
    int32_t height,
    int32_t yuv_mode
) {
    (void)codec_id;
    (void)cfg_ptr;
    (void)cfg_len;
    (void)width;
    (void)height;
    return 0ULL;
}

int32_t fb_vt_reset_targets(uint64_t handle) {
    (void)handle;
    return 0;
}

int32_t fb_vt_add_target(uint64_t handle, int64_t frame_tag) {
    (void)handle;
    (void)frame_tag;
    return 0;
}

int32_t fb_vt_decode_sample(
    uint64_t handle,
    const uint8_t *sample_ptr,
    size_t sample_len,
    int64_t pts_us,
    int64_t dts_us,
    int64_t dur_us,
    int64_t frame_tag,
    int32_t keep_frame
) {
    (void)handle;
    (void)sample_ptr;
    (void)sample_len;
    (void)pts_us;
    (void)dts_us;
    (void)dur_us;
    (void)frame_tag;
    (void)keep_frame;
    return 0;
}

int32_t fb_vt_flush(uint64_t handle) {
    (void)handle;
    return 0;
}

int32_t fb_vt_get_frame_info(uint64_t handle, uint64_t slot_idx, int32_t *out_w, int32_t *out_h) {
    (void)handle;
    (void)slot_idx;
    if (out_w) *out_w = 0;
    if (out_h) *out_h = 0;
    return 0;
}

int32_t fb_vt_copy_frame(uint64_t handle, uint64_t slot_idx, uint8_t *dst_ptr, size_t dst_len) {
    (void)handle;
    (void)slot_idx;
    (void)dst_ptr;
    (void)dst_len;
    return 0;
}

uint64_t fb_vt_open_yuv(
    int32_t codec_id,
    const uint8_t *cfg_ptr,
    size_t cfg_len,
    int32_t width,
    int32_t height
) {
    (void)codec_id;
    (void)cfg_ptr;
    (void)cfg_len;
    (void)width;
    (void)height;
    return 0ULL;
}

int32_t fb_vt_wait_async(uint64_t handle) {
    (void)handle;
    return 0;
}

int32_t fb_vt_pop_yuv_frame(
    uint64_t handle,
    int64_t target_tag,
    int32_t *out_w,
    int32_t *out_h,
    uint8_t *dst_ptr,
    size_t dst_len
) {
    (void)handle;
    (void)target_tag;
    (void)dst_ptr;
    (void)dst_len;
    if (out_w) *out_w = 0;
    if (out_h) *out_h = 0;
    return -1;
}

void fb_vt_close(uint64_t handle) {
    (void)handle;
}

#endif
