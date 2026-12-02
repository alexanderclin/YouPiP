// PiPSubtitles.x — fork addition: burn the currently selected YouTube
// captions into the video frames that reach the system Picture-in-Picture
// window.
//
// Why burn-in, and why this is the only viable iOS path:
// YouTube's modern player renders video through an AVSampleBufferDisplayLayer
// (see MLPIPController.HAMPlayerView.displayLayer). The system PiP window
// shows *only* that layer's frames; YouTube's own caption overlay view is not
// part of the PiP window, so un-hiding it (the Android Morphe approach) cannot
// work here. PoomSmart said the same in YouPiP issue #82: "Not the same story
// with AVSampleBufferDisplayLayer". The Legacy PiP path (AVPlayerLayer) is
// untouched by this file.
//
// How it works, in three parts:
//  1. Caption snapshot (main thread only): the caption view controller's
//     _currentCaptions (MLFormat3Captions, the same KVC path PoomSmart's
//     YouGetCaption uses) is enumerated into an immutable (start, end, text)
//     snapshot, refreshed throttled from viewDidLayoutSubviews and from a
//     0.25s timer while PiP is active. A scan of the caption view's UILabels
//     is kept as a fallback text, because sample-buffer presentation
//     timestamps may not line up exactly with caption start/end times on
//     every YouTube version / seek / live edge.
//  2. PiP-active tracking: set from AVPictureInPictureController
//     start/stop. Delegate callbacks and MLPIPController activation are
//     deliberately NOT hooked, so YouTube's own PiP bookkeeping (already
//     hooked by Tweak.x) is never double-wrapped by this file.
//  3. Frame burn-in (decoder thread): AVSampleBufferDisplayLayer
//     -enqueueSampleBuffer: is hooked. Only when PiP is active, the toggle
//     is on, and a caption covers the frame's presentation time (or the
//     fallback label text is fresh) is a copy of the pixel buffer made, the
//     caption strip blended into the bottom of the copy, and a new sample
//     buffer built from the copy enqueued instead. Every other frame, and
//     every failure, passes the original buffer through untouched. No frame
//     is ever dropped by this code.
//
// Limitations, stated plainly (see SUBTITLES.md for the full list):
//  - UNTESTED ON DEVICE. Header names/ivars are from PoomSmart's
//    YouTubeHeader (Nov 2026 dump); they may have drifted for the YouTube
//    version actually installed. If _currentCaptions / _captionOverlayViewController
//    no longer exist, the snapshot stays empty and PiP behaves exactly as
//    upstream YouPiP — captions simply do not appear.
//  - Only 8-bit 420YpCbCr bi-planar (NV12) and 32BGRA pixel buffers are
//    composited. 10-bit / HDR formats pass through unmodified rather than
//    risk corrupting the frame.
//  - Copying + blending every captioned frame costs CPU; it only happens
//    while PiP is active and a caption is on screen.

#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <UIKit/UIKit.h>
#import <YouTubeHeader/HAMSBDLSampleBufferRenderingView.h>
#import <YouTubeHeader/MLCaption.h>
#import <YouTubeHeader/MLCaptionSegment.h>
#import <YouTubeHeader/MLFormat3Captions.h>
#import <YouTubeHeader/MLPIPController.h>
#import <YouTubeHeader/MLPIPControllerImpl.h>
#import <YouTubeHeader/YTFormat3CaptionViewController.h>
#import <YouTubeHeader/YTInterval.h>
#import <YouTubeHeader/YTIntervalTree.h>
#import <YouTubeHeader/YTMainAppVideoPlayerOverlayViewController.h>
#import "Header.h"

extern BOOL TweakEnabled();
extern BOOL LegacyPiP();

BOOL PiPSubtitlesEnabled() {
    return [[NSUserDefaults standardUserDefaults] boolForKey:PiPSubtitlesKey];
}

// ---------------------------------------------------------------- state ---

static volatile BOOL PiPSub_PiPActive = NO;
static NSObject *PiPSub_Lock; // guards snapshot/fallback state; created in %ctor
static NSObject *PiPSub_OverlayLock; // guards the rendered-strip cache; created in %ctor
static __weak id PiPSub_CaptionVC; // YTFormat3CaptionViewController
static NSArray<NSDictionary *> *PiPSub_Snapshot; // @{@"start":NSNumber, @"end":NSNumber, @"text":NSString}
static NSString *PiPSub_FallbackText;
static NSTimeInterval PiPSub_FallbackAt;
static NSTimeInterval PiPSub_LastRefresh;
static NSTimer *PiPSub_RefreshTimer;

