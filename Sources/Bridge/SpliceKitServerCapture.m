//
//  SpliceKitServerCapture.m
//  SpliceKit - Screenshots of the Viewer, the timeline and the inspector, rendered from
//  FCP's own views (with flat-frame detection for the Viewer).
//

#import "SpliceKit.h"
#import "SpliceKitServerHandlers.h"
#import "SpliceKitServerInternal.h"
#import <os/lock.h>
#import <QuartzCore/QuartzCore.h>

// Final Cut Pro's main window: a PEWindow. [NSApp mainWindow] is nil while FCP is in
// the background, or one of SpliceKit's own windows when that has focus, and the
// fallback used to take the widest visible window: SpliceKit's Sections bar is a
// borderless child panel a few points wider than the main window, so with it shown
// every capture came back as a 24-pixel strip. So: the main window if it is FCP's,
// else the largest visible PEWindow, else the largest visible top-level window that
// is not a panel.
static NSWindow *SpliceKit_captureMainWindow(void) {
    Class feWindowClass = objc_getClass("PEWindow");
    NSWindow *mainWindow = [NSApp mainWindow];
    if (mainWindow && feWindowClass && [mainWindow isKindOfClass:feWindowClass]) return mainWindow;
    NSWindow *bestFCP = nil, *bestOther = nil;
    CGFloat bestFCPArea = 0, bestOtherArea = 0;
    for (NSWindow *w in [NSApp windows]) {
        if (![w isVisible] || w.parentWindow || [w isKindOfClass:[NSPanel class]]) continue;
        CGFloat area = w.frame.size.width * w.frame.size.height;
        if (feWindowClass && [w isKindOfClass:feWindowClass]) {
            if (area > bestFCPArea) { bestFCPArea = area; bestFCP = w; }
        } else if (area > bestOtherArea) {
            bestOtherArea = area; bestOther = w;
        }
    }
    return bestFCP ?: (mainWindow ?: bestOther);
}

// One of Final Cut Pro's own windows, as composited on screen, Metal content (Viewer,
// timeline) included. CGWindowListCreateImage is deprecated in favour of
// ScreenCaptureKit, but that needs the Screen Recording permission and is asynchronous,
// while this, for the app's own windows, needs neither and still works (macOS 27.2,
// FCP 12.4). NSView's cacheDisplayInRect: is no substitute: it leaves Metal views blank.
// The one call lives here so moving to ScreenCaptureKit later is a single change.
static CGImageRef SpliceKit_captureOwnWindow(CGWindowID windowID) CF_RETURNS_RETAINED {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return CGWindowListCreateImage(CGRectNull, kCGWindowListOptionIncludingWindow, windowID,
                                   kCGWindowImageBoundsIgnoreFraming | kCGWindowImageNominalResolution);
#pragma clang diagnostic pop
}

#pragma mark - Capture Viewer Screenshot

static NSView *SpliceKit_findPlayerViewForCapture(NSWindow *mainWindow,
                                                  NSString *requestedViewer,
                                                  NSMutableDictionary *debugInfo) {
    Class playerViewClass = objc_getClass("FFPlayerView");
    if (!playerViewClass || !mainWindow.contentView) return nil;

    NSString *viewer = [requestedViewer isKindOfClass:[NSString class]]
        ? requestedViewer.lowercaseString
        : @"largest";
    BOOL wants360 = [viewer isEqualToString:@"360"] || [viewer isEqualToString:@"native360"];
    BOOL wantsNormal = [viewer isEqualToString:@"normal"] || [viewer isEqualToString:@"flat"];

    if (wants360 || wantsNormal) {
        @try {
            id editorContainer = SpliceKit_getEditorContainer();
            SEL targetModulesSel = NSSelectorFromString(@"targetModules");
            SEL playerModulesSel = NSSelectorFromString(@"playerModules");
            SEL videoModuleSel = NSSelectorFromString(@"videoModule");
            SEL playerViewSel = NSSelectorFromString(@"playerView");
            SEL is360ViewerSel = NSSelectorFromString(@"is360Viewer");

            id targetModules = (editorContainer && [editorContainer respondsToSelector:targetModulesSel])
                ? ((id (*)(id, SEL))objc_msgSend)(editorContainer, targetModulesSel)
                : nil;

            if ([targetModules isKindOfClass:[NSArray class]]) {
                for (id module in (NSArray *)targetModules) {
                    if (![module respondsToSelector:playerModulesSel]) continue;
                    id playerModules = ((id (*)(id, SEL))objc_msgSend)(module, playerModulesSel);
                    if (![playerModules isKindOfClass:[NSArray class]]) continue;

                    for (id playerModule in (NSArray *)playerModules) {
                        id videoModule = ([playerModule respondsToSelector:videoModuleSel])
                            ? ((id (*)(id, SEL))objc_msgSend)(playerModule, videoModuleSel)
                            : nil;
                        if (!videoModule || ![videoModule respondsToSelector:is360ViewerSel]) continue;

                        BOOL is360Viewer = ((BOOL (*)(id, SEL))objc_msgSend)(videoModule, is360ViewerSel);
                        if ((wants360 && !is360Viewer) || (wantsNormal && is360Viewer)) continue;

                        NSView *playerView = nil;
                        if ([videoModule respondsToSelector:playerViewSel]) {
                            playerView = ((id (*)(id, SEL))objc_msgSend)(videoModule, playerViewSel);
                        }
                        if (!playerView && [playerModule respondsToSelector:playerViewSel]) {
                            playerView = ((id (*)(id, SEL))objc_msgSend)(playerModule, playerViewSel);
                        }
                        if (![playerView isKindOfClass:playerViewClass] || playerView.window != mainWindow) {
                            continue;
                        }

                        if (debugInfo) {
                            debugInfo[@"selectedViewer"] = wants360 ? @"360" : @"normal";
                            debugInfo[@"selectedViewClass"] = NSStringFromClass(playerView.class) ?: @"";
                            debugInfo[@"selectedVideoClass"] = NSStringFromClass([videoModule class]) ?: @"";
                        }
                        return playerView;
                    }
                }
            }
        } @catch (NSException *exception) {
            if (debugInfo) {
                debugInfo[@"selectorError"] = exception.reason ?: exception.name ?: @"unknown exception";
            }
        }

        if (debugInfo) debugInfo[@"selectedViewer"] = @"notFound";
        return nil;
    }

    NSView *largestPlayerView = nil;
    CGFloat largestArea = 0;
    NSMutableArray *queue = [NSMutableArray arrayWithObject:mainWindow.contentView];
    while (queue.count > 0) {
        NSView *view = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if (!view) continue;
        if ([view isKindOfClass:playerViewClass]) {
            CGFloat area = view.bounds.size.width * view.bounds.size.height;
            if (area > largestArea) {
                largestArea = area;
                largestPlayerView = view;
            }
        }
        NSArray *subs = [view subviews];
        if (subs) [queue addObjectsFromArray:subs];
    }
    if (debugInfo) debugInfo[@"selectedViewer"] = @"largest";
    return largestPlayerView;
}

