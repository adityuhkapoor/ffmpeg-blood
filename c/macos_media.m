// Native macOS AVFoundation + VideoToolbox + CoreGraphics + ImageIO media shim
// for ffmpeg-blood (zero ffmpeg/ffprobe subprocesses).
// On non-Apple platforms, compiles to clean unsupported stubs.
//
// Compiled on macOS with:
//   clang -O2 -fobjc-arc -Wall -Wextra -Wno-unused-parameter -Wno-deprecated-declarations \
//     -mmacosx-version-min=14.0 -c c/macos_media.m -o .build/lib/macos_media.o

#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void fb_write_str(uint8_t *dst, size_t cap, const char *s) {
    if (!dst || cap == 0) return;
    if (!s) {
        dst[0] = 0;
        return;
    }
    size_t n = strlen(s);
    if (n >= cap) n = cap - 1;
    memcpy(dst, s, n);
    dst[n] = 0;
}

#if defined(__APPLE__)

#import <AVFoundation/AVFoundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#include <math.h>
#include <unistd.h>

static NSString *fb_nsstring(const uint8_t *ptr, size_t len) {
    if (!ptr || len == 0) return @"";
    NSString *s = [[NSString alloc] initWithBytes:ptr length:len encoding:NSUTF8StringEncoding];
    return s ? s : @"";
}

static void fb_fourcc_to_cstr(FourCharCode code, char out[5]) {
    out[0] = (char)((code >> 24) & 0xFF);
    out[1] = (char)((code >> 16) & 0xFF);
    out[2] = (char)((code >> 8) & 0xFF);
    out[3] = (char)(code & 0xFF);
    out[4] = '\0';
    for (int i = 0; i < 4; i++) {
        unsigned char c = (unsigned char)out[i];
        if (c < 0x20 || c > 0x7E) {
            out[0] = '\0';
            return;
        }
    }
    // Trim trailing spaces (e.g. "avc ")
    for (int i = 3; i >= 0; i--) {
        if (out[i] == ' ') out[i] = '\0';
        else break;
    }
}

static const char *fb_normalize_codec_name(FourCharCode code, char buf[5]) {
    switch (code) {
        case kCMVideoCodecType_H264: return "h264";
        case kCMVideoCodecType_HEVC: return "hevc";
        case kCMVideoCodecType_HEVCWithAlpha: return "hevc";
        case kCMVideoCodecType_AV1: return "av1";
        case kCMVideoCodecType_VP9: return "vp9";
        case kCMVideoCodecType_AppleProRes422:
        case kCMVideoCodecType_AppleProRes422HQ:
        case kCMVideoCodecType_AppleProRes422LT:
        case kCMVideoCodecType_AppleProRes422Proxy:
        case kCMVideoCodecType_AppleProRes4444:
        case kCMVideoCodecType_AppleProRes4444XQ:
            return "prores";
        case kAudioFormatMPEG4AAC:
        case kAudioFormatMPEG4AAC_HE:
        case kAudioFormatMPEG4AAC_HE_V2:
        case kAudioFormatMPEG4AAC_LD:
        case kAudioFormatMPEG4AAC_ELD:
            return "aac";
        case kAudioFormatAppleLossless: return "alac";
        case kAudioFormatOpus: return "opus";
        case kAudioFormatLinearPCM: return "pcm_s16le";
        case kAudioFormatMPEGLayer3: return "mp3";
        case kAudioFormatFLAC: return "flac";
        default:
            fb_fourcc_to_cstr(code, buf);
            return buf[0] ? buf : "unknown";
    }
}

static void fb_write_wav_header(
    FILE *fp,
    uint32_t sample_rate,
    uint16_t channels,
    uint16_t bits_per_sample,
    uint32_t data_bytes
) {
    uint8_t h[44];
    uint16_t block_align = (uint16_t)(channels * (bits_per_sample / 8));
    uint32_t byte_rate = sample_rate * (uint32_t)block_align;
    uint32_t riff_size = 36u + data_bytes;

    memcpy(h + 0, "RIFF", 4);
    h[4] = (uint8_t)(riff_size & 0xFF);
    h[5] = (uint8_t)((riff_size >> 8) & 0xFF);
    h[6] = (uint8_t)((riff_size >> 16) & 0xFF);
    h[7] = (uint8_t)((riff_size >> 24) & 0xFF);
    memcpy(h + 8, "WAVE", 4);
    memcpy(h + 12, "fmt ", 4);
    h[16] = 16; h[17] = 0; h[18] = 0; h[19] = 0; // PCM chunk size
    h[20] = 1; h[21] = 0;                         // format = PCM
    h[22] = (uint8_t)(channels & 0xFF);
    h[23] = (uint8_t)((channels >> 8) & 0xFF);
    h[24] = (uint8_t)(sample_rate & 0xFF);
    h[25] = (uint8_t)((sample_rate >> 8) & 0xFF);
    h[26] = (uint8_t)((sample_rate >> 16) & 0xFF);
    h[27] = (uint8_t)((sample_rate >> 24) & 0xFF);
    h[28] = (uint8_t)(byte_rate & 0xFF);
    h[29] = (uint8_t)((byte_rate >> 8) & 0xFF);
    h[30] = (uint8_t)((byte_rate >> 16) & 0xFF);
    h[31] = (uint8_t)((byte_rate >> 24) & 0xFF);
    h[32] = (uint8_t)(block_align & 0xFF);
    h[33] = (uint8_t)((block_align >> 8) & 0xFF);
    h[34] = (uint8_t)(bits_per_sample & 0xFF);
    h[35] = (uint8_t)((bits_per_sample >> 8) & 0xFF);
    memcpy(h + 36, "data", 4);
    h[40] = (uint8_t)(data_bytes & 0xFF);
    h[41] = (uint8_t)((data_bytes >> 8) & 0xFF);
    h[42] = (uint8_t)((data_bytes >> 16) & 0xFF);
    h[43] = (uint8_t)((data_bytes >> 24) & 0xFF);

    fseek(fp, 0, SEEK_SET);
    (void)fwrite(h, 1, 44, fp);
}