// Rendered caption strip cache: re-rendered only when text/size changes.
static NSString *PiPSub_CachedText;
static size_t PiPSub_CachedWidth;
static size_t PiPSub_CachedHeight;
static uint8_t *PiPSub_CachedRGBA; // premultiplied RGBA, stripW x stripH
static size_t PiPSub_CachedStripW;
static size_t PiPSub_CachedStripH;

static void PiPSub_RefreshSnapshot(void); // main thread only

// ------------------------------------------------------- caption snapshot ---

static NSString *PiPSub_JoinSegments(NSArray<MLCaptionSegment *> *segments) {
    NSMutableString *out = [NSMutableString string];
    for (MLCaptionSegment *segment in segments) {
        NSString *text = nil;
        @try { text = [segment text]; } @catch (id ex) { text = nil; }
        if (text.length) [out appendString:text];
    }
    // Format3 segments are word pieces; collapse runs of whitespace and trim.
    NSArray<NSString *> *parts = [[out componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]];
    return [parts componentsJoinedByString:@" "];
}

static NSString *PiPSub_ScanLabelText(UIView *view, NSInteger depth) {
    if (!view || depth > 4) return nil;
    NSString *best = nil;
    if ([view isKindOfClass:[UILabel class]]) {
        NSString *text = ((UILabel *)view).text;
        if (text.length > 0) {
            NSString *trimmed = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (trimmed.length > 0) best = trimmed;
        }
    }
    for (UIView *subview in view.subviews) {
        NSString *candidate = PiPSub_ScanLabelText(subview, depth + 1);
        if (candidate.length > (best ? best.length : 0)) best = candidate;
    }
    return best;
}

static void PiPSub_RefreshSnapshot(void) {
    if (![NSThread isMainThread]) return;
    id vc = PiPSub_CaptionVC;
    if (!vc) return;
    MLFormat3Captions *captions = nil;
    @try { captions = [vc valueForKey:@"_currentCaptions"]; } @catch (id ex) { captions = nil; }
    // Defensive enabled check (KVC-only in the 15.x class dump, absent
    // from the current PoomSmart header — unverified on YouTube 21.x):
    // if YouTube itself says captions are hidden, do not burn anything,
    // even if a stale _currentCaptions object is still populated.
    BOOL captionsHidden = NO;
    @try {
        id hiddenValue = [vc valueForKey:@"_captionsHidden"];
        if ([hiddenValue isKindOfClass:[NSNumber class]]) captionsHidden = [hiddenValue boolValue];
    } @catch (id ex) { captionsHidden = NO; }
    if (captionsHidden) {
        @synchronized (PiPSub_Lock) {
            PiPSub_Snapshot = @[];
            PiPSub_FallbackText = nil;
            PiPSub_LastRefresh = [NSDate timeIntervalSinceReferenceDate];
        }
        return;
    }
    NSMutableArray<NSDictionary *> *snapshot = [NSMutableArray array];
    if (captions) {
        YTIntervalTree *tree = nil;
        @try { tree = [captions captions]; } @catch (id ex) { tree = nil; }
        if (tree) {
            @try {
                [tree enumerateAllIntervalsWithBlock:^(YTInterval *interval) {
                    MLCaption *caption = (MLCaption *)interval;
                    CGFloat start = 0, end = 0;
                    NSString *text = nil;
                    @try {
                        start = [caption startTime];
                        end = [caption endTime];
                        text = PiPSub_JoinSegments([caption segments]);
                    } @catch (id ex) { text = nil; }
                    if (text.length > 0 && end > start) {
                        [snapshot addObject:@{@"start": @(start), @"end": @(end), @"text": text}];
                    }
                }];
            } @catch (id ex) { /* keep whatever was collected; pass-through below */ }
        }
    }
    [snapshot sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"start"] compare:b[@"start"]];
    }];
    NSString *labelText = nil;
    @try { labelText = PiPSub_ScanLabelText([vc view], 0); } @catch (id ex) { labelText = nil; }
    // _visibleCaptions is the set YouTube itself computed as visible at the
    // current media time (15.x dump only; unverified on 21.x). When present
    // it is timing-correct by construction, so prefer it over the label scan.
    NSString *visibleText = nil;
    @try {
        NSSet *visible = [vc valueForKey:@"_visibleCaptions"];
        if ([visible isKindOfClass:[NSSet class]] && visible.count > 0) {
            NSMutableString *joined = [NSMutableString string];
            for (id item in visible) {
                NSString *piece = nil;
                @try { piece = PiPSub_JoinSegments([(MLCaption *)item segments]); } @catch (id ex) { piece = nil; }
                if (piece.length > 0) {
                    if (joined.length > 0) [joined appendString:@" "];
                    [joined appendString:piece];
                }
            }
            if (joined.length > 0) visibleText = [joined copy];
        }
    } @catch (id ex) { visibleText = nil; }
    @synchronized (PiPSub_Lock) {
        PiPSub_Snapshot = [snapshot copy];
        NSString *fallback = visibleText.length > 0 ? visibleText : labelText;
        if (fallback.length > 0) {
            PiPSub_FallbackText = fallback;
            PiPSub_FallbackAt = [NSDate timeIntervalSinceReferenceDate];
        }
        PiPSub_LastRefresh = [NSDate timeIntervalSinceReferenceDate];
    }
}