#pragma mark - Which frame the Viewer last drew

// A Viewer screenshot taken straight after a seek used to show the frame the playhead had
// left: the Viewer redraws a moment later (seconds, with Final Cut Pro in the background).
// FCP calls -[FFPlayerVideoModule didDrawVideoAtTime:drawDestination:drawProperties:
// isDisplaying:] each time a Viewer draws a frame, with that frame's time, so SpliceKit
// records the last time each Viewer drew and viewer.capture waits until the Viewer has
// drawn the frame at the playhead. Recorded in a few fixed slots (no allocation per frame:
// this runs for every frame during playback).

typedef struct {
    void *module;          // the FFPlayerVideoModule, not retained; compared only
    double frameSeconds;   // the time of the frame it drew
    double drawnAt;        // CACurrentMediaTime() when it drew
    uint64_t draws;        // how many draws so far
} SpliceKitViewerDraw;

enum { kSpliceKitViewerDrawSlots = 8 };
static SpliceKitViewerDraw sViewerDraws[kSpliceKitViewerDrawSlots];
static os_unfair_lock sViewerDrawLock = OS_UNFAIR_LOCK_INIT;
static BOOL (*sOrigViewerDidDraw)(id, SEL, CMTime, void *, id, BOOL);
static BOOL sViewerDrawObserved = NO;

static BOOL SpliceKit_viewerDidDraw(id self, SEL _cmd, CMTime time, void *destination,
                                    id properties, BOOL isDisplaying) {
    BOOL drew = sOrigViewerDidDraw ? sOrigViewerDidDraw(self, _cmd, time, destination, properties, isDisplaying) : NO;
    if (CMTIME_IS_NUMERIC(time)) {
        double seconds = CMTimeGetSeconds(time), now = CACurrentMediaTime();
        os_unfair_lock_lock(&sViewerDrawLock);
        int slot = -1, oldest = 0;
        for (int i = 0; i < kSpliceKitViewerDrawSlots; i++) {
            if (sViewerDraws[i].module == (__bridge void *)self) { slot = i; break; }
            if (sViewerDraws[i].drawnAt < sViewerDraws[oldest].drawnAt) oldest = i;
        }
        if (slot < 0) { slot = oldest; sViewerDraws[slot] = (SpliceKitViewerDraw){0}; }
        sViewerDraws[slot].module = (__bridge void *)self;
        sViewerDraws[slot].frameSeconds = seconds;
        sViewerDraws[slot].drawnAt = now;
        sViewerDraws[slot].draws++;
        os_unfair_lock_unlock(&sViewerDrawLock);
    }
    return drew;
}

// Installs the recorder once; NO when this Final Cut Pro has no such method (then
// viewer.capture says it could not confirm the frame).
BOOL SpliceKit_observeViewerDraws(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class cls = objc_getClass("FFPlayerVideoModule");
        SEL sel = NSSelectorFromString(@"didDrawVideoAtTime:drawDestination:drawProperties:isDisplaying:");
        Method m = cls ? class_getInstanceMethod(cls, sel) : NULL;
        // The signature this hook is written for: BOOL (CMTime, pointer, id, BOOL).
        const char *types = m ? method_getTypeEncoding(m) : NULL;
        if (!types || types[0] != 'B' || !strstr(types, "{?=qiIq}") || !strstr(types, "^{FFOSCDrawDestination")) {
            SpliceKit_log(@"[Capture] Viewer draw observer not installed: %s",
                          types ? types : "no -[FFPlayerVideoModule didDrawVideoAtTime:...]");
            return;
        }
        IMP original = SpliceKit_swizzleMethod(cls, sel, (IMP)SpliceKit_viewerDidDraw);
        if (original) {
            sOrigViewerDidDraw = (BOOL (*)(id, SEL, CMTime, void *, id, BOOL))original;
            sViewerDrawObserved = YES;
        }
    });
    return sViewerDrawObserved;
}