static CGImageRef fb_flatten_to_rgb_cgimage(CGImageRef src) {
    if (!src) return NULL;
    size_t w = CGImageGetWidth(src);
    size_t h = CGImageGetHeight(src);
    if (w == 0 || h == 0) return NULL;

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    if (!cs) return NULL;
    CGBitmapInfo info = (CGBitmapInfo)(kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big);
    CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, w * 4, cs, info);
    CGColorSpaceRelease(cs);
    if (!ctx) return NULL;

    // White backdrop so transparent PNG/WebP images encode cleanly as JPEG.
    CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 1.0);
    CGContextFillRect(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h));
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h), src);
    CGImageRef flat = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return flat;
}

static BOOL fb_write_jpeg_cgimage(CGImageRef img, NSURL *url, int32_t quality, uint64_t *out_bytes) {
    if (!img || !url) return NO;
    CGImageRef rgb = fb_flatten_to_rgb_cgimage(img);
    CGImageRef to_write = rgb ? rgb : img;

    double q = (double)quality / 100.0;
    if (q < 0.05) q = 0.05;
    if (q > 1.0) q = 1.0;

    CFStringRef uti = (__bridge CFStringRef)UTTypeJPEG.identifier;
    CGImageDestinationRef dest = CGImageDestinationCreateWithURL((__bridge CFURLRef)url, uti, 1, NULL);
    if (!dest) {
        if (rgb) CGImageRelease(rgb);
        return NO;
    }

    NSDictionary *props = @{
        (__bridge NSString *)kCGImageDestinationLossyCompressionQuality: @(q),
    };
    CGImageDestinationAddImage(dest, to_write, (__bridge CFDictionaryRef)props);
    BOOL ok = CGImageDestinationFinalize(dest);
    CFRelease(dest);
    if (rgb) CGImageRelease(rgb);

    if (ok && out_bytes) {
        NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:url.path error:nil];
        *out_bytes = attrs ? [attrs fileSize] : 0;
    }
    return ok;
}

static CGImageRef fb_load_oriented_cgimage(NSURL *url, int32_t max_dim) {
    if (!url) return NULL;
    NSDictionary *srcOpts = @{
        (__bridge NSString *)kCGImageSourceShouldCache: @NO,
    };
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, (__bridge CFDictionaryRef)srcOpts);
    if (!src) return NULL;

    size_t src_w = 0, src_h = 0;
    CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(src, 0, NULL);
    if (props) {
        NSNumber *wn = (__bridge NSNumber *)CFDictionaryGetValue(props, kCGImagePropertyPixelWidth);
        NSNumber *hn = (__bridge NSNumber *)CFDictionaryGetValue(props, kCGImagePropertyPixelHeight);
        if (wn) src_w = [wn unsignedLongValue];
        if (hn) src_h = [hn unsignedLongValue];
        CFRelease(props);
    }

    size_t max_src = src_w > src_h ? src_w : src_h;
    size_t target = max_src;
    if (max_dim > 0 && (max_src == 0 || (size_t)max_dim < max_src)) {
        target = (size_t)max_dim;
    }

    CGImageRef out = NULL;
    if (target > 0) {
        NSDictionary *thumbOpts = @{
            (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
            (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
            (__bridge NSString *)kCGImageSourceShouldCacheImmediately: @YES,
            (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @(target),
        };
        out = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)thumbOpts);
    }
    if (!out) {
        out = CGImageSourceCreateImageAtIndex(src, 0, NULL);
    }
    CFRelease(src);
    return out;
}

static BOOL fb_ensure_parent_dir(NSString *file_path) {
    NSString *dir = [file_path stringByDeletingLastPathComponent];
    if (!dir || dir.length == 0) return YES;
    return [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                     withIntermediateDirectories:YES
                                                      attributes:nil
                                                           error:nil];
}

int32_t fb_media_available(void) {
    return 1;
}