static void PiPSub_MaybeRefreshSnapshotThrottled(void) {
    if (![NSThread isMainThread]) return;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    NSTimeInterval last = 0;
    @synchronized (PiPSub_Lock) { last = PiPSub_LastRefresh; }
    if (now - last < 0.25) return;
    PiPSub_RefreshSnapshot();
}

static void PiPSub_NoteCaptionController(id vc) {
    if (!vc) return;
    @synchronized (PiPSub_Lock) {
        if (PiPSub_CaptionVC != vc) {
            PiPSub_CaptionVC = vc;
            PiPSub_Snapshot = nil;
            PiPSub_FallbackText = nil;
        }
    }
    if ([NSThread isMainThread]) PiPSub_RefreshSnapshot();
    else dispatch_async(dispatch_get_main_queue(), ^{ PiPSub_RefreshSnapshot(); });
}

static void PiPSub_StartRefreshTimer(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ PiPSub_StartRefreshTimer(); });
        return;
    }
    [PiPSub_RefreshTimer invalidate];
    PiPSub_RefreshTimer = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *timer) {
        if (!PiPSub_PiPActive) { [timer invalidate]; PiPSub_RefreshTimer = nil; return; }
        PiPSub_RefreshSnapshot();
    }];
}

static void PiPSub_StopRefreshTimer(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ PiPSub_StopRefreshTimer(); });
        return;
    }
    [PiPSub_RefreshTimer invalidate];
    PiPSub_RefreshTimer = nil;
}

static NSString *PiPSub_CaptionTextForTime(CFTimeInterval t) {
    NSArray<NSDictionary *> *snapshot = nil;
    NSString *fallback = nil;
    NSTimeInterval fallbackAt = 0;
    @synchronized (PiPSub_Lock) {
        snapshot = PiPSub_Snapshot;
        fallback = PiPSub_FallbackText;
        fallbackAt = PiPSub_FallbackAt;
    }
    for (NSDictionary *entry in snapshot) {
        CFTimeInterval start = [entry[@"start"] doubleValue];
        CFTimeInterval end = [entry[@"end"] doubleValue];
        // Small tolerance for PTS / caption-boundary rounding.
        if (t + 0.05 >= start && t < end + 0.05) return entry[@"text"];
    }
    // Fallback: whatever YouTube is currently displaying inline. Only fresh
    // label reads count, so a stale caption cannot linger in PiP.
    if (fallback.length > 0 && [NSDate timeIntervalSinceReferenceDate] - fallbackAt < 1.0) {
        return fallback;
    }
    return nil;
}

// ------------------------------------------------------------ strip render ---