static BOOL SpliceKit_lastViewerDraw(void *module, SpliceKitViewerDraw *out) {
    BOOL found = NO;
    os_unfair_lock_lock(&sViewerDrawLock);
    for (int i = 0; i < kSpliceKitViewerDrawSlots; i++) {
        if (module && sViewerDraws[i].module == module) { *out = sViewerDraws[i]; found = YES; break; }
    }
    os_unfair_lock_unlock(&sViewerDrawLock);
    return found;
}

// Off the main thread: wait until the Viewer viewer.capture will picture has drawn the
// frame at the playhead, for at most `timeout` seconds. Returns what it found, for the
// answer: frameConfirmed, viewerFrameSeconds, playheadSeconds, frameWaitSeconds, and
// frameNote when the frame could not be confirmed.
static NSDictionary *SpliceKit_waitForViewerFrame(NSString *requestedViewer, double timeout) {
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    if (!SpliceKit_observeViewerDraws()) {
        info[@"frameConfirmed"] = @NO;
        info[@"frameNote"] = @"this Final Cut Pro does not report Viewer draws; the frame was not checked";
        return info;
    }
    __block void *module = NULL;
    __block double playhead = NAN, frameDuration = 1.0 / 30.0;
    __block BOOL playing = NO;
    void (^readState)(void) = ^{
        NSView *view = SpliceKit_findPlayerViewForCapture(SpliceKit_captureMainWindow(), requestedViewer, nil);
        SEL moduleSel = NSSelectorFromString(@"playerVideoModule");
        id videoModule = [view respondsToSelector:moduleSel] ? ((id (*)(id, SEL))objc_msgSend)(view, moduleSel) : nil;
        module = (__bridge void *)videoModule;
        NSDictionary *position = SpliceKit_handlePlaybackGetPosition(@{});
        if ([position[@"seconds"] isKindOfClass:[NSNumber class]]) playhead = [position[@"seconds"] doubleValue];
        NSDictionary *fd = [position[@"frameDuration"] isKindOfClass:[NSDictionary class]] ? position[@"frameDuration"] : nil;
        if ([fd[@"seconds"] doubleValue] > 0) frameDuration = [fd[@"seconds"] doubleValue];
        playing = [position[@"isPlaying"] boolValue];
    };
    SpliceKit_executeOnMainThread(readState);
    if (!module || isnan(playhead)) {
        info[@"frameConfirmed"] = @NO;
        info[@"frameNote"] = @"no Viewer or playhead to check the frame against";
        return info;
    }
    info[@"playheadSeconds"] = @(playhead);
    if (playing) {
        info[@"frameConfirmed"] = @NO;
        info[@"frameNote"] = @"playing: the picture is whatever frame was on screen at the capture";
        return info;
    }

    double tolerance = MAX(frameDuration * 0.5, 0.001);
    double start = CACurrentMediaTime();
    BOOL nudged = NO;
    SpliceKitViewerDraw draw = {0};
    while (YES) {
        BOOL have = SpliceKit_lastViewerDraw(module, &draw);
        if (have && fabs(draw.frameSeconds - playhead) <= tolerance) {
            // Drawn. Give the window server a moment to composite it (two display frames)
            // when the draw is that recent.
            double sinceDraw = CACurrentMediaTime() - draw.drawnAt;
            if (sinceDraw < 0.05) [NSThread sleepForTimeInterval:0.05 - sinceDraw];
            info[@"frameConfirmed"] = @YES;
            info[@"viewerFrameSeconds"] = @(draw.frameSeconds);
            break;
        }
        double waited = CACurrentMediaTime() - start;
        if (waited >= timeout) {
            info[@"frameConfirmed"] = @NO;
            if (have) info[@"viewerFrameSeconds"] = @(draw.frameSeconds);
            info[@"frameNote"] = have
                ? [NSString stringWithFormat:@"after %.1f s the Viewer still showed the frame at %.3f s, not the "
                   @"playhead's %.3f s: this picture is probably stale. Retry with a longer wait_seconds.",
                   waited, draw.frameSeconds, playhead]
                : [NSString stringWithFormat:@"the Viewer drew no frame in %.1f s, so the frame could not be "
                   @"confirmed (is the Viewer on screen?)", waited];
            break;
        }
        // Nothing has asked the Viewer to draw the playhead's frame yet (a Viewer that was
        // idle when SpliceKit started recording): seeking to where the playhead already is
        // makes it draw, and changes nothing.
        if (!nudged && waited >= 0.4) {
            nudged = YES;
            info[@"redrawRequested"] = @YES;
            NSDictionary *seekParams = @{@"seconds": @(playhead)};
            SpliceKit_executeOnMainThread(^{ SpliceKit_handlePlaybackSeek(seekParams); });
        }
        [NSThread sleepForTimeInterval:0.03];
    }
    info[@"frameWaitSeconds"] = @(round((CACurrentMediaTime() - start) * 1000) / 1000);
    return info;
}

// Is the captured Viewer content one flat colour? Downsample to 32×32, take the centre pixel
// as reference, trim each edge inward while that row/column still does not match (trimming
// toward the content colour sheds blended border rows from high-quality scaling), cap each
// edge at 40% of the dimension, then require the inner rect be at least 8×8 and uniform ±2.
static BOOL SpliceKit_pixelMatchesFlatRef(const unsigned char *p, const unsigned char *ref) {
    return abs((int)p[0] - (int)ref[0]) <= 2 && abs((int)p[1] - (int)ref[1]) <= 2
        && abs((int)p[2] - (int)ref[2]) <= 2;
}