int32_t fb_media_probe(
    const uint8_t *path_ptr,
    size_t path_len,
    double *out_duration_s,
    int32_t *out_width,
    int32_t *out_height,
    int32_t *out_has_video,
    int32_t *out_has_audio,
    uint8_t *out_vcodec,
    size_t vcodec_cap,
    uint8_t *out_acodec,
    size_t acodec_cap
) {
    if (out_duration_s) *out_duration_s = 0.0;
    if (out_width) *out_width = 0;
    if (out_height) *out_height = 0;
    if (out_has_video) *out_has_video = 0;
    if (out_has_audio) *out_has_audio = 0;
    if (out_vcodec && vcodec_cap > 0) out_vcodec[0] = 0;
    if (out_acodec && acodec_cap > 0) out_acodec[0] = 0;

    @autoreleasepool {
        NSString *path = fb_nsstring(path_ptr, path_len);
        if (path.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:path]) {
            return -1;
        }
        NSURL *url = [NSURL fileURLWithPath:path];

        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url
                                                options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
        CMTime dur = asset.duration;
        double dur_s = (CMTIME_IS_VALID(dur) && !CMTIME_IS_INDEFINITE(dur)) ? CMTimeGetSeconds(dur) : 0.0;
        if (!isfinite(dur_s) || dur_s < 0.0) dur_s = 0.0;

        NSArray<AVAssetTrack *> *vtracks = [asset tracksWithMediaType:AVMediaTypeVideo];
        NSArray<AVAssetTrack *> *atracks = [asset tracksWithMediaType:AVMediaTypeAudio];

        if (vtracks.count == 0 && atracks.count == 0) {
            // Try ImageIO for still images (HEIC/HEIF/PNG/WebP/JPEG/TIFF).
            CGImageSourceRef isrc = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
            if (isrc) {
                CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(isrc, 0, NULL);
                if (props) {
                    NSNumber *wn = (__bridge NSNumber *)CFDictionaryGetValue(props, kCGImagePropertyPixelWidth);
                    NSNumber *hn = (__bridge NSNumber *)CFDictionaryGetValue(props, kCGImagePropertyPixelHeight);
                    NSNumber *ori = (__bridge NSNumber *)CFDictionaryGetValue(props, kCGImagePropertyOrientation);
                    int32_t w = wn ? [wn intValue] : 0;
                    int32_t h = hn ? [hn intValue] : 0;
                    int o = ori ? [ori intValue] : 1;
                    if (o >= 5 && o <= 8) {
                        int32_t tmp = w; w = h; h = tmp;
                    }
                    if (w > 0 && h > 0) {
                        if (out_width) *out_width = w;
                        if (out_height) *out_height = h;
                        if (out_has_video) *out_has_video = 1;
                        NSString *ext = path.pathExtension.lowercaseString;
                        const char *cname = "image";
                        if ([ext isEqualToString:@"jpg"] || [ext isEqualToString:@"jpeg"]) cname = "mjpeg";
                        else if ([ext isEqualToString:@"png"]) cname = "png";
                        else if ([ext isEqualToString:@"webp"]) cname = "webp";
                        else if ([ext isEqualToString:@"heic"] || [ext isEqualToString:@"heif"]) cname = "hevc";
                        else if ([ext isEqualToString:@"tif"] || [ext isEqualToString:@"tiff"]) cname = "tiff";
                        fb_write_str(out_vcodec, vcodec_cap, cname);
                        CFRelease(props);
                        CFRelease(isrc);
                        return 0;
                    }
                    CFRelease(props);
                }
                CFRelease(isrc);
            }
            return -2;
        }

        if (out_duration_s) *out_duration_s = dur_s;

        if (vtracks.count > 0) {
            AVAssetTrack *vt = vtracks.firstObject;
            CGSize sz = CGSizeApplyAffineTransform(vt.naturalSize, vt.preferredTransform);
            int32_t w = (int32_t)llround(fabs(sz.width));
            int32_t h = (int32_t)llround(fabs(sz.height));
            if (out_width) *out_width = w;
            if (out_height) *out_height = h;
            if (out_has_video) *out_has_video = 1;

            NSArray *fmts = vt.formatDescriptions;
            if (fmts.count > 0) {
                CMFormatDescriptionRef fd = (__bridge CMFormatDescriptionRef)fmts.firstObject;
                FourCharCode cc = CMFormatDescriptionGetMediaSubType(fd);
                char buf[5];
                fb_write_str(out_vcodec, vcodec_cap, fb_normalize_codec_name(cc, buf));
            }
        }

        if (atracks.count > 0) {
            AVAssetTrack *at = atracks.firstObject;
            if (out_has_audio) *out_has_audio = 1;
            NSArray *fmts = at.formatDescriptions;
            if (fmts.count > 0) {
                CMFormatDescriptionRef fd = (__bridge CMFormatDescriptionRef)fmts.firstObject;
                FourCharCode cc = CMFormatDescriptionGetMediaSubType(fd);
                char buf[5];
                fb_write_str(out_acodec, acodec_cap, fb_normalize_codec_name(cc, buf));
            }
        }

        return 0;
    }
}