// Renders `text` into a premultiplied-RGBA strip `stripW` x `stripH`.
// Cached; the caller must hold PiPSub_OverlayLock for the whole time the
// returned buffer is used. Returns NULL on failure.
static const uint8_t *PiPSub_OverlayForText(NSString *text, size_t frameW, size_t frameH, size_t *outStripH) {
    size_t stripH = frameH / 5;
    if (stripH < 44) stripH = 44;
    if (stripH > 220) stripH = 220;
    if (outStripH) *outStripH = stripH;
    if ([text isEqualToString:PiPSub_CachedText] && PiPSub_CachedWidth == frameW && PiPSub_CachedHeight == frameH && PiPSub_CachedRGBA) {
        return PiPSub_CachedRGBA;
    }
    free(PiPSub_CachedRGBA);
    PiPSub_CachedRGBA = NULL;
    PiPSub_CachedText = nil;

    size_t stripW = frameW;
    uint8_t *rgba = calloc(stripW * stripH, 4);
    if (!rgba) return NULL;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(rgba, stripW, stripH, 8, stripW * 4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    if (!ctx) { free(rgba); return NULL; }

    // Semi-transparent pill behind the text, inset from the frame edges.
    CGFloat padX = MAX(12, (CGFloat)frameW * 0.04);
    CGFloat padY = MAX(6, (CGFloat)stripH * 0.08);
    CGRect pill = CGRectMake(padX, padY, (CGFloat)stripW - padX * 2, (CGFloat)stripH - padY * 2);
    UIGraphicsPushContext(ctx);
    @try {
        UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:pill cornerRadius:12];
        [[UIColor colorWithWhite:0 alpha:0.65] setFill];
        [path fill];

        // Shrink the font until the text fits in two lines inside the pill.
        CGFloat fontSize = MAX(20, (CGFloat)frameH / 18.0);
        NSShadow *shadow = [[NSShadow alloc] init];
        shadow.shadowColor = [UIColor colorWithWhite:0 alpha:0.8];
        shadow.shadowOffset = CGSizeMake(0, 1);
        shadow.shadowBlurRadius = 3;
        NSAttributedString *attr = nil;
        for (int attempt = 0; attempt < 5; attempt++) {
            UIFont *font = [UIFont boldSystemFontOfSize:fontSize];
            NSMutableParagraphStyle *style = [[NSMutableParagraphStyle alloc] init];
            style.alignment = NSTextAlignmentCenter;
            style.lineBreakMode = NSLineBreakByWordWrapping;
            NSDictionary *attrs = @{
                NSFontAttributeName: font,
                NSForegroundColorAttributeName: [UIColor whiteColor],
                NSParagraphStyleAttributeName: style,
                NSShadowAttributeName: shadow,
            };
            attr = [[NSAttributedString alloc] initWithString:text attributes:attrs];
            CGRect bounds = [attr boundingRectWithSize:CGSizeMake(pill.size.width - 24, CGFLOAT_MAX)
                                               options:NSStringDrawingUsesLineFragmentOrigin
                                               context:nil];
            if (bounds.size.height <= pill.size.height - 12 || fontSize <= 14) break;
            fontSize *= 0.85;
        }
        CGRect textRect = CGRectInset(pill, 12, 6);
        [attr drawWithRect:textRect options:NSStringDrawingUsesLineFragmentOrigin context:nil];
    } @catch (id ex) {
        UIGraphicsPopContext();
        CGContextRelease(ctx);
        free(rgba);
        return NULL;
    }
    UIGraphicsPopContext();
    CGContextRelease(ctx);

    PiPSub_CachedRGBA = rgba;
    PiPSub_CachedText = [text copy];
    PiPSub_CachedWidth = frameW;
    PiPSub_CachedHeight = frameH;
    PiPSub_CachedStripW = stripW;
    PiPSub_CachedStripH = stripH;
    return rgba;
}

// --------------------------------------------------------------- blending ---

static void PiPSub_BlendBGRA(uint8_t *dst, size_t dstStride, const uint8_t *overlay, size_t stripW, size_t stripH) {
    // dst is BGRA, overlay is premultiplied RGBA.
    for (size_t y = 0; y < stripH; y++) {
        uint8_t *row = dst + y * dstStride;
        const uint8_t *orow = overlay + y * stripW * 4;
        for (size_t x = 0; x < stripW; x++) {
            const uint8_t *src = orow + x * 4;
            uint8_t a = src[3];
            if (a == 0) continue;
            uint8_t *px = row + x * 4;
            if (a == 255) { px[0] = src[2]; px[1] = src[1]; px[2] = src[0]; px[3] = 255; continue; }
            // out = src(premultiplied) + dst * (1 - a)
            px[0] = (uint8_t)(src[2] + px[0] * (255 - a) / 255);
            px[1] = (uint8_t)(src[1] + px[1] * (255 - a) / 255);
            px[2] = (uint8_t)(src[0] + px[2] * (255 - a) / 255);
            px[3] = 255;
        }
    }
}