static BOOL SpliceKit_rowMatchesFlatRef(const unsigned char *pixels, int side, int y,
                                        int left, int right, const unsigned char *ref) {
    for (int x = left; x < right; x++) {
        const unsigned char *p = pixels + (y * side + x) * 4;
        if (!SpliceKit_pixelMatchesFlatRef(p, ref)) return NO;
    }
    return YES;
}

static BOOL SpliceKit_colMatchesFlatRef(const unsigned char *pixels, int side, int x,
                                        int top, int bottom, const unsigned char *ref) {
    for (int y = top; y < bottom; y++) {
        const unsigned char *p = pixels + (y * side + x) * 4;
        if (!SpliceKit_pixelMatchesFlatRef(p, ref)) return NO;
    }
    return YES;
}

static BOOL SpliceKit_imageIsFlat(CGImageRef image, unsigned char outRGB[3]) {
    if (!image) return NO;
    const int side = 32;
    unsigned char *pixels = calloc((size_t)side * side * 4, 1);
    if (!pixels) return NO;
    BOOL flat = NO;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(pixels, side, side, 8, side * 4, cs,
                                             kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    if (ctx) {
        CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
        CGContextDrawImage(ctx, CGRectMake(0, 0, side, side), image);
        const unsigned char *ref = pixels + ((side / 2) * side + (side / 2)) * 4;
        int left = 0, top = 0, right = side, bottom = side;
        const int maxTrimX = (int)(side * 0.4);
        const int maxTrimY = (int)(side * 0.4);
        int trimTop = 0;
        while (top < bottom && !SpliceKit_rowMatchesFlatRef(pixels, side, top, left, right, ref)) {
            trimTop++;
            if (trimTop > maxTrimY) { CGContextRelease(ctx); CGColorSpaceRelease(cs); free(pixels); return NO; }
            top++;
        }
        int trimBottom = 0;
        while (bottom > top && !SpliceKit_rowMatchesFlatRef(pixels, side, bottom - 1, left, right, ref)) {
            trimBottom++;
            if (trimBottom > maxTrimY) { CGContextRelease(ctx); CGColorSpaceRelease(cs); free(pixels); return NO; }
            bottom--;
        }
        int trimLeft = 0;
        while (left < right && !SpliceKit_colMatchesFlatRef(pixels, side, left, top, bottom, ref)) {
            trimLeft++;
            if (trimLeft > maxTrimX) { CGContextRelease(ctx); CGColorSpaceRelease(cs); free(pixels); return NO; }
            left++;
        }
        int trimRight = 0;
        while (right > left && !SpliceKit_colMatchesFlatRef(pixels, side, right - 1, top, bottom, ref)) {
            trimRight++;
            if (trimRight > maxTrimX) { CGContextRelease(ctx); CGColorSpaceRelease(cs); free(pixels); return NO; }
            right--;
        }
        const int innerW = right - left;
        const int innerH = bottom - top;
        if (innerW < 8 || innerH < 8) {
            CGContextRelease(ctx);
            CGColorSpaceRelease(cs);
            free(pixels);
            return NO;
        }
        flat = YES;
        for (int y = top; y < bottom && flat; y++) {
            for (int x = left; x < right; x++) {
                const unsigned char *p = pixels + (y * side + x) * 4;
                if (!SpliceKit_pixelMatchesFlatRef(p, ref)) { flat = NO; break; }
            }
        }
        if (flat && outRGB) { outRGB[0] = ref[0]; outRGB[1] = ref[1]; outRGB[2] = ref[2]; }
        CGContextRelease(ctx);
    }
    CGColorSpaceRelease(cs);
    free(pixels);
    return flat;
}

BOOL SpliceKit_captureImageIsFlat(CGImageRef image, unsigned char outRGB[3]) {
    return SpliceKit_imageIsFlat(image, outRGB);
}

BOOL SpliceKit_captureWindowIsOffSpace(NSWindow *window) {
    return window && [window isVisible] && ![window isOnActiveSpace];
}

// A screenshot taken while FCP's window is on another desktop Space: what macOS last
// composited there, not necessarily what FCP shows now (found on FCP 13: the Viewer kept
// the frame from before a seek, and a title just added did not appear).
static void SpliceKit_captureAnnotateSpace(NSMutableDictionary *r, NSWindow *window, NSString *what) {
    if (!SpliceKit_captureWindowIsOffSpace(window)) return;
    r[@"offSpace"] = @YES;
    r[@"spaceWarning"] = [NSString stringWithFormat:
        @"Final Cut Pro's window is on another desktop Space, where it does not redraw: this %@ "
        @"screenshot can show an older picture. capture_clip_frame renders a frame without the "
        @"window, or move to Final Cut Pro's Space and capture again", what];
}

#pragma mark - Render a sequence frame without the Viewer

// FCP's own call (-[FFAnchoredSequence makeUIPreviewImage:fromRange:withCompletion:] on
// 13.0) builds the request with exactly these arguments apart from the time range; other
// image qualities crashed Final Cut Pro's renderer (Helium) in testing, so they stay
// FCP's. Requests are issued one at a time.
typedef id (*SpliceKitThumbnailRequestInit)(id, SEL, id, CMTimeRange, CGSize, int, BOOL, int,
                                            CMTimeRange, BOOL, BOOL, BOOL, long long, int, int, id);

CGImageRef SpliceKit_renderSequenceFrame(id sequence, CMTime time, CMTime frameDuration,
                                         double timeout, NSString **outError) {
    // One request in FCP at a time, until FCP has answered it (not until a caller stopped
    // waiting: an abandoned request is still rendering). Released exactly once per
    // request, by whichever side finishes last (see `release` below).
    static dispatch_semaphore_t oneAtATime;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ oneAtATime = dispatch_semaphore_create(1); });

    Class requestClass = objc_getClass("FFThumbnailRequest");
    SEL initSel = NSSelectorFromString(@"initWithSkimmable:imageTimeRange:imageSize:imageQuality:requestAudio:"
                                       @"requestTimeType:constrainedTimeRange:highPriority:useImageCache:"
                                       @"waitForEffectsToLoad:effectCount:audioOptions:videoOptions:"
                                       @"taskThatInitiatedRequest:");
    SEL requestSel = NSSelectorFromString(@"requestImageWithOptions:completionBlock:");
    SEL imageSel = NSSelectorFromString(@"newCGImageRef");
    if (!requestClass || ![requestClass instancesRespondToSelector:initSel]
        || ![requestClass instancesRespondToSelector:requestSel]) {
        if (outError) *outError = @"this Final Cut Pro has no FFThumbnailRequest renderer";
        return NULL;
    }
    if (!sequence || CMTIME_IS_INVALID(time)) {
        if (outError) *outError = @"no sequence or time to render";
        return NULL;
    }
    if ([NSThread isMainThread]) {
        if (outError) *outError = @"SpliceKit_renderSequenceFrame must not be called on the main thread";
        return NULL;
    }
    if (!(frameDuration.timescale > 0 && frameDuration.value > 0)) frameDuration = CMTimeMake(100, 3000);
    // One deadline for the whole call: waiting for the previous render and for this one.
    dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(0.5, timeout) * NSEC_PER_SEC));
    if (dispatch_semaphore_wait(oneAtATime, deadline) != 0) {
        if (outError) *outError = @"an earlier frame render has not finished";
        return NULL;
    }

    // Shared by this caller, the main-thread block that issues the request and FCP's
    // completion block, any of which can come last. `abandoned`: the caller stopped
    // waiting. `released`: oneAtATime was signalled for this request.
    NSMutableDictionary *box = [NSMutableDictionary dictionary];
    void (^release)(void) = ^{
        @synchronized (box) {
            if ([box[@"released"] boolValue]) return;
            box[@"released"] = @YES;
        }
        dispatch_semaphore_signal(oneAtATime);
    };
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSString *issueError = nil;
    BOOL ran = SpliceKit_executeOnMainThreadWithTimeout(^{
        @synchronized (box) {
            if ([box[@"abandoned"] boolValue]) { release(); return; }   // too late: never issued
            box[@"issued"] = @YES;
        }
        @try {
            CMTimeRange range = CMTimeRangeMake(time, frameDuration);
            id request = ((SpliceKitThumbnailRequestInit)objc_msgSend)(
                [requestClass alloc], initSel, sequence, range, CGSizeZero, 5, NO, 1, range,
                YES, YES, NO, -4, 0, 0, nil);
            if (!request) { issueError = @"the renderer refused the request"; return; }
            @synchronized (box) { box[@"request"] = request; }   // kept alive until it answers
            ((void (*)(id, SEL, int, id))objc_msgSend)(request, requestSel, 1, ^(id thumbnail) {
                CGImageRef image = NULL;
                @try {
                    if (thumbnail && [thumbnail respondsToSelector:imageSel]) {
                        image = ((CGImageRef (*)(id, SEL))objc_msgSend)(thumbnail, imageSel);
                    }
                } @catch (NSException *e) { image = NULL; }
                BOOL abandoned;
                @synchronized (box) {
                    if ([box[@"answered"] boolValue]) {   // a second answer: keep the first
                        if (image) CGImageRelease(image);
                        return;
                    }
                    box[@"answered"] = @YES;
                    abandoned = [box[@"abandoned"] boolValue];
                    if (abandoned) {
                        if (image) CGImageRelease(image);
                    } else if (image) {
                        box[@"image"] = (__bridge_transfer id)image;
                    }
                    [box removeObjectForKey:@"request"];
                }
                if (abandoned) release();
                dispatch_semaphore_signal(done);
            });
        } @catch (NSException *e) {
            issueError = [NSString stringWithFormat:@"the renderer raised %@", e.reason ?: e.name];
        }
    }, MAX(0.5, (double)(int64_t)(deadline - dispatch_time(DISPATCH_TIME_NOW, 0)) / NSEC_PER_SEC), NO);

    CGImageRef result = NULL;
    BOOL answered = NO;
    if (ran && !issueError) {
        answered = dispatch_semaphore_wait(done, deadline) == 0;
    }
    BOOL releaseNow = NO;
    @synchronized (box) {
        id image = box[@"image"];
        if (answered && image) result = (CGImageRef)CFRetain((__bridge CFTypeRef)image);
        [box removeObjectForKey:@"image"];
        if (!ran && ![box[@"issued"] boolValue]) {
            box[@"abandoned"] = @YES;        // the main thread never got to it; its block releases
        } else if (issueError || [box[@"answered"] boolValue]) {
            releaseNow = YES;                // nothing is still rendering
        } else {
            box[@"abandoned"] = @YES;        // still rendering: FCP's answer releases
        }
        if (!result && !issueError) {
            issueError = answered ? @"the renderer answered without an image"
                                  : [NSString stringWithFormat:@"the renderer did not answer in %.1f s", timeout];
        }
    }
    if (releaseNow) release();
    if (!result && outError) *outError = issueError;
    return result;
}