int32_t fb_media_extract_frames(
    const uint8_t *path_ptr,
    size_t path_len,
    const uint8_t *out_dir_ptr,
    size_t out_dir_len,
    int32_t count,
    int32_t max_dim,
    int32_t quality,
    double *out_duration_s,
    int32_t *out_count,
    uint8_t *out_err,
    size_t err_cap
) {
    if (out_duration_s) *out_duration_s = 0.0;
    if (out_count) *out_count = 0;
    if (out_err && err_cap > 0) out_err[0] = 0;

    @autoreleasepool {
        NSString *in_path = fb_nsstring(path_ptr, path_len);
        NSString *out_dir = fb_nsstring(out_dir_ptr, out_dir_len);
        if (in_path.length == 0 || out_dir.length == 0) {
            fb_write_str(out_err, err_cap, "missing input or out-dir");
            return -1;
        }
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:in_path]) {
            fb_write_str(out_err, err_cap, "input file not found");
            return -1;
        }
        NSError *dirErr = nil;
        if (![fm createDirectoryAtPath:out_dir withIntermediateDirectories:YES attributes:nil error:&dirErr]) {
            fb_write_str(out_err, err_cap, dirErr.localizedDescription.UTF8String);
            return -1;
        }

        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:in_path]
                                                options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
        NSArray<AVAssetTrack *> *vtracks = [asset tracksWithMediaType:AVMediaTypeVideo];
        if (vtracks.count == 0) {
            fb_write_str(out_err, err_cap, "no video track found");
            return -2;
        }

        CMTime dur = asset.duration;
        double dur_s = (CMTIME_IS_VALID(dur) && !CMTIME_IS_INDEFINITE(dur)) ? CMTimeGetSeconds(dur) : 0.0;
        if (!isfinite(dur_s) || dur_s < 0.0) dur_s = 0.0;
        if (out_duration_s) *out_duration_s = dur_s;

        int32_t cap = count < 1 ? 1 : count;
        int32_t safe_dim = max_dim < 16 ? 1024 : max_dim;
        int32_t safe_q = (quality < 1 || quality > 100) ? 85 : quality;

        NSMutableArray<NSNumber *> *times = [NSMutableArray arrayWithCapacity:(NSUInteger)cap];
        if (dur_s <= 0.0) {
            [times addObject:@(0.0)];
        } else if (dur_s < 1.5 || cap == 1) {
            [times addObject:@(dur_s * 0.5)];
        } else if (dur_s >= 2.0) {
            double start = dur_s * 0.05;
            double end = dur_s * 0.95;
            double step = (end - start) / (double)(cap - 1);
            for (int32_t i = 0; i < cap; i++) {
                [times addObject:@(start + step * (double)i)];
            }
        } else {
            int32_t target = cap < 2 ? cap : 2;
            double step = (target > 1) ? (dur_s / (double)(target - 1)) : 0.0;
            for (int32_t i = 0; i < target; i++) {
                [times addObject:@(step * (double)i)];
            }
        }

        AVAssetImageGenerator *gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
        gen.appliesPreferredTrackTransform = YES;
        gen.maximumSize = CGSizeMake((CGFloat)safe_dim, (CGFloat)safe_dim);
        gen.requestedTimeToleranceBefore = kCMTimeZero;
        gen.requestedTimeToleranceAfter = kCMTimeZero;

        int32_t written = 0;
        for (NSUInteger i = 0; i < times.count; i++) {
            double t = [times[i] doubleValue];
            if (dur_s > 0.02 && t >= dur_s) t = dur_s - 0.02;
            if (t < 0.0) t = 0.0;

            CMTime req = CMTimeMakeWithSeconds(t, 600);
            NSError *err = nil;
            CGImageRef img = [gen copyCGImageAtTime:req actualTime:NULL error:&err];
            if (!img) {
                gen.requestedTimeToleranceBefore = CMTimeMakeWithSeconds(0.5, 600);
                gen.requestedTimeToleranceAfter = CMTimeMakeWithSeconds(0.5, 600);
                img = [gen copyCGImageAtTime:req actualTime:NULL error:&err];
                gen.requestedTimeToleranceBefore = kCMTimeZero;
                gen.requestedTimeToleranceAfter = kCMTimeZero;
            }
            if (!img) continue;

            NSString *fname = [NSString stringWithFormat:@"frame_%02d.jpg", written];
            NSURL *out_url = [NSURL fileURLWithPath:[out_dir stringByAppendingPathComponent:fname]];
            uint64_t bytes = 0;
            BOOL ok = fb_write_jpeg_cgimage(img, out_url, safe_q, &bytes);
            CGImageRelease(img);
            if (ok && bytes > 0) {
                written++;
            }
        }

        if (written == 0) {
            gen.requestedTimeToleranceBefore = kCMTimePositiveInfinity;
            gen.requestedTimeToleranceAfter = kCMTimePositiveInfinity;
            CGImageRef img = [gen copyCGImageAtTime:kCMTimeZero actualTime:NULL error:nil];
            if (img) {
                NSURL *out_url = [NSURL fileURLWithPath:[out_dir stringByAppendingPathComponent:@"frame_00.jpg"]];
                uint64_t bytes = 0;
                if (fb_write_jpeg_cgimage(img, out_url, safe_q, &bytes) && bytes > 0) {
                    written = 1;
                }
                CGImageRelease(img);
            }
        }

        if (out_count) *out_count = written;
        if (written == 0) {
            fb_write_str(out_err, err_cap, "failed to extract any frames");
            return -3;
        }
        return 0;
    }
}