static void PiPSub_BlendNV12(uint8_t *yPlane, size_t yStride, uint8_t *uvPlane, size_t uvStride,
                              BOOL fullRange, const uint8_t *overlay, size_t stripW, size_t stripH) {
    // Overlay RGB -> YCbCr per strip pixel; blend luma into the Y plane and
    // chroma into the shared 2x2 UV sample. Approximate and confined to the
    // strip, which is all this feature ever touches.
    const int yBlack = fullRange ? 0 : 16;
    const int yWhite = fullRange ? 255 : 235;
    for (size_t y = 0; y < stripH; y++) {
        uint8_t *yRow = yPlane + y * yStride;
        uint8_t *uvRow = uvPlane + (y / 2) * uvStride;
        const uint8_t *orow = overlay + y * stripW * 4;
        for (size_t x = 0; x < stripW; x++) {
            const uint8_t *src = orow + x * 4;
            uint8_t a = src[3];
            if (a == 0) continue;
            float af = a / 255.0f;
            float r = src[0], g = src[1], b = src[2];
            // src is premultiplied: un-premultiply for the colour conversion,
            // guarding the fully-transparent case already skipped above.
            if (a < 255) { r /= af; g /= af; b /= af; }
            float yf = 0.299f * r + 0.587f * g + 0.114f * b;
            float cbf = 128.0f + (-0.168736f * r - 0.331264f * g + 0.5f * b);
            float crf = 128.0f + (0.5f * r - 0.418688f * g - 0.081312f * b);
            int yVal = fullRange ? (int)yf : yBlack + (int)(yf * (yWhite - yBlack) / 255.0f);
            int cbVal = (int)cbf, crVal = (int)crf;
            yVal = MAX(0, MIN(255, yVal));
            cbVal = MAX(0, MIN(255, cbVal));
            crVal = MAX(0, MIN(255, crVal));
            uint8_t *yp = yRow + x;
            *yp = (uint8_t)(yVal * af + *yp * (1.0f - af));
            uint8_t *uvp = uvRow + (x & ~((size_t)1));
            uvp[0] = (uint8_t)(cbVal * af + uvp[0] * (1.0f - af));
            uvp[1] = (uint8_t)(crVal * af + uvp[1] * (1.0f - af));
        }
    }
}