// `flat`, and for a flat image `flatColor` + `warning`, on a capture answer. The status
// stays "ok": a flat frame can be real (a black frame, an empty Viewer); the reader is told.
static void SpliceKit_captureAnnotateFlat(NSMutableDictionary *r, BOOL flat, const unsigned char rgb[3]) {
    r[@"flat"] = @(flat);
    if (!flat) return;
    r[@"flatColor"] = @[@(rgb[0]), @(rgb[1]), @(rgb[2])];
    r[@"warning"] = [NSString stringWithFormat:
        @"the captured image is one flat colour (RGB %d,%d,%d): either what Final Cut Pro shows there really is flat "
        @"(a black frame, a gap, an empty Viewer) or nothing rendered in that area. Captures are drawn in-process "
        @"from Final Cut Pro's views and a locked screen does not blank them; when the display is asleep Final Cut "
        @"Pro renders a black frame, so a flat black capture with the display asleep is expected and is not a failure",
        rgb[0], rgb[1], rgb[2]];
    SpliceKit_log(@"[Capture] flat image (RGB %d,%d,%d) at %@", rgb[0], rgb[1], rgb[2], r[@"path"] ?: @"");
}

NSDictionary *SpliceKit_handleCaptureViewer(NSDictionary *params) {
    NSString *outputPath = params[@"path"] ?: @"/tmp/splicekit_viewer.png";
    NSString *requestedViewer = params[@"viewer"] ?: params[@"which"];

    // Wait for the Viewer to draw the playhead's frame first (bridge calls only: on the
    // main thread the wait would hold up the very draw it waits for; capture_clip_frame's
    // Viewer path, which runs there, checks its frames its own way).
    NSDictionary *frameWait = nil;
    id waitParam = params[@"waitForFrame"];
    BOOL waitForFrame = [waitParam respondsToSelector:@selector(boolValue)] ? [waitParam boolValue] : YES;
    if (waitForFrame && ![NSThread isMainThread]) {
        double timeout = [params[@"waitSeconds"] respondsToSelector:@selector(doubleValue)]
            ? [params[@"waitSeconds"] doubleValue] : 5.0;
        frameWait = SpliceKit_waitForViewerFrame(requestedViewer, MIN(MAX(timeout, 0.1), 15.0));
    }

    __block NSDictionary *result = nil;

    SpliceKit_executeOnMainThread(^{
        @try {
            // Find the main FCP window
            NSWindow *mainWindow = SpliceKit_captureMainWindow();
            if (!mainWindow) {
                result = @{@"error": @"No visible FCP window found"};
                return;
            }

            CGWindowID windowID = (CGWindowID)[mainWindow windowNumber];

            CGImageRef fullImage = SpliceKit_captureOwnWindow(windowID);

            if (!fullImage) {
                result = @{@"error": @"CGWindowListCreateImage returned nil — screen recording permission may be needed"};
                return;
            }

            NSMutableDictionary *captureDebug = [NSMutableDictionary dictionary];
            NSView *targetPlayerView = SpliceKit_findPlayerViewForCapture(mainWindow, requestedViewer, captureDebug);
            if (requestedViewer && !targetPlayerView) {
                CGImageRelease(fullImage);
                result = @{@"error": [NSString stringWithFormat:@"No %@ viewer FFPlayerView found", requestedViewer],
                           @"capture": captureDebug};
                return;
            }

            NSData *pngData = nil;
            int outWidth = (int)CGImageGetWidth(fullImage);
            int outHeight = (int)CGImageGetHeight(fullImage);
            BOOL cropped = NO;
            BOOL flat = NO;
            unsigned char flatRGB[3] = {0, 0, 0};

            if (targetPlayerView) {
                // Convert view frame to window coordinates (flipped for image)
                NSRect viewFrameInWindow = [targetPlayerView convertRect:[targetPlayerView bounds] toView:nil];
                CGFloat imgScaleX = (CGFloat)CGImageGetWidth(fullImage) / mainWindow.frame.size.width;
                CGFloat imgScaleY = (CGFloat)CGImageGetHeight(fullImage) / mainWindow.frame.size.height;
                CGFloat windowHeight = mainWindow.frame.size.height;

                CGRect cropRect = CGRectMake(
                    viewFrameInWindow.origin.x * imgScaleX,
                    (windowHeight - viewFrameInWindow.origin.y - viewFrameInWindow.size.height) * imgScaleY,
                    viewFrameInWindow.size.width * imgScaleX,
                    viewFrameInWindow.size.height * imgScaleY
                );

                CGImageRef croppedImage = CGImageCreateWithImageInRect(fullImage, cropRect);
                if (croppedImage) {
                    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:croppedImage];
                    pngData = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
                    outWidth = (int)CGImageGetWidth(croppedImage);
                    outHeight = (int)CGImageGetHeight(croppedImage);
                    flat = SpliceKit_imageIsFlat(croppedImage, flatRGB);
                    CGImageRelease(croppedImage);
                    cropped = YES;
                }
            }

            // Fallback: full window
            if (!pngData) {
                NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:fullImage];
                pngData = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
                flat = SpliceKit_imageIsFlat(fullImage, flatRGB);
            }

            CGImageRelease(fullImage);

            if (!pngData) {
                result = @{@"error": @"Failed to generate PNG data"};
                return;
            }

            BOOL written = [pngData writeToFile:outputPath atomically:YES];
            if (!written) {
                result = @{@"error": [NSString stringWithFormat:@"Failed to write to %@", outputPath]};
                return;
            }

            NSMutableDictionary *r = [@{
                @"status": @"ok",
                @"path": outputPath,
                @"width": @(outWidth),
                @"height": @(outHeight),
                @"bytes": @(pngData.length),
                @"cropped": @(cropped),
                @"capture": captureDebug,
            } mutableCopy];
            SpliceKit_captureAnnotateFlat(r, flat, flatRGB);
            SpliceKit_captureAnnotateSpace(r, mainWindow, @"Viewer");
            if (frameWait) [r addEntriesFromDictionary:frameWait];
            result = r;
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });

    return result;
}