int32_t fb_media_extract_single_frame(
    const uint8_t *path_ptr,
    size_t path_len,
    const uint8_t *out_path_ptr,
    size_t out_path_len,
    double timestamp_s,
    int32_t max_dim,
    int32_t quality,
    uint8_t *out_err,
    size_t err_cap
) {
    if (out_err && err_cap > 0) out_err[0] = 0;

    @autoreleasepool {
        NSString *in_path = fb_nsstring(path_ptr, path_len);
        NSString *out_path = fb_nsstring(out_path_ptr, out_path_len);
        if (in_path.length == 0 || out_path.length == 0) {
            fb_write_str(out_err, err_cap, "missing input or output");
            return -1;
        }
        if (!fb_ensure_parent_dir(out_path)) {
            fb_write_str(out_err, err_cap, "failed to create output directory");
            return -1;
        }

        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:in_path]
                                                options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
        NSArray<AVAssetTrack *> *vtracks = [asset tracksWithMediaType:AVMediaTypeVideo];
        if (vtracks.count == 0) {
            fb_write_str(out_err, err_cap, "no video track found");
            return -2;
        }

        CMTime dur = asset.duration;
        double dur_s = (CMTIME_IS_VALID(dur) && !CMTIME_IS_INDEFINITE(dur)) ? CMTimeGetSeconds(dur) : 0.0;
        double t = timestamp_s < 0.0 ? 0.0 : timestamp_s;
        if (dur_s > 0.02 && t >= dur_s) t = dur_s - 0.02;

        int32_t safe_dim = max_dim < 0 ? 0 : max_dim;
        int32_t safe_q = (quality < 1 || quality > 100) ? 88 : quality;

        AVAssetImageGenerator *gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
        gen.appliesPreferredTrackTransform = YES;
        if (safe_dim > 0) {
            gen.maximumSize = CGSizeMake((CGFloat)safe_dim, (CGFloat)safe_dim);
        }
        gen.requestedTimeToleranceBefore = kCMTimeZero;
        gen.requestedTimeToleranceAfter = kCMTimeZero;

        CMTime req = CMTimeMakeWithSeconds(t, 600);
        CGImageRef img = [gen copyCGImageAtTime:req actualTime:NULL error:nil];
        if (!img) {
            gen.requestedTimeToleranceBefore = CMTimeMakeWithSeconds(0.5, 600);
            gen.requestedTimeToleranceAfter = CMTimeMakeWithSeconds(0.5, 600);
            img = [gen copyCGImageAtTime:req actualTime:NULL error:nil];
        }
        if (!img) {
            gen.requestedTimeToleranceBefore = kCMTimePositiveInfinity;
            gen.requestedTimeToleranceAfter = kCMTimePositiveInfinity;
            img = [gen copyCGImageAtTime:kCMTimeZero actualTime:NULL error:nil];
        }
        if (!img) {
            fb_write_str(out_err, err_cap, "failed to decode frame");
            return -3;
        }

        NSURL *out_url = [NSURL fileURLWithPath:out_path];
        uint64_t bytes = 0;
        BOOL ok = fb_write_jpeg_cgimage(img, out_url, safe_q, &bytes);
        CGImageRelease(img);
        if (!ok || bytes == 0) {
            fb_write_str(out_err, err_cap, "failed to write jpeg");
            return -4;
        }
        return 0;
    }
}

int32_t fb_media_extract_audio_wav(
    const uint8_t *path_ptr,
    size_t path_len,
    const uint8_t *out_wav_ptr,
    size_t out_wav_len,
    int32_t sample_rate,
    int32_t channels,
    double max_sec,
    uint64_t *out_bytes,
    double *out_duration_s,
    uint8_t *out_err,
    size_t err_cap
) {
    if (out_bytes) *out_bytes = 0;
    if (out_duration_s) *out_duration_s = 0.0;
    if (out_err && err_cap > 0) out_err[0] = 0;

    @autoreleasepool {
        NSString *in_path = fb_nsstring(path_ptr, path_len);
        NSString *out_wav = fb_nsstring(out_wav_ptr, out_wav_len);
        if (in_path.length == 0 || out_wav.length == 0) {
            fb_write_str(out_err, err_cap, "missing input or output path");
            return -1;
        }
        if (![[NSFileManager defaultManager] fileExistsAtPath:in_path]) {
            fb_write_str(out_err, err_cap, "input file not found");
            return -1;
        }
        if (!fb_ensure_parent_dir(out_wav)) {
            fb_write_str(out_err, err_cap, "failed to create output directory");
            return -1;
        }

        int32_t rate = (sample_rate >= 8000 && sample_rate <= 192000) ? sample_rate : 16000;
        int32_t ch = (channels >= 1 && channels <= 8) ? channels : 1;
        double cap_sec = (max_sec > 0.0) ? max_sec : 90.0;
        uint64_t bytes_per_sec = (uint64_t)rate * (uint64_t)ch * 2ULL;
        uint64_t max_pcm_bytes = (uint64_t)llround(cap_sec * (double)bytes_per_sec);
        uint64_t frame_align = (uint64_t)ch * 2ULL;
        if (frame_align > 0) {
            max_pcm_bytes = (max_pcm_bytes / frame_align) * frame_align;
        }
        if (max_pcm_bytes > 0xFFFFFFFFULL - 44ULL) {
            max_pcm_bytes = 0xFFFFFFFFULL - 44ULL;
        }

        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:in_path]
                                                options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
        NSArray<AVAssetTrack *> *atracks = [asset tracksWithMediaType:AVMediaTypeAudio];
        if (atracks.count == 0) {
            fb_write_str(out_err, err_cap, "no audio track found");
            return -2;
        }

        NSError *rerr = nil;
        AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&rerr];
        if (!reader) {
            fb_write_str(out_err, err_cap, rerr ? rerr.localizedDescription.UTF8String : "AVAssetReader init failed");
            return -3;
        }
        if (cap_sec > 0.0) {
            reader.timeRange = CMTimeRangeMake(kCMTimeZero, CMTimeMakeWithSeconds(cap_sec, 600));
        }

        NSDictionary *settings = @{
            AVFormatIDKey: @(kAudioFormatLinearPCM),
            AVSampleRateKey: @(rate),
            AVNumberOfChannelsKey: @(ch),
            AVLinearPCMBitDepthKey: @16,
            AVLinearPCMIsBigEndianKey: @NO,
            AVLinearPCMIsFloatKey: @NO,
            AVLinearPCMIsNonInterleaved: @NO,
        };
        AVAssetReaderTrackOutput *output =
            [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:atracks.firstObject outputSettings:settings];
        output.alwaysCopiesSampleData = NO;
        if (![reader canAddOutput:output]) {
            fb_write_str(out_err, err_cap, "cannot add audio reader output");
            return -3;
        }
        [reader addOutput:output];
        if (![reader startReading]) {
            fb_write_str(out_err, err_cap,
                         reader.error ? reader.error.localizedDescription.UTF8String : "audio startReading failed");
            return -4;
        }

        NSString *tmp_wav = [NSString stringWithFormat:@"%@.tmp.%d", out_wav, (int)getpid()];
        FILE *fp = fopen(tmp_wav.UTF8String, "wb");
        if (!fp) {
            [reader cancelReading];
            fb_write_str(out_err, err_cap, "failed to open output wav");
            return -5;
        }
        fb_write_wav_header(fp, (uint32_t)rate, (uint16_t)ch, 16, 0);

        uint64_t total_pcm = 0;
        uint8_t *scratch = NULL;
        size_t scratch_cap = 0;

        while (reader.status == AVAssetReaderStatusReading && total_pcm < max_pcm_bytes) {
            @autoreleasepool {
                CMSampleBufferRef sb = [output copyNextSampleBuffer];
                if (!sb) break;

                CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
                if (bb) {
                    size_t bb_len = CMBlockBufferGetDataLength(bb);
                    if (bb_len > 0) {
                        uint64_t rem = max_pcm_bytes - total_pcm;
                        size_t to_write = (bb_len < (size_t)rem) ? bb_len : (size_t)rem;
                        if (frame_align > 0) {
                            to_write = (to_write / (size_t)frame_align) * (size_t)frame_align;
                        }
                        if (to_write > 0) {
                            if (to_write > scratch_cap) {
                                uint8_t *grown = (uint8_t *)realloc(scratch, to_write);
                                if (grown) {
                                    scratch = grown;
                                    scratch_cap = to_write;
                                }
                            }
                            if (scratch && CMBlockBufferCopyDataBytes(bb, 0, to_write, scratch) == kCMBlockBufferNoErr) {
                                size_t wn = fwrite(scratch, 1, to_write, fp);
                                total_pcm += (uint64_t)wn;
                            }
                        }
                    }
                }
                CFRelease(sb);
            }
        }
        free(scratch);

        if (reader.status == AVAssetReaderStatusReading) {
            [reader cancelReading];
        }

        fb_write_wav_header(fp, (uint32_t)rate, (uint16_t)ch, 16, (uint32_t)total_pcm);
        fclose(fp);

        if (reader.status == AVAssetReaderStatusFailed && total_pcm == 0) {
            unlink(tmp_wav.UTF8String);
            fb_write_str(out_err, err_cap,
                         reader.error ? reader.error.localizedDescription.UTF8String : "audio decode failed");
            return -6;
        }

        if (rename(tmp_wav.UTF8String, out_wav.UTF8String) != 0) {
            unlink(tmp_wav.UTF8String);
            fb_write_str(out_err, err_cap, "failed to finalize output wav");
            return -7;
        }

        if (out_bytes) *out_bytes = 44ULL + total_pcm;
        if (out_duration_s) *out_duration_s = (bytes_per_sec > 0) ? ((double)total_pcm / (double)bytes_per_sec) : 0.0;
        return 0;
    }
}