// Returns a new, retained CMSampleBufferRef with the caption burned in, or
// NULL to pass the original through. Never throws.
static CMSampleBufferRef PiPSub_BurnCaption(CMSampleBufferRef sampleBuffer) {
    if (!sampleBuffer) return NULL;
    CVImageBufferRef imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!imageBuffer) return NULL;
    CMFormatDescriptionRef formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer);
    if (!formatDesc || CMFormatDescriptionGetMediaType(formatDesc) != kCMMediaType_Video) return NULL;
    size_t width = CVPixelBufferGetWidth(imageBuffer);
    size_t height = CVPixelBufferGetHeight(imageBuffer);
    if (width == 0 || height == 0) return NULL;

    CMTime pts = CMSampleBufferGetOutputPresentationTimeStamp(sampleBuffer);
    if (CMTIME_IS_INVALID(pts) || CMTIME_IS_INDEFINITE(pts)) return NULL;
    NSString *text = PiPSub_CaptionTextForTime(CMTimeGetSeconds(pts));
    if (!text.length) return NULL;

    OSType pixelFormat = CVPixelBufferGetPixelFormatType(imageBuffer);
    BOOL isNV12 = (pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                   pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange);
    BOOL isBGRA = (pixelFormat == kCVPixelFormatType_32BGRA);
    if (!isNV12 && !isBGRA) return NULL; // 10-bit/HDR and anything else: pass through.

    CVPixelBufferRef newBuffer = NULL;
    // IOSurface-backed: AVSampleBufferDisplayLayer expects buffers that
    // wrap an IOSurface; a plain CVPixelBufferCreate with NULL attributes
    // may be rejected or copied. Also propagate the source pixel-buffer
    // attachments (YCbCr matrix / transfer / primaries / range) so colours
    // do not shift on the copy.
    CFMutableDictionaryRef pbAttrs = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDictionaryRef emptyDict = CFDictionaryCreate(kCFAllocatorDefault, NULL, NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (pbAttrs && emptyDict) CFDictionarySetValue(pbAttrs, kCVPixelBufferIOSurfacePropertiesKey, emptyDict);
    if (emptyDict) CFRelease(emptyDict);
    OSStatus status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, pixelFormat, pbAttrs, &newBuffer);
    if (pbAttrs) CFRelease(pbAttrs);
    if (status != kCVReturnSuccess || !newBuffer) return NULL;
    @try {
        CFDictionaryRef pbAttachments = CVBufferCopyAttachments(imageBuffer, kCVAttachmentMode_ShouldPropagate);
        if (pbAttachments) {
            CVBufferSetAttachments(newBuffer, pbAttachments, kCVAttachmentMode_ShouldPropagate);
            CFRelease(pbAttachments);
        }
    } @catch (id ex) { /* pixel-buffer attachments are best-effort */ }

    size_t stripH = 0;
    const uint8_t *overlay = NULL;
    @synchronized (PiPSub_OverlayLock) {
        overlay = PiPSub_OverlayForText(text, width, height, &stripH);
        // The cached overlay buffer is owned by the cache and must not be
        // freed here. Enqueue to a sample-buffer display layer is treated
        // as serial (as in YouTube's HAM renderer); a concurrent enqueue
        // thread could race the cache replacement, so this is a documented
        // v1 assumption, not a guarantee — see SUBTITLES.md.
    }
    if (!overlay || stripH == 0) { CVPixelBufferRelease(newBuffer); return NULL; }

    CVReturn lockSrc = CVPixelBufferLockBaseAddress(imageBuffer, kCVPixelBufferLock_ReadOnly);
    CVReturn lockDst = CVPixelBufferLockBaseAddress(newBuffer, 0);
    if (lockSrc != kCVReturnSuccess || lockDst != kCVReturnSuccess) {
        if (lockSrc == kCVReturnSuccess) CVPixelBufferUnlockBaseAddress(imageBuffer, kCVPixelBufferLock_ReadOnly);
        if (lockDst == kCVReturnSuccess) CVPixelBufferUnlockBaseAddress(newBuffer, 0);
        CVPixelBufferRelease(newBuffer);
        return NULL;
    }
    @try {
        size_t planeCount = CVPixelBufferGetPlaneCount(imageBuffer);
        if (planeCount == 0) {
            // Single-plane (BGRA): one row-wise copy.
            uint8_t *srcBase = CVPixelBufferGetBaseAddress(imageBuffer);
            uint8_t *dstBase = CVPixelBufferGetBaseAddress(newBuffer);
            size_t srcStride = CVPixelBufferGetBytesPerRow(imageBuffer);
            size_t dstStride = CVPixelBufferGetBytesPerRow(newBuffer);
            size_t rowBytes = MIN(srcStride, dstStride);
            for (size_t y = 0; y < height; y++) {
                memcpy(dstBase + y * dstStride, srcBase + y * srcStride, rowBytes);
            }
            size_t stripTop = height > stripH ? height - stripH : 0;
            PiPSub_BlendBGRA(dstBase + stripTop * dstStride, dstStride, overlay, width, stripH);
        } else if (planeCount >= 2) {
            // Bi-planar NV12: plane 0 = Y, plane 1 = interleaved CbCr.
            for (size_t p = 0; p < planeCount; p++) {
                uint8_t *srcBase = CVPixelBufferGetBaseAddressOfPlane(imageBuffer, p);
                uint8_t *dstBase = CVPixelBufferGetBaseAddressOfPlane(newBuffer, p);
                size_t srcStride = CVPixelBufferGetBytesPerRowOfPlane(imageBuffer, p);
                size_t dstStride = CVPixelBufferGetBytesPerRowOfPlane(newBuffer, p);
                size_t planeH = CVPixelBufferGetHeightOfPlane(imageBuffer, p);
                size_t rowBytes = MIN(srcStride, dstStride);
                for (size_t y = 0; y < planeH; y++) {
                    memcpy(dstBase + y * dstStride, srcBase + y * srcStride, rowBytes);
                }
            }
            uint8_t *yBase = CVPixelBufferGetBaseAddressOfPlane(newBuffer, 0);
            uint8_t *uvBase = CVPixelBufferGetBaseAddressOfPlane(newBuffer, 1);
            size_t yStride = CVPixelBufferGetBytesPerRowOfPlane(newBuffer, 0);
            size_t uvStride = CVPixelBufferGetBytesPerRowOfPlane(newBuffer, 1);
            size_t stripTop = height > stripH ? height - stripH : 0;
            BOOL fullRange = (pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange);
            PiPSub_BlendNV12(yBase + stripTop * yStride, yStride, uvBase + (stripTop / 2) * uvStride, uvStride,
                             fullRange, overlay, width, stripH);
        } else {
            CVPixelBufferUnlockBaseAddress(imageBuffer, kCVPixelBufferLock_ReadOnly);
            CVPixelBufferUnlockBaseAddress(newBuffer, 0);
            CVPixelBufferRelease(newBuffer);
            return NULL;
        }
    } @catch (id ex) {
        CVPixelBufferUnlockBaseAddress(imageBuffer, kCVPixelBufferLock_ReadOnly);
        CVPixelBufferUnlockBaseAddress(newBuffer, 0);
        CVPixelBufferRelease(newBuffer);
        return NULL;
    }
    CVPixelBufferUnlockBaseAddress(imageBuffer, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(newBuffer, 0);

    CMSampleTimingInfo timing;
    timing.duration = CMSampleBufferGetDuration(sampleBuffer);
    timing.presentationTimeStamp = pts;
    timing.decodeTimeStamp = CMSampleBufferGetDecodeTimeStamp(sampleBuffer);
    CMSampleBufferRef newSampleBuffer = NULL;
    status = CMSampleBufferCreateForImageBuffer(kCFAllocatorDefault, newBuffer, true, NULL, NULL,
                                                formatDesc, &timing, &newSampleBuffer);
    CVPixelBufferRelease(newBuffer);
    if (status != noErr || !newSampleBuffer) return NULL;
    // Preserve sample-buffer attachments (e.g. display / HDR signalling)
    // when the original carried any.
    @try {
        CFDictionaryRef attachments = CMCopyDictionaryOfAttachments(kCFAllocatorDefault, sampleBuffer, kCMAttachmentMode_ShouldPropagate);
        if (attachments) {
            CMSetAttachments(newSampleBuffer, attachments, kCMAttachmentMode_ShouldPropagate);
            CFRelease(attachments);
        }
    } @catch (id ex) { /* attachments are best-effort; the frame is still valid */ }
    return newSampleBuffer; // retained; caller CFReleases after enqueue
}