#pragma mark - Capture Timeline Screenshot

NSDictionary *SpliceKit_handleCaptureTimeline(NSDictionary *params) {
    NSString *outputPath = params[@"path"] ?: @"/tmp/splicekit_timeline.png";

    __block NSDictionary *result = nil;

    SpliceKit_executeOnMainThread(^{
        @try {
            // Find the main FCP window
            NSWindow *mainWindow = SpliceKit_captureMainWindow();
            if (!mainWindow) {
                result = @{@"error": @"No visible FCP window found"};
                return;
            }

            CGWindowID windowID = (CGWindowID)[mainWindow windowNumber];

            CGImageRef fullImage = SpliceKit_captureOwnWindow(windowID);

            if (!fullImage) {
                result = @{@"error": @"CGWindowListCreateImage returned nil — screen recording permission may be needed"};
                return;
            }

            // Find the TLKTimelineView in the window hierarchy
            // First try getting it from the active timeline module
            Class tlkClass = NULL;
            id activeModule = SpliceKit_getActiveTimelineModule();
            if (activeModule) {
                SEL tvSel = NSSelectorFromString(@"timelineView");
                if ([activeModule respondsToSelector:tvSel]) {
                    id tv = ((id (*)(id, SEL))objc_msgSend)(activeModule, tvSel);
                    if (tv) tlkClass = [tv class];
                }
            }
            if (!tlkClass) tlkClass = objc_getClass("TLKTimelineView");

            NSView *largestTimelineView = nil;
            CGFloat largestArea = 0;

            if (tlkClass) {
                NSMutableArray *queue = [NSMutableArray arrayWithObject:[mainWindow contentView]];
                while (queue.count > 0) {
                    NSView *view = queue.firstObject;
                    [queue removeObjectAtIndex:0];
                    if (!view) continue;
                    if ([view isKindOfClass:tlkClass]) {
                        CGFloat area = view.bounds.size.width * view.bounds.size.height;
                        if (area > largestArea) {
                            largestArea = area;
                            largestTimelineView = view;
                        }
                    }
                    NSArray *subs = [view subviews];
                    if (subs) [queue addObjectsFromArray:subs];
                }
            }

            NSData *pngData = nil;
            int outWidth = (int)CGImageGetWidth(fullImage);
            int outHeight = (int)CGImageGetHeight(fullImage);
            BOOL cropped = NO;
            BOOL flat = NO;
            unsigned char flatRGB[3] = {0, 0, 0};

            if (largestTimelineView) {
                // Convert view frame to window coordinates (flipped for CG image)
                NSRect viewFrameInWindow = [largestTimelineView convertRect:[largestTimelineView bounds] toView:nil];
                CGFloat imgScaleX = (CGFloat)CGImageGetWidth(fullImage) / mainWindow.frame.size.width;
                CGFloat imgScaleY = (CGFloat)CGImageGetHeight(fullImage) / mainWindow.frame.size.height;
                CGFloat windowHeight = mainWindow.frame.size.height;

                CGRect cropRect = CGRectMake(
                    viewFrameInWindow.origin.x * imgScaleX,
                    (windowHeight - viewFrameInWindow.origin.y - viewFrameInWindow.size.height) * imgScaleY,
                    viewFrameInWindow.size.width * imgScaleX,
                    viewFrameInWindow.size.height * imgScaleY
                );

                CGImageRef croppedImage = CGImageCreateWithImageInRect(fullImage, cropRect);
                if (croppedImage) {
                    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:croppedImage];
                    pngData = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
                    outWidth = (int)CGImageGetWidth(croppedImage);
                    outHeight = (int)CGImageGetHeight(croppedImage);
                    flat = SpliceKit_imageIsFlat(croppedImage, flatRGB);
                    CGImageRelease(croppedImage);
                    cropped = YES;
                }
            }

            // Fallback: full window
            if (!pngData) {
                NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:fullImage];
                pngData = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
                flat = SpliceKit_imageIsFlat(fullImage, flatRGB);
            }

            CGImageRelease(fullImage);

            if (!pngData) {
                result = @{@"error": @"Failed to generate PNG data"};
                return;
            }

            BOOL written = [pngData writeToFile:outputPath atomically:YES];
            if (!written) {
                result = @{@"error": [NSString stringWithFormat:@"Failed to write to %@", outputPath]};
                return;
            }

            NSMutableDictionary *r = [@{
                @"status": @"ok",
                @"path": outputPath,
                @"width": @(outWidth),
                @"height": @(outHeight),
                @"bytes": @(pngData.length),
                @"cropped": @(cropped),
            } mutableCopy];
            SpliceKit_captureAnnotateFlat(r, flat, flatRGB);
            SpliceKit_captureAnnotateSpace(r, mainWindow, @"timeline");
            result = r;
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });

    return result;
}