int32_t fb_media_convert_image(
    const uint8_t *in_path_ptr,
    size_t in_path_len,
    const uint8_t *out_path_ptr,
    size_t out_path_len,
    int32_t max_dim,
    int32_t quality,
    int32_t *out_w,
    int32_t *out_h,
    uint64_t *out_bytes,
    uint8_t *out_err,
    size_t err_cap
) {
    if (out_w) *out_w = 0;
    if (out_h) *out_h = 0;
    if (out_bytes) *out_bytes = 0;
    if (out_err && err_cap > 0) out_err[0] = 0;

    @autoreleasepool {
        NSString *in_path = fb_nsstring(in_path_ptr, in_path_len);
        NSString *out_path = fb_nsstring(out_path_ptr, out_path_len);
        if (in_path.length == 0 || out_path.length == 0) {
            fb_write_str(out_err, err_cap, "missing input or output path");
            return -1;
        }
        if (![[NSFileManager defaultManager] fileExistsAtPath:in_path]) {
            fb_write_str(out_err, err_cap, "input image not found");
            return -1;
        }
        if (!fb_ensure_parent_dir(out_path)) {
            fb_write_str(out_err, err_cap, "failed to create output directory");
            return -1;
        }

        CGImageRef img = fb_load_oriented_cgimage([NSURL fileURLWithPath:in_path], max_dim);
        if (!img) {
            fb_write_str(out_err, err_cap, "failed to decode image via ImageIO");
            return -2;
        }

        int32_t safe_q = (quality < 1 || quality > 100) ? 85 : quality;
        int32_t w = (int32_t)CGImageGetWidth(img);
        int32_t h = (int32_t)CGImageGetHeight(img);
        uint64_t bytes = 0;
        BOOL ok = fb_write_jpeg_cgimage(img, [NSURL fileURLWithPath:out_path], safe_q, &bytes);
        CGImageRelease(img);
        if (!ok || bytes == 0) {
            fb_write_str(out_err, err_cap, "failed to encode baseline JPEG");
            return -3;
        }
        if (out_w) *out_w = w;
        if (out_h) *out_h = h;
        if (out_bytes) *out_bytes = bytes;
        return 0;
    }
}