// ----------------------------------------------------------------- hooks ---

%group PiPSubtitles

%hook AVSampleBufferDisplayLayer

- (void)enqueueSampleBuffer:(CMSampleBufferRef)sampleBuffer {
    if (!PiPSubtitlesEnabled() || !PiPSub_PiPActive || LegacyPiP()) {
        %orig;
        return;
    }
    CMSampleBufferRef burned = NULL;
    @try { burned = PiPSub_BurnCaption(sampleBuffer); } @catch (id ex) { burned = NULL; }
    if (burned) {
        %orig(burned);
        CFRelease(burned);
    } else {
        %orig;
    }
}

%end

%hook AVPictureInPictureController

- (void)startPictureInPicture {
    %orig;
    PiPSub_PiPActive = YES;
    PiPSub_StartRefreshTimer();
}

- (void)stopPictureInPicture {
    %orig;
    PiPSub_PiPActive = NO;
    PiPSub_StopRefreshTimer();
}

%end

%hook YTFormat3CaptionViewController

- (void)viewDidLoad {
    %orig;
    PiPSub_NoteCaptionController(self);
}

- (void)viewDidLayoutSubviews {
    %orig;
    PiPSub_MaybeRefreshSnapshotThrottled();
}

%end

%hook YTMainAppVideoPlayerOverlayViewController

- (void)viewDidLoad {
    %orig;
    @try {
        id cvc = [self valueForKey:@"_captionOverlayViewController"];
        if (cvc) PiPSub_NoteCaptionController(cvc);
    } @catch (id ex) {}
}

%end

%end

%ctor {
    PiPSub_Lock = [[NSObject alloc] init];
    PiPSub_OverlayLock = [[NSObject alloc] init];
    [[NSUserDefaults standardUserDefaults] registerDefaults:@{
        PiPSubtitlesKey: @YES,
    }];
    if (!TweakEnabled()) return;
    %init(PiPSubtitles);
}