#pragma mark - Capture Inspector Screenshot

NSDictionary *SpliceKit_handleCaptureInspector(NSDictionary *params) {
    NSString *outputPath = params[@"path"] ?: @"/tmp/splicekit_inspector.png";

    __block NSDictionary *result = nil;

    SpliceKit_executeOnMainThread(^{
        @try {
            // Find the main FCP window
            NSWindow *mainWindow = SpliceKit_captureMainWindow();
            if (!mainWindow) {
                result = @{@"error": @"No visible FCP window found"};
                return;
            }

            CGWindowID windowID = (CGWindowID)[mainWindow windowNumber];

            CGImageRef fullImage = SpliceKit_captureOwnWindow(windowID);

            if (!fullImage) {
                result = @{@"error": @"CGWindowListCreateImage returned nil — screen recording permission may be needed"};
                return;
            }

            // Walk view hierarchy and find the largest view matching one of FCP's inspector
            // root view classes. Priority: caller-supplied class_name first, then known roots.
            NSMutableArray<NSString *> *candidateClassNames = [NSMutableArray array];
            NSString *requestedClass = params[@"class_name"];
            if ([requestedClass isKindOfClass:[NSString class]] && requestedClass.length > 0) {
                [candidateClassNames addObject:requestedClass];
            }
            // Verified via runtime introspection: actual inspector container NSViews are
            // private (leading-underscore) classes. Walk in priority order.
            [candidateClassNames addObjectsFromArray:@[
                @"_FFInspectorContainerView",
                @"_FFInspectorContainerStackView",
                @"PEInspectorContainerBackgroundView",
                @"LKFlippedInspectorView",
                @"FFInspectorRootStackView",
                @"FFInspectorRootOutlineView",
                @"FFInspectorOutlineView",
                @"FFInspectorControllerView",
            ]];

            // FCP has multiple panes sharing container view classes (Effects Browser,
            // parameter Inspector, etc.). The parameter Inspector is anchored to the RIGHT
            // 1/3 of the window AND is the tallest such matching view. Pick the candidate
            // match satisfying: (origin.x > 0.65 * window.width) AND maximum height.
            CGFloat winWidth = mainWindow.frame.size.width;
            CGFloat rightThresholdX = winWidth * 0.55;

            NSView *largestInspectorView = nil;
            CGFloat bestHeight = 0;
            NSString *matchedClassName = nil;

            for (NSString *className in candidateClassNames) {
                Class candidateClass = objc_getClass([className UTF8String]);
                if (!candidateClass) continue;

                NSMutableArray *queue = [NSMutableArray arrayWithObject:[mainWindow contentView]];
                while (queue.count > 0) {
                    NSView *view = queue.firstObject;
                    [queue removeObjectAtIndex:0];
                    if (!view) continue;
                    if ([view isKindOfClass:candidateClass]) {
                        if (view.bounds.size.width >= 200 && view.bounds.size.height >= 150 && !view.isHidden) {
                            NSRect frameInWindow = [view convertRect:[view bounds] toView:nil];
                            if (frameInWindow.origin.x >= rightThresholdX
                                && frameInWindow.size.height > bestHeight) {
                                bestHeight = frameInWindow.size.height;
                                largestInspectorView = view;
                                matchedClassName = className;
                            }
                        }
                    }
                    NSArray *subs = [view subviews];
                    if (subs) [queue addObjectsFromArray:subs];
                }
                if (largestInspectorView) break;  // Stop at the first matching class
            }

            NSData *pngData = nil;
            int outWidth = (int)CGImageGetWidth(fullImage);
            int outHeight = (int)CGImageGetHeight(fullImage);
            BOOL cropped = NO;
            BOOL flat = NO;
            unsigned char flatRGB[3] = {0, 0, 0};

            if (largestInspectorView) {
                NSRect viewFrameInWindow = [largestInspectorView convertRect:[largestInspectorView bounds] toView:nil];
                CGFloat imgScaleX = (CGFloat)CGImageGetWidth(fullImage) / mainWindow.frame.size.width;
                CGFloat imgScaleY = (CGFloat)CGImageGetHeight(fullImage) / mainWindow.frame.size.height;
                CGFloat windowHeight = mainWindow.frame.size.height;

                CGRect cropRect = CGRectMake(
                    viewFrameInWindow.origin.x * imgScaleX,
                    (windowHeight - viewFrameInWindow.origin.y - viewFrameInWindow.size.height) * imgScaleY,
                    viewFrameInWindow.size.width * imgScaleX,
                    viewFrameInWindow.size.height * imgScaleY
                );

                CGImageRef croppedImage = CGImageCreateWithImageInRect(fullImage, cropRect);
                if (croppedImage) {
                    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:croppedImage];
                    pngData = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
                    outWidth = (int)CGImageGetWidth(croppedImage);
                    outHeight = (int)CGImageGetHeight(croppedImage);
                    flat = SpliceKit_imageIsFlat(croppedImage, flatRGB);
                    CGImageRelease(croppedImage);
                    cropped = YES;
                }
            }

            // Fallback: full window if no inspector view found
            if (!pngData) {
                NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:fullImage];
                pngData = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
                flat = SpliceKit_imageIsFlat(fullImage, flatRGB);
            }

            CGImageRelease(fullImage);

            if (!pngData) {
                result = @{@"error": @"Failed to generate PNG data"};
                return;
            }

            BOOL written = [pngData writeToFile:outputPath atomically:YES];
            if (!written) {
                result = @{@"error": [NSString stringWithFormat:@"Failed to write to %@", outputPath]};
                return;
            }

            NSMutableDictionary *r = [@{
                @"status": @"ok",
                @"path": outputPath,
                @"width": @(outWidth),
                @"height": @(outHeight),
                @"bytes": @(pngData.length),
                @"cropped": @(cropped),
            } mutableCopy];
            if (matchedClassName) r[@"matchedClass"] = matchedClassName;
            SpliceKit_captureAnnotateFlat(r, flat, flatRGB);
            SpliceKit_captureAnnotateSpace(r, mainWindow, @"inspector");
            result = r;
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });

    return result;
}