static CVPixelBufferRef fb_render_cgimage_to_pixelbuffer(
    CVPixelBufferPoolRef pool,
    CGImageRef img,
    int32_t width,
    int32_t height
) {
    CVPixelBufferRef pb = NULL;
    CVReturn st = kCVReturnError;
    if (pool) {
        st = CVPixelBufferPoolCreatePixelBuffer(NULL, pool, &pb);
    }
    if (st != kCVReturnSuccess || !pb) {
        NSDictionary *attrs = @{
            (__bridge NSString *)kCVPixelBufferCGImageCompatibilityKey: @YES,
            (__bridge NSString *)kCVPixelBufferCGBitmapContextCompatibilityKey: @YES,
            (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32ARGB),
            (__bridge NSString *)kCVPixelBufferWidthKey: @(width),
            (__bridge NSString *)kCVPixelBufferHeightKey: @(height),
        };
        st = CVPixelBufferCreate(NULL, (size_t)width, (size_t)height,
                                 kCVPixelFormatType_32ARGB,
                                 (__bridge CFDictionaryRef)attrs, &pb);
        if (st != kCVReturnSuccess || !pb) return NULL;
    }

    CVPixelBufferLockBaseAddress(pb, 0);
    void *base = CVPixelBufferGetBaseAddress(pb);
    size_t bpr = CVPixelBufferGetBytesPerRow(pb);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGBitmapInfo info = (CGBitmapInfo)(kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Big);
    CGContextRef ctx = CGBitmapContextCreate(base, (size_t)width, (size_t)height, 8, bpr, cs, info);
    CGColorSpaceRelease(cs);

    if (ctx) {
        CGContextSetRGBFillColor(ctx, 0.0, 0.0, 0.0, 1.0);
        CGContextFillRect(ctx, CGRectMake(0, 0, (CGFloat)width, (CGFloat)height));

        size_t iw = CGImageGetWidth(img);
        size_t ih = CGImageGetHeight(img);
        if (iw > 0 && ih > 0) {
            double sx = (double)width / (double)iw;
            double sy = (double)height / (double)ih;
            double scale = sx < sy ? sx : sy;
            double dw = (double)iw * scale;
            double dh = (double)ih * scale;
            double dx = ((double)width - dw) * 0.5;
            double dy = ((double)height - dh) * 0.5;
            CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
            CGContextDrawImage(ctx, CGRectMake(dx, dy, dw, dh), img);
        }
        CGContextRelease(ctx);
    }
    CVPixelBufferUnlockBaseAddress(pb, 0);
    return pb;
}

int32_t fb_media_stitch_mp4(
    const uint8_t *list_ptr,
    size_t list_len,
    const uint8_t *out_path_ptr,
    size_t out_path_len,
    double fps,
    double hold_sec,
    int32_t width,
    int32_t height,
    int32_t *out_frames,
    double *out_duration_s,
    uint8_t *out_err,
    size_t err_cap
) {
    if (out_frames) *out_frames = 0;
    if (out_duration_s) *out_duration_s = 0.0;
    if (out_err && err_cap > 0) out_err[0] = 0;

    @autoreleasepool {
        NSString *list_str = fb_nsstring(list_ptr, list_len);
        NSString *out_path = fb_nsstring(out_path_ptr, out_path_len);
        if (list_str.length == 0 || out_path.length == 0) {
            fb_write_str(out_err, err_cap, "missing image list or output path");
            return -1;
        }
        if (!fb_ensure_parent_dir(out_path)) {
            fb_write_str(out_err, err_cap, "failed to create output directory");
            return -1;
        }

        NSMutableArray<NSString *> *paths = [NSMutableArray array];
        for (NSString *raw in [list_str componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
            NSString *trimmed = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (trimmed.length > 0) [paths addObject:trimmed];
        }
        if (paths.count == 0) {
            fb_write_str(out_err, err_cap, "no input images to stitch");
            return -1;
        }

        int32_t w = width > 0 ? width : 1280;
        int32_t h = height > 0 ? height : 960;
        if (w % 2 != 0) w++;
        if (h % 2 != 0) h++;
        if (w < 16) w = 16;
        if (h < 16) h = 16;

        double safe_fps = (fps > 0.0 && isfinite(fps)) ? fps : 1.0;
        double frame_step = 1.0 / safe_fps;
        double per_img = (hold_sec > 0.0 && isfinite(hold_sec)) ? hold_sec : frame_step;

        NSString *tmp_path = [NSString stringWithFormat:@"%@.tmp.%d.mp4", out_path, (int)getpid()];
        unlink(tmp_path.UTF8String);
        NSURL *tmp_url = [NSURL fileURLWithPath:tmp_path];

        NSError *werr = nil;
        AVAssetWriter *writer = [[AVAssetWriter alloc] initWithURL:tmp_url fileType:AVFileTypeMPEG4 error:&werr];
        if (!writer) {
            fb_write_str(out_err, err_cap, werr ? werr.localizedDescription.UTF8String : "AVAssetWriter init failed");
            return -2;
        }

        NSDictionary *videoSettings = @{
            AVVideoCodecKey: AVVideoCodecTypeH264,
            AVVideoWidthKey: @(w),
            AVVideoHeightKey: @(h),
            AVVideoCompressionPropertiesKey: @{
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            },
        };
        AVAssetWriterInput *input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                                                       outputSettings:videoSettings];
        input.expectsMediaDataInRealTime = NO;

        NSDictionary *pbAttrs = @{
            (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32ARGB),
            (__bridge NSString *)kCVPixelBufferWidthKey: @(w),
            (__bridge NSString *)kCVPixelBufferHeightKey: @(h),
            (__bridge NSString *)kCVPixelBufferCGImageCompatibilityKey: @YES,
            (__bridge NSString *)kCVPixelBufferCGBitmapContextCompatibilityKey: @YES,
        };
        AVAssetWriterInputPixelBufferAdaptor *adaptor =
            [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:input
                                                                             sourcePixelBufferAttributes:pbAttrs];

        if (![writer canAddInput:input]) {
            fb_write_str(out_err, err_cap, "cannot add H.264 writer input");
            return -2;
        }
        [writer addInput:input];
        if (![writer startWriting]) {
            fb_write_str(out_err, err_cap,
                         writer.error ? writer.error.localizedDescription.UTF8String : "startWriting failed");
            return -3;
        }
        [writer startSessionAtSourceTime:kCMTimeZero];

        int32_t max_dim = w > h ? w : h;
        int32_t appended = 0;
        double cur_t = 0.0;

        for (NSString *imgPath in paths) {
            @autoreleasepool {
                CGImageRef img = fb_load_oriented_cgimage([NSURL fileURLWithPath:imgPath], max_dim);
                if (!img) continue;

                CVPixelBufferRef pb = fb_render_cgimage_to_pixelbuffer(adaptor.pixelBufferPool, img, w, h);
                CGImageRelease(img);
                if (!pb) continue;

                int32_t reps = (int32_t)llround(per_img * safe_fps);
                if (reps < 1) reps = 1;
                double img_end = cur_t + per_img;
                double sub_step = per_img / (double)reps;
                for (int32_t r = 0; r < reps; r++) {
                    int tries = 0;
                    while (!input.isReadyForMoreMediaData && writer.status == AVAssetWriterStatusWriting && tries < 5000) {
                        usleep(1000);
                        tries++;
                    }
                    if (writer.status != AVAssetWriterStatusWriting) {
                        break;
                    }
                    CMTime pts = CMTimeMakeWithSeconds(cur_t + sub_step * (double)r, 600);
                    if ([adaptor appendPixelBuffer:pb withPresentationTime:pts]) {
                        appended++;
                    }
                }
                CVPixelBufferRelease(pb);
                cur_t = img_end;
            }
        }

        if (appended == 0) {
            [writer cancelWriting];
            unlink(tmp_path.UTF8String);
            fb_write_str(out_err, err_cap, "no valid input images could be encoded");
            return -4;
        }

        [input markAsFinished];
        [writer endSessionAtSourceTime:CMTimeMakeWithSeconds(cur_t, 600)];

        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        [writer finishWritingWithCompletionHandler:^{
            dispatch_semaphore_signal(sem);
        }];
        dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);

        if (writer.status != AVAssetWriterStatusCompleted) {
            unlink(tmp_path.UTF8String);
            fb_write_str(out_err, err_cap,
                         writer.error ? writer.error.localizedDescription.UTF8String : "finishWriting failed");
            return -5;
        }

        if (rename(tmp_path.UTF8String, out_path.UTF8String) != 0) {
            unlink(tmp_path.UTF8String);
            fb_write_str(out_err, err_cap, "failed to finalize stitched mp4");
            return -6;
        }

        if (out_frames) *out_frames = appended;
        if (out_duration_s) *out_duration_s = cur_t;
        return 0;
    }
}

#else

int32_t fb_media_available(void) { return 0; }

int32_t fb_media_probe(
    const uint8_t *path_ptr, size_t path_len,
    double *out_duration_s, int32_t *out_width, int32_t *out_height,
    int32_t *out_has_video, int32_t *out_has_audio,
    uint8_t *out_vcodec, size_t vcodec_cap,
    uint8_t *out_acodec, size_t acodec_cap
) {
    return -1;
}

int32_t fb_media_extract_frames(
    const uint8_t *path_ptr, size_t path_len,
    const uint8_t *out_dir_ptr, size_t out_dir_len,
    int32_t count, int32_t max_dim, int32_t quality,
    double *out_duration_s, int32_t *out_count,
    uint8_t *out_err, size_t err_cap
) {
    fb_write_str(out_err, err_cap, "AVFoundation media shim unavailable on this platform");
    return -1;
}

int32_t fb_media_extract_single_frame(
    const uint8_t *path_ptr, size_t path_len,
    const uint8_t *out_path_ptr, size_t out_path_len,
    double timestamp_s, int32_t max_dim, int32_t quality,
    uint8_t *out_err, size_t err_cap
) {
    fb_write_str(out_err, err_cap, "AVFoundation media shim unavailable on this platform");
    return -1;
}

int32_t fb_media_extract_audio_wav(
    const uint8_t *path_ptr, size_t path_len,
    const uint8_t *out_wav_ptr, size_t out_wav_len,
    int32_t sample_rate, int32_t channels, double max_sec,
    uint64_t *out_bytes, double *out_duration_s,
    uint8_t *out_err, size_t err_cap
) {
    fb_write_str(out_err, err_cap, "AVFoundation media shim unavailable on this platform");
    return -1;
}

int32_t fb_media_convert_image(
    const uint8_t *in_path_ptr, size_t in_path_len,
    const uint8_t *out_path_ptr, size_t out_path_len,
    int32_t max_dim, int32_t quality,
    int32_t *out_w, int32_t *out_h, uint64_t *out_bytes,
    uint8_t *out_err, size_t err_cap
) {
    fb_write_str(out_err, err_cap, "AVFoundation media shim unavailable on this platform");
    return -1;
}

int32_t fb_media_stitch_mp4(
    const uint8_t *list_ptr, size_t list_len,
    const uint8_t *out_path_ptr, size_t out_path_len,
    double fps, double hold_sec, int32_t width, int32_t height,
    int32_t *out_frames, double *out_duration_s,
    uint8_t *out_err, size_t err_cap
) {
    fb_write_str(out_err, err_cap, "AVFoundation media shim unavailable on this platform");
    return -1;
}

#endif
