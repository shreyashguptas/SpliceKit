//
//  SpliceKitServerShare.m
//  SpliceKit - exports through Final Cut Pro's own Share pipeline, with no window:
//  timeline.batchExport (each clip as its own file) and timeline.exportRange (one range
//  of the timeline as a WAV and/or an H.264 movie), with timeline.exportStatus to follow
//  either one.
//
//  How a share runs without its window
//  -----------------------------------
//  File > Share marks the range, then -[FFSequenceExporter showSharePanelWithSources:
//  destination:destinationURL:parentWindow:] runs the share panel modally and, on OK, hands
//  the panel's batches to -queueShareOperationsForBatches:addToTheater:. While a SpliceKit
//  export is being queued, the replacement below makes the same panel without running it,
//  points its jobs at the requested file, and queues the batches itself. Each batch becomes
//  an FFBackgroundShareOperation on FFBackgroundTaskQueue (what Background Tasks shows);
//  SpliceKit keeps the operations of each export so timeline.exportStatus can report their
//  progress, success or error.
//
//  The user's own destinations are never changed: timeline.exportRange shares to a copy of
//  the Export File destination, set to save only. Opening or revealing an exported file is
//  suppressed only for paths inside a folder an export is writing to, while that export
//  runs and for a minute after it finishes.
//

#import "SpliceKit.h"
#import "SpliceKitServerHandlers.h"
#import "SpliceKitServerInternal.h"
#import <AVFoundation/AVFoundation.h>

#pragma mark - Export jobs

// jobId -> NSMutableDictionary: kind, folder, files (expected paths), batches, operations,
// created (NSDate), finishedAt (NSDate, once every operation has finished).
static NSMutableDictionary<NSString *, NSMutableDictionary *> *sShareJobs;
static NSUInteger sShareJobCounter;

static NSMutableDictionary *SpliceKit_shareJobs(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ sShareJobs = [NSMutableDictionary dictionary]; });
    return sShareJobs;
}

static NSMutableDictionary *SpliceKit_newShareJob(NSString *kind, NSURL *folder) {
    NSMutableDictionary *jobs = SpliceKit_shareJobs();
    @synchronized (jobs) {
        NSString *jobId = [NSString stringWithFormat:@"export-%lu", (unsigned long)++sShareJobCounter];
        NSMutableDictionary *job = [@{
            @"jobId": jobId, @"kind": kind ?: @"", @"folder": folder.path ?: @"",
            @"files": [NSMutableArray array], @"batches": [NSMutableArray array],
            @"operations": [NSMutableArray array], @"created": [NSDate date],
        } mutableCopy];
        jobs[jobId] = job;
        return job;
    }
}

// The FFBackgroundTask (an NSOperation on FFBackgroundTaskQueue, the row Background Tasks
// shows) that runs an FFBackgroundShareOperation; nil until the share is queued.
static NSOperation *SpliceKit_shareTask(id op) {
    SEL taskSel = NSSelectorFromString(@"bgTask");
    id task = [op respondsToSelector:taskSel] ? ((id (*)(id, SEL))objc_msgSend)(op, taskSel) : nil;
    return [task isKindOfClass:[NSOperation class]] ? task : nil;
}

static BOOL SpliceKit_shareOperationFinished(id op) {
    NSOperation *task = SpliceKit_shareTask(op);
    if (task.isFinished || task.isCancelled) return YES;
    SEL cancelSel = NSSelectorFromString(@"didCancel");
    if ([op respondsToSelector:cancelSel] && ((BOOL (*)(id, SEL))objc_msgSend)(op, cancelSel)) return YES;
    return NO;
}

// YES while an export writes into the folder that contains `path`, and for a minute after.
// Called from the NSWorkspace replacements below.
static BOOL SpliceKit_sharePathIsBeingExported(NSString *path) {
    if (path.length == 0 || !sShareJobs) return NO;
    NSString *standard = [path stringByStandardizingPath];
    @synchronized (sShareJobs) {
        for (NSMutableDictionary *job in sShareJobs.allValues) {
            NSString *folder = [job[@"folder"] stringByStandardizingPath];
            if (folder.length == 0) continue;
            if (![standard isEqualToString:folder] &&
                ![standard hasPrefix:[folder stringByAppendingString:@"/"]]) continue;
            NSArray *ops = job[@"operations"];
            BOOL allDone = ops.count > 0;
            for (id op in ops) if (!SpliceKit_shareOperationFinished(op)) { allDone = NO; break; }
            if (!allDone) {
                // Nothing queued yet counts as running for the first ten seconds only.
                if (ops.count > 0 || -[job[@"created"] timeIntervalSinceNow] < 10) return YES;
                continue;
            }
            if (!job[@"finishedAt"]) job[@"finishedAt"] = [NSDate date];
            if (-[job[@"finishedAt"] timeIntervalSinceNow] < 60) return YES;
        }
    }
    return NO;
}

static BOOL SpliceKit_shareURLsAreBeingExported(id urls) {
    if (![urls isKindOfClass:[NSArray class]] || [(NSArray *)urls count] == 0) return NO;
    for (id url in (NSArray *)urls) {
        if (![url isKindOfClass:[NSURL class]] || !SpliceKit_sharePathIsBeingExported([(NSURL *)url path]))
            return NO;
    }
    return YES;
}

#pragma mark - Opening an exported file

static IMP sOrigOpenURL, sOrigRevealURLs, sOrigOpenURLConfig, sOrigOpenURLs, sOrigOpenFile;

static BOOL SpliceKit_share_openURL(id self, SEL _cmd, id url) {
    if ([url isKindOfClass:[NSURL class]] && SpliceKit_sharePathIsBeingExported([(NSURL *)url path])) {
        SpliceKit_log(@"[Share] Not opening exported file %@", [(NSURL *)url path]);
        return YES;
    }
    return sOrigOpenURL ? ((BOOL (*)(id, SEL, id))sOrigOpenURL)(self, _cmd, url) : NO;
}

static void SpliceKit_share_revealURLs(id self, SEL _cmd, id urls) {
    if (SpliceKit_shareURLsAreBeingExported(urls)) {
        SpliceKit_log(@"[Share] Not revealing exported files in Finder");
        return;
    }
    if (sOrigRevealURLs) ((void (*)(id, SEL, id))sOrigRevealURLs)(self, _cmd, urls);
}

static void SpliceKit_share_openURLConfig(id self, SEL _cmd, id url, id config, id handler) {
    if ([url isKindOfClass:[NSURL class]] && SpliceKit_sharePathIsBeingExported([(NSURL *)url path])) {
        SpliceKit_log(@"[Share] Not opening exported file %@", [(NSURL *)url path]);
        if (handler) ((void (^)(id, id))handler)(nil, nil);
        return;
    }
    if (sOrigOpenURLConfig) ((void (*)(id, SEL, id, id, id))sOrigOpenURLConfig)(self, _cmd, url, config, handler);
}

static void SpliceKit_share_openURLs(id self, SEL _cmd, id urls, id appURL, id config, id handler) {
    if (SpliceKit_shareURLsAreBeingExported(urls)) {
        SpliceKit_log(@"[Share] Not opening exported files");
        if (handler) ((void (^)(id, id))handler)(nil, nil);
        return;
    }
    if (sOrigOpenURLs) ((void (*)(id, SEL, id, id, id, id))sOrigOpenURLs)(self, _cmd, urls, appURL, config, handler);
}

static BOOL SpliceKit_share_openFile(id self, SEL _cmd, id path) {
    if ([path isKindOfClass:[NSString class]] && SpliceKit_sharePathIsBeingExported(path)) return YES;
    return sOrigOpenFile ? ((BOOL (*)(id, SEL, id))sOrigOpenFile)(self, _cmd, path) : NO;
}

#pragma mark - The share panel, made and queued without running it

// Set for the length of one SpliceKit_queueSilentShare call (main thread only).
static NSMutableDictionary *sActiveShareJob;
static CMTime sActiveShareStart, sActiveShareEnd;
static NSURL *sActiveShareFile;        // folder/name without extension; FCP adds the extension
static BOOL sActiveShareQueued;
static IMP sOrigShowSharePanel;

typedef id (*SpliceKitInitWithBatchIMP)(__attribute__((ns_consumed)) id, SEL, id, id)
    __attribute__((ns_returns_retained));
static SpliceKitInitWithBatchIMP sOrigInitWithBatch;

// -[FFBackgroundShareOperation initWithBatch:andSnapshot:]: keeps the operations made for a
// SpliceKit export's batches, and turns off their "share successful" notification.
static id SpliceKit_share_initWithBatch(__attribute__((ns_consumed)) id self, SEL _cmd, id batch,
                                        id snapshot) __attribute__((ns_returns_retained)) {
    id op = sOrigInitWithBatch(self, _cmd, batch, snapshot);
    if (!op || !batch || !sShareJobs) return op;
    @synchronized (sShareJobs) {
        for (NSMutableDictionary *job in sShareJobs.allValues) {
            if ([job[@"batches"] indexOfObjectIdenticalTo:batch] == NSNotFound) continue;
            [job[@"operations"] addObject:op];
            SEL notifySel = NSSelectorFromString(@"setNotifySuccess:");
            if ([op respondsToSelector:notifySel]) ((void (*)(id, SEL, BOOL))objc_msgSend)(op, notifySel, NO);
            break;
        }
    }
    return op;
}

// Replacement for -[FFSequenceExporter showSharePanelWithSources:destination:destinationURL:parentWindow:].
// Calls the original unless a SpliceKit export is being queued.
static void SpliceKit_share_showSharePanel(id self, SEL _cmd, id sources, id dest, id destURL, id parentWindow) {
    if (!sActiveShareJob) {
        if (sOrigShowSharePanel)
            ((void (*)(id, SEL, id, id, id, id))sOrigShowSharePanel)(self, _cmd, sources, dest, destURL, parentWindow);
        return;
    }
    @try {
        BOOL isConsumer = ((BOOL (*)(id, SEL))objc_msgSend)(objc_getClass("Flexo"), NSSelectorFromString(@"isConsumerUI"));
        Class panelClass = isConsumer ? objc_getClass("FFConsumerSharePanel") : objc_getClass("FFSharePanel");
        if (!panelClass) panelClass = objc_getClass("FFBaseSharePanel");

        // The range to share, as the source's in and out points.
        id source = [(NSArray *)sources firstObject];
        if (source && [source respondsToSelector:@selector(mutableCopy)]) {
            id copy = [source mutableCopy];
            SEL setInOut = NSSelectorFromString(@"setInPoint:outPoint:");
            Class timeObj = objc_getClass("PCTimeObject");
            SEL make = NSSelectorFromString(@"timeObjectWithCMTime:");
            if (copy && [copy respondsToSelector:setInOut] && [(id)timeObj respondsToSelector:make]) {
                id inObj = ((id (*)(id, SEL, CMTime))objc_msgSend)((id)timeObj, make, sActiveShareStart);
                id outObj = ((id (*)(id, SEL, CMTime))objc_msgSend)((id)timeObj, make, sActiveShareEnd);
                if (inObj && outObj) ((void (*)(id, SEL, id, id))objc_msgSend)(copy, setInOut, inObj, outObj);
            }
            if (copy) source = copy;
        }

        void *rawError = NULL;
        id panel = isConsumer
            ? ((id (*)(id, SEL, id, id, void **))objc_msgSend)((id)panelClass,
                  NSSelectorFromString(@"sharePanelWithSource:destination:error:"), source, dest, &rawError)
            : ((id (*)(id, SEL, id, id, void **))objc_msgSend)((id)panelClass,
                  NSSelectorFromString(@"sharePanelWithSources:destination:error:"), source ? @[source] : sources, dest, &rawError);
        if (!panel) {
            id err = rawError ? (__bridge id)rawError : nil;
            sActiveShareJob[@"error"] = [NSString stringWithFormat:@"Final Cut Pro could not prepare the share: %@",
                err ? [err localizedDescription] : @"no reason given"];
            return;
        }
        NSURL *folder = [sActiveShareFile URLByDeletingLastPathComponent];
        SEL setURL = NSSelectorFromString(@"setDestinationURL:");
        if ([panel respondsToSelector:setURL]) ((void (*)(id, SEL, id))objc_msgSend)(panel, setURL, folder);
        SEL setDelegate = NSSelectorFromString(@"setDelegate:");
        if ([panel respondsToSelector:setDelegate]) ((void (*)(id, SEL, id))objc_msgSend)(panel, setDelegate, self);

        NSArray *batches = ((id (*)(id, SEL))objc_msgSend)(panel, NSSelectorFromString(@"batches"));
        if (![batches isKindOfClass:[NSArray class]] || batches.count == 0) {
            sActiveShareJob[@"error"] = @"Final Cut Pro made no export job for this share.";
            return;
        }
        for (id batch in batches) {
            id jobs = ((id (*)(id, SEL))objc_msgSend)(batch, NSSelectorFromString(@"jobs"));
            if (![jobs isKindOfClass:[NSArray class]]) continue;
            for (id job in jobs) {
                id targets = ((id (*)(id, SEL))objc_msgSend)(job, NSSelectorFromString(@"targets"));
                if (![targets isKindOfClass:[NSArray class]]) continue;
                for (id target in targets) {
                    if ([target respondsToSelector:setURL])
                        ((void (*)(id, SEL, id))objc_msgSend)(target, setURL, sActiveShareFile);
                }
            }
        }
        @synchronized (sShareJobs) { [sActiveShareJob[@"batches"] addObjectsFromArray:batches]; }

        SEL queueSel = NSSelectorFromString(@"queueShareOperationsForBatches:addToTheater:");
        if (![self respondsToSelector:queueSel]) {
            sActiveShareJob[@"error"] = @"This Final Cut Pro cannot queue a share (no queueShareOperationsForBatches:addToTheater:).";
            return;
        }
        ((void (*)(id, SEL, id, BOOL))objc_msgSend)(self, queueSel, batches, NO);
        sActiveShareQueued = YES;
    } @catch (NSException *e) {
        sActiveShareJob[@"error"] = [NSString stringWithFormat:@"Final Cut Pro raised an exception queuing the share: %@", e.reason];
    }
}

// Installs the replacements once. They pass every call through unless a SpliceKit export
// is being queued or written. Main thread.
static NSString *SpliceKit_installShareHooks(void) {
    static NSString *failure = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class exporter = objc_getClass("FFSequenceExporter");
        SEL showSel = NSSelectorFromString(@"showSharePanelWithSources:destination:destinationURL:parentWindow:");
        if (!exporter || !class_getInstanceMethod(exporter, showSel)) {
            failure = @"This Final Cut Pro has no -[FFSequenceExporter showSharePanelWithSources:destination:destinationURL:parentWindow:]";
            return;
        }
        sOrigShowSharePanel = SpliceKit_swizzleMethod(exporter, showSel, (IMP)SpliceKit_share_showSharePanel);

        Class shareOp = objc_getClass("FFBackgroundShareOperation");
        SEL initSel = NSSelectorFromString(@"initWithBatch:andSnapshot:");
        if (shareOp && class_getInstanceMethod(shareOp, initSel)) {
            sOrigInitWithBatch = (SpliceKitInitWithBatchIMP)SpliceKit_swizzleMethod(shareOp, initSel,
                                                                                   (IMP)SpliceKit_share_initWithBatch);
        }

        Class ws = [NSWorkspace class];
        sOrigOpenURL = SpliceKit_swizzleMethod(ws, @selector(openURL:), (IMP)SpliceKit_share_openURL);
        sOrigRevealURLs = SpliceKit_swizzleMethod(ws, @selector(activateFileViewerSelectingURLs:), (IMP)SpliceKit_share_revealURLs);
        sOrigOpenURLConfig = SpliceKit_swizzleMethod(ws, NSSelectorFromString(@"openURL:configuration:completionHandler:"),
                                                     (IMP)SpliceKit_share_openURLConfig);
        sOrigOpenURLs = SpliceKit_swizzleMethod(ws, NSSelectorFromString(@"openURLs:withApplicationAtURL:configuration:completionHandler:"),
                                                (IMP)SpliceKit_share_openURLs);
        sOrigOpenFile = SpliceKit_swizzleMethod(ws, @selector(openFile:), (IMP)SpliceKit_share_openFile);
    });
    return failure;
}

// Shares [start, end) of the open timeline to `destination`, writing fileBase + FCP's
// extension, and adds what it queued to `job`. Leaves the range marked; the caller clears it.
// Main thread. Returns an error, or nil.
static NSString *SpliceKit_queueSilentShare(id timeline, id destination, CMTime start, CMTime end,
                                            NSURL *fileBase, NSMutableDictionary *job) {
    NSString *hookError = SpliceKit_installShareHooks();
    if (hookError) return hookError;
    id shareHelper = ((id (*)(id, SEL))objc_msgSend)(timeline, NSSelectorFromString(@"shareHelper"));
    SEL shareSel = NSSelectorFromString(@"_shareToDestination:isDefault:");
    if (![shareHelper respondsToSelector:shareSel]) return @"This Final Cut Pro has no share helper on the timeline.";

    // Mark the range the way Mark > Set Range Start / Set Range End do. The range end is
    // inclusive of the frame under the playhead, so the out mark goes one frame before `end`
    // (a 2 s range marked at 1 s and 3 s exported 61 frames at 30 fps).
    id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
    CMTime frame = SpliceKit_sequenceFrameDuration(sequence);
    CMTime lastFrame = end;
    if (frame.timescale > 0 && frame.value > 0 && CMTimeCompare(CMTimeSubtract(end, frame), start) > 0)
        lastFrame = CMTimeSubtract(end, frame);
    SpliceKit_seekAndMark(timeline, start, @"setSelectionStart:");
    SpliceKit_seekAndMark(timeline, lastFrame, @"setSelectionEnd:");

    sActiveShareJob = job;
    sActiveShareStart = start;
    sActiveShareEnd = end;
    sActiveShareFile = fileBase;
    sActiveShareQueued = NO;
    @try {
        ((void (*)(id, SEL, id, BOOL))objc_msgSend)(shareHelper, shareSel, destination, destination == nil);
    } @catch (NSException *e) {
        job[@"error"] = [NSString stringWithFormat:@"Final Cut Pro raised an exception starting the share: %@", e.reason];
    } @finally {
        sActiveShareJob = nil;
        sActiveShareFile = nil;
    }
    // Let FCP process events between shares.
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    if (job[@"error"]) return job[@"error"];
    if (!sActiveShareQueued) return @"Final Cut Pro did not open its share step for this range (is the timeline empty there?).";
    return nil;
}

// Mark > Clear Selected Ranges. Straight to the timeline module: the responder chain does
// not reach it while FCP is not frontmost.
static void SpliceKit_shareClearRange(id timeline) {
    SEL clearSel = NSSelectorFromString(@"clearSelection:");
    if ([timeline respondsToSelector:clearSel]) {
        ((void (*)(id, SEL, id))objc_msgSend)(timeline, clearSel, nil);
    } else {
        [NSApp sendAction:clearSel to:nil from:nil];
    }
}

static NSString *SpliceKit_shareSafeFileName(NSString *name) {
    NSString *safe = [[name ?: @"" stringByReplacingOccurrencesOfString:@"/" withString:@"-"]
                      stringByReplacingOccurrencesOfString:@":" withString:@"-"];
    safe = [safe stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return safe.length ? safe : @"Untitled";
}

// folder/name.ext that does not exist yet: "name", then "name 2", "name 3"...
static NSString *SpliceKit_shareFreeBaseName(NSURL *folder, NSString *name, NSArray<NSString *> *extensions) {
    NSString *candidate = name;
    NSUInteger n = 2;
    NSFileManager *fm = [NSFileManager defaultManager];
    for (;;) {
        BOOL taken = NO;
        for (NSString *ext in extensions) {
            NSString *path = [[folder URLByAppendingPathComponent:[candidate stringByAppendingPathExtension:ext]] path];
            if ([fm fileExistsAtPath:path]) { taken = YES; break; }
        }
        if (!taken) return candidate;
        candidate = [NSString stringWithFormat:@"%@ %lu", name, (unsigned long)n++];
    }
}

static void SpliceKit_restorePlayhead(id timeline, CMTime playhead) {
    if (playhead.timescale > 0 && [timeline respondsToSelector:@selector(setPlayheadTime:)])
        ((void (*)(id, SEL, CMTime))objc_msgSend)(timeline, @selector(setPlayheadTime:), playhead);
}

static CMTime SpliceKit_sharePlayhead(id timeline) {
    if (![timeline respondsToSelector:@selector(playheadTime)]) return kCMTimeInvalid;
    return ((CMTime (*)(id, SEL))STRET_MSG)(timeline, @selector(playheadTime));
}

#pragma mark - timeline.batchExport

// The primary storyline's clips (no transitions or gaps), each with its range.
static NSArray *SpliceKit_collectExportableClips(id primaryObj, NSSet *selectedSet) {
    SEL erSel = NSSelectorFromString(@"effectiveRangeOfObject:");
    if (![primaryObj respondsToSelector:erSel]) return nil;
    NSArray *allItems = ((id (*)(id, SEL))objc_msgSend)(primaryObj, @selector(containedItems));
    if (![allItems isKindOfClass:[NSArray class]]) return nil;

    Class transitionClass = objc_getClass("FFAnchoredTransition");
    NSMutableArray *clips = [NSMutableArray array];
    for (id item in allItems) {
        if (transitionClass && [item isKindOfClass:transitionClass]) continue;
        if ([NSStringFromClass([item class]) containsString:@"Gap"]) continue;
        if (selectedSet && ![selectedSet containsObject:item]) continue;
        @try {
            CMTimeRange range = ((CMTimeRange (*)(id, SEL, id))STRET_MSG)(primaryObj, erSel, item);
            NSString *name = @"Untitled";
            if ([item respondsToSelector:@selector(displayName)]) {
                id n = ((id (*)(id, SEL))objc_msgSend)(item, @selector(displayName));
                if (n) name = n;
            }
            CMTime endTime = SpliceKit_endTimeForRange(range);
            [clips addObject:@{
                @"name": name,
                @"startTime": SpliceKit_serializeCMTime(range.start),
                @"endTime": SpliceKit_serializeCMTime(endTime),
                @"startCMTime": [NSValue valueWithBytes:&range.start objCType:@encode(CMTime)],
                @"endCMTime": [NSValue valueWithBytes:&endTime objCType:@encode(CMTime)],
            }];
        } @catch (NSException *e) { /* skip */ }
    }
    return clips;
}

NSDictionary *SpliceKit_handleBatchExport(NSDictionary *params) {
    NSString *scope = params[@"scope"] ?: @"all";
    NSString *folderPath = params[@"folder"];

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) { result = @{@"error": @"No active timeline module"}; return; }
            id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
            if (!sequence) { result = @{@"error": @"No sequence in timeline"}; return; }
            id primaryObj = [sequence respondsToSelector:@selector(primaryObject)]
                ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject)) : nil;
            if (!primaryObj) { result = @{@"error": @"Cannot access primary storyline"}; return; }

            // `folder` is required: a folder picker run from inside the bridge's main-thread
            // call parks the main thread in a modal loop, and a save/open panel cannot be
            // confirmed over the bridge anyway.
            if (folderPath.length == 0) {
                result = @{@"error": @"batch_export needs a `folder` to export into. The "
                                     @"folder picker can only be answered by a person at the "
                                     @"machine, and a save/open panel cannot be confirmed "
                                     @"over the bridge. Pass folder=\"/path/to/output\"."};
                return;
            }
            NSURL *folderURL = [NSURL fileURLWithPath:[folderPath stringByExpandingTildeInPath]];
            [[NSFileManager defaultManager] createDirectoryAtURL:folderURL withIntermediateDirectories:YES
                                                      attributes:nil error:nil];

            NSSet *selectedSet = nil;
            if ([scope isEqualToString:@"selected"]) {
                SEL selSel = NSSelectorFromString(@"selectedItems:includeItemBeforePlayheadIfLast:");
                if ([timeline respondsToSelector:selSel]) {
                    id sel = ((id (*)(id, SEL, BOOL, BOOL))objc_msgSend)(timeline, selSel, NO, NO);
                    if ([sel isKindOfClass:[NSArray class]]) selectedSet = [NSSet setWithArray:sel];
                }
                if (selectedSet.count == 0) { result = @{@"error": @"No clips selected"}; return; }
            }

            id dest = ((id (*)(id, SEL))objc_msgSend)((id)objc_getClass("FFShareDestination"),
                                                      NSSelectorFromString(@"defaultUserDestination"));
            if (!dest) { result = @{@"error": @"No default share destination. Configure in File > Share > Add Destination."}; return; }

            NSArray *clips = SpliceKit_collectExportableClips(primaryObj, selectedSet);
            if (clips.count == 0) { result = @{@"error": @"No exportable clips"}; return; }

            NSString *hookError = SpliceKit_installShareHooks();
            if (hookError) { result = @{@"error": hookError}; return; }

            // Save only, for the length of the batch: the default destination may be set to
            // open the file in an app when it is done.
            SEL actionSel = NSSelectorFromString(@"action"), setActionSel = NSSelectorFromString(@"setAction:");
            id origAction = [dest respondsToSelector:actionSel] ? ((id (*)(id, SEL))objc_msgSend)(dest, actionSel) : nil;
            if ([dest respondsToSelector:setActionSel]) ((void (*)(id, SEL, id))objc_msgSend)(dest, setActionSel, nil);

            CMTime playhead = SpliceKit_sharePlayhead(timeline);
            NSMutableDictionary *job = SpliceKit_newShareJob(@"batch", folderURL);
            NSMutableArray *exportResults = [NSMutableArray array];
            NSInteger exported = 0;
            // No undo group: marking a range and sharing are not timeline edits.
            for (NSDictionary *clipInfo in clips) {
                CMTime startCMTime, endCMTime;
                [clipInfo[@"startCMTime"] getValue:&startCMTime];
                [clipInfo[@"endCMTime"] getValue:&endCMTime];
                NSString *baseName = SpliceKit_shareFreeBaseName(folderURL,
                    SpliceKit_shareSafeFileName(clipInfo[@"name"]), @[@"mov", @"mp4", @"m4v"]);
                [job removeObjectForKey:@"error"];
                NSURL *base = [folderURL URLByAppendingPathComponent:baseName];
                NSString *err = SpliceKit_queueSilentShare(timeline, nil, startCMTime, endCMTime, base, job);
                if (!err) {
                    exported++;
                    // The default destination picks the extension; exportStatus finds the file.
                    @synchronized (sShareJobs) {
                        if (!job[@"bases"]) job[@"bases"] = [NSMutableArray array];
                        [job[@"bases"] addObject:base.path];
                    }
                }
                [exportResults addObject:@{
                    @"name": clipInfo[@"name"],
                    @"startTime": clipInfo[@"startTime"],
                    @"endTime": clipInfo[@"endTime"],
                    @"status": err ? [@"error: " stringByAppendingString:err] : @"queued",
                }];
            }
            [job removeObjectForKey:@"error"];

            if ([dest respondsToSelector:setActionSel] && origAction)
                ((void (*)(id, SEL, id))objc_msgSend)(dest, setActionSel, origAction);
            SpliceKit_shareClearRange(timeline);
            SpliceKit_restorePlayhead(timeline, playhead);

            result = @{
                @"status": @"ok",
                @"jobId": job[@"jobId"],
                @"folder": folderURL.path ?: @"",
                @"exported": @(exported),
                @"total": @(clips.count),
                @"clips": exportResults,
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to batch export"};
}

#pragma mark - timeline.exportRange

// A copy of FCP's Export File destination, set to save only, writing a WAV (audio) or an
// H.264 movie with AAC audio (video). The user's own destinations are left as they are.
static id SpliceKit_exportRangeDestination(NSString *kind, NSString **extension, NSString **error) {
    Class destClass = objc_getClass("FFShareDestination");
    NSArray *all = destClass ? ((id (*)(id, SEL))objc_msgSend)((id)destClass, NSSelectorFromString(@"allDestinations")) : nil;
    Class exportMedia = objc_getClass("FFShareExportMediaDestination");
    id base = nil;
    for (id d in all) if (exportMedia && [d isKindOfClass:exportMedia]) { base = d; break; }
    if (!base) { *error = @"Final Cut Pro has no Export File destination."; return nil; }
    id dest = [base copy];
    if ([dest respondsToSelector:NSSelectorFromString(@"setAction:")])
        ((void (*)(id, SEL, id))objc_msgSend)(dest, NSSelectorFromString(@"setAction:"), nil);

    BOOL audio = [kind isEqualToString:@"audio"];
    // Export File's Format: 1 = Video and Audio, 3 = Audio Only (read from FCP 13: option 3
    // is the only one with isExportingAudio, the audio-only flag).
    ((void (*)(id, SEL, NSInteger))objc_msgSend)(dest, NSSelectorFromString(@"setExportOption:"), audio ? 3 : 1);
    NSString *listSel = audio ? @"audioStompSettings" : @"videoStompSettings";
    NSString *wantName = audio ? @"WAV" : @"H.264";
    NSArray *settings = ((id (*)(id, SEL))objc_msgSend)(dest, NSSelectorFromString(listSel));
    id chosen = nil;
    for (id s in settings) {
        NSString *name = [s respondsToSelector:@selector(name)] ? ((id (*)(id, SEL))objc_msgSend)(s, @selector(name)) : nil;
        if ([name isEqualToString:wantName]) { chosen = s; break; }
    }
    if (!chosen) { *error = [NSString stringWithFormat:@"Export File has no %@ format in this Final Cut Pro.", wantName]; return nil; }
    NSString *setSel = audio ? @"setAudioStompSetting:" : @"setVideoStompSetting:";
    ((void (*)(id, SEL, id))objc_msgSend)(dest, NSSelectorFromString(setSel), chosen);
    id ext = [chosen respondsToSelector:NSSelectorFromString(@"extension")]
        ? ((id (*)(id, SEL))objc_msgSend)(chosen, NSSelectorFromString(@"extension")) : nil;
    *extension = [ext isKindOfClass:[NSString class]] && [ext length] ? ext : (audio ? @"wav" : @"mov");
    return dest;
}

NSDictionary *SpliceKit_handleExportRange(NSDictionary *params) {
    id startParam = params[@"start"], endParam = params[@"end"];
    NSString *kind = [params[@"kind"] isKindOfClass:[NSString class]] ? [params[@"kind"] lowercaseString] : @"audio";
    NSString *path = [params[@"path"] isKindOfClass:[NSString class]] ? params[@"path"] : @"";
    if (![startParam isKindOfClass:[NSNumber class]] || ![endParam isKindOfClass:[NSNumber class]])
        return @{@"error": @"exportRange needs `start` and `end` in seconds."};
    double startSec = [startParam doubleValue], endSec = [endParam doubleValue];
    if (!(endSec > startSec) || startSec < 0)
        return @{@"error": [NSString stringWithFormat:@"The range %.3f-%.3f s is empty or negative.", startSec, endSec]};
    NSArray *kinds = [kind isEqualToString:@"both"] ? @[@"audio", @"video"]
                   : ([kind isEqualToString:@"audio"] || [kind isEqualToString:@"video"]) ? @[kind] : nil;
    if (!kinds) return @{@"error": [NSString stringWithFormat:@"Unknown kind \"%@\": use audio, video or both.", kind]};

    // `path`: a folder (ends in / or exists as one), or a file whose extension is dropped
    // for FCP's own. Empty: a folder under the temporary directory.
    NSURL *folder = nil; NSString *baseName = nil;
    NSString *expanded = [path stringByExpandingTildeInPath];
    BOOL isDir = NO;
    if (expanded.length == 0) {
        folder = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:@"SpliceKit Exports"] isDirectory:YES];
    } else if ([path hasSuffix:@"/"] || ([[NSFileManager defaultManager] fileExistsAtPath:expanded isDirectory:&isDir] && isDir)) {
        folder = [NSURL fileURLWithPath:expanded isDirectory:YES];
    } else {
        folder = [NSURL fileURLWithPath:[expanded stringByDeletingLastPathComponent] isDirectory:YES];
        baseName = [[expanded lastPathComponent] stringByDeletingPathExtension];
    }
    NSError *mkErr = nil;
    if (![[NSFileManager defaultManager] createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:&mkErr])
        return @{@"error": [NSString stringWithFormat:@"Cannot create %@: %@", folder.path, mkErr.localizedDescription]};

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) { result = @{@"error": @"No active timeline module"}; return; }
            id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
            if (!sequence) { result = @{@"error": @"No sequence in timeline"}; return; }

            // Frame-aligned: the share starts and ends on frames.
            CMTime fd = SpliceKit_sequenceFrameDuration(sequence);
            int32_t ts = fd.timescale > 0 ? fd.timescale : 600;
            double frame = fd.timescale > 0 && fd.value > 0 ? (double)fd.value / fd.timescale : 0;
            double s0 = frame > 0 ? round(startSec / frame) * frame : startSec;
            double s1 = frame > 0 ? round(endSec / frame) * frame : endSec;
            if (s1 <= s0) s1 = s0 + (frame > 0 ? frame : 0.04);
            CMTime start = SpliceKit_timeFromSeconds(s0, ts), end = SpliceKit_timeFromSeconds(s1, ts);

            id seqName = [sequence respondsToSelector:@selector(displayName)]
                ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(displayName)) : nil;
            NSString *name = baseName ?: [NSString stringWithFormat:@"%@ %.2f-%.2f",
                SpliceKit_shareSafeFileName(seqName), s0, s1];

            NSMutableDictionary *job = SpliceKit_newShareJob(kind, folder);
            job[@"start"] = @(s0); job[@"end"] = @(s1);
            CMTime playhead = SpliceKit_sharePlayhead(timeline);
            NSMutableArray *errors = [NSMutableArray array];
            NSMutableArray *extensions = [NSMutableArray array];
            NSMutableArray *dests = [NSMutableArray array];
            for (NSString *k in kinds) {
                NSString *ext = nil, *err = nil;
                id dest = SpliceKit_exportRangeDestination(k, &ext, &err);
                if (!dest) { [errors addObject:err]; continue; }
                [dests addObject:dest]; [extensions addObject:ext];
            }
            if (errors.count) { result = @{@"error": [errors componentsJoinedByString:@" "]}; return; }
            NSString *free = SpliceKit_shareFreeBaseName(folder, SpliceKit_shareSafeFileName(name), extensions);
            for (NSUInteger i = 0; i < dests.count; i++) {
                NSURL *base = [folder URLByAppendingPathComponent:free];
                NSString *err = SpliceKit_queueSilentShare(timeline, dests[i], start, end, base, job);
                if (err) { [errors addObject:[NSString stringWithFormat:@"%@: %@", kinds[i], err]]; continue; }
                @synchronized (sShareJobs) {
                    [job[@"files"] addObject:[[base URLByAppendingPathExtension:extensions[i]] path]];
                }
            }
            SpliceKit_shareClearRange(timeline);
            SpliceKit_restorePlayhead(timeline, playhead);
            if ([job[@"files"] count] == 0) {
                @synchronized (sShareJobs) { [sShareJobs removeObjectForKey:job[@"jobId"]]; }
                result = @{@"error": [errors componentsJoinedByString:@" "]};
                return;
            }
            NSMutableDictionary *r = [@{
                @"status": @"queued", @"jobId": job[@"jobId"], @"kind": kind,
                @"start": @(s0), @"end": @(s1), @"files": [job[@"files"] copy],
            } mutableCopy];
            if (errors.count) r[@"errors"] = errors;
            result = r;
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to export the range"};
}

#pragma mark - timeline.exportStatus

NSDictionary *SpliceKit_handleExportStatus(NSDictionary *params) {
    NSString *jobId = [params[@"jobId"] isKindOfClass:[NSString class]] ? params[@"jobId"] : nil;
    if (jobId.length == 0) {
        // No job named: every export since Final Cut Pro started, newest first.
        NSArray *ids;
        @synchronized (SpliceKit_shareJobs()) { ids = sShareJobs.allKeys; }
        ids = [ids sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
            return [@([[b componentsSeparatedByString:@"-"].lastObject integerValue])
                    compare:@([[a componentsSeparatedByString:@"-"].lastObject integerValue])];
        }];
        NSMutableArray *jobs = [NSMutableArray array];
        for (NSString *one in [ids subarrayWithRange:NSMakeRange(0, MIN(ids.count, (NSUInteger)20))])
            [jobs addObject:SpliceKit_handleExportStatus(@{@"jobId": one})];
        return @{@"jobs": jobs, @"count": @(ids.count)};
    }
    NSMutableDictionary *job = nil;
    @synchronized (SpliceKit_shareJobs()) { job = sShareJobs[jobId]; }
    if (!job) return @{@"error": [NSString stringWithFormat:@"No export %@ (exports are forgotten when Final Cut Pro quits).", jobId]};

    __block NSMutableDictionary *out = nil;
    SpliceKit_executeOnMainThread(^{
        NSArray *ops;
        @synchronized (sShareJobs) { ops = [job[@"operations"] copy]; }
        NSMutableArray *errors = [NSMutableArray array];
        double percent = 0;
        NSUInteger finished = 0, failed = 0, cancelled = 0;
        for (id op in ops) {
            BOOL done = SpliceKit_shareOperationFinished(op);
            // The task's progress runs 0-1 (1 when done); the share operation's own
            // percentDone stays 0 for an Export File share.
            NSOperation *task = SpliceKit_shareTask(op);
            id tp = nil;
            @try { tp = task ? [task valueForKey:@"progress"] : nil; } @catch (__unused NSException *e) {}
            double p = [tp respondsToSelector:@selector(doubleValue)] ? [tp doubleValue] * 100.0 : 0;
            if (!done) { percent += MIN(MAX(p, 0), 100); continue; }
            finished++; percent += 100;
            BOOL didCancel = [op respondsToSelector:NSSelectorFromString(@"didCancel")]
                && ((BOOL (*)(id, SEL))objc_msgSend)(op, NSSelectorFromString(@"didCancel"));
            BOOL ok = [op respondsToSelector:NSSelectorFromString(@"didShareCompleteSuccessfully")]
                && ((BOOL (*)(id, SEL))objc_msgSend)(op, NSSelectorFromString(@"didShareCompleteSuccessfully"));
            if (didCancel) { cancelled++; continue; }
            if (!ok) {
                failed++;
                id err = [op respondsToSelector:NSSelectorFromString(@"shareError")]
                    ? ((id (*)(id, SEL))objc_msgSend)(op, NSSelectorFromString(@"shareError")) : nil;
                [errors addObject:err ? [err localizedDescription] : @"Final Cut Pro reported the share failed without a reason."];
            }
        }
        NSString *state;
        if (ops.count == 0) state = -[job[@"created"] timeIntervalSinceNow] < 10 ? @"queued" : @"failed";
        else if (finished < ops.count) state = @"running";
        else if (cancelled == ops.count) state = @"cancelled";
        else if (failed) state = @"failed";
        else state = @"done";
        if (ops.count == 0 && [state isEqualToString:@"failed"])
            [errors addObject:@"Final Cut Pro never started this export (no share operation appeared in Background Tasks)."];
        out = [@{
            @"jobId": jobId, @"kind": job[@"kind"] ?: @"", @"state": state,
            @"percentDone": @(ops.count ? percent / ops.count : 0),
            @"operations": @(ops.count), @"finished": @(finished),
        } mutableCopy];
        if (job[@"start"]) { out[@"start"] = job[@"start"]; out[@"end"] = job[@"end"]; }
        if (errors.count) out[@"errors"] = errors;
        if (job[@"folder"]) out[@"folder"] = job[@"folder"];
    });

    // Each file, with its duration once written (read here, off the main thread).
    NSMutableArray *files = [NSMutableArray array];
    NSMutableArray *paths = [NSMutableArray array];
    NSArray *bases;
    @synchronized (sShareJobs) { [paths addObjectsFromArray:job[@"files"]]; bases = [job[@"bases"] copy]; }
    for (NSString *base in bases) {
        // folder/name plus whatever extension the destination gave it.
        NSString *folder = [base stringByDeletingLastPathComponent], *name = [base lastPathComponent];
        NSString *found = nil;
        for (NSString *entry in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:folder error:nil]) {
            if ([[entry stringByDeletingPathExtension] isEqualToString:name] && entry.pathExtension.length) {
                found = [folder stringByAppendingPathComponent:entry]; break;
            }
        }
        [paths addObject:found ?: base];
    }
    BOOL done = [out[@"state"] isEqualToString:@"done"];
    for (NSString *p in paths) {
        NSMutableDictionary *f = [@{@"path": p} mutableCopy];
        NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:p error:nil];
        f[@"exists"] = @(attrs != nil);
        if (attrs) f[@"bytes"] = attrs[NSFileSize] ?: @0;
        if (attrs && done) {
            AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:p] options:nil];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            CMTime d = asset.duration;
#pragma clang diagnostic pop
            if (CMTIME_IS_NUMERIC(d)) f[@"durationSeconds"] = @(CMTimeGetSeconds(d));
        }
        [files addObject:f];
    }
    if (files.count) out[@"files"] = files;
    if (done) {
        for (NSDictionary *f in files) {
            if (![f[@"exists"] boolValue]) {
                out[@"state"] = @"failed";
                out[@"errors"] = [(out[@"errors"] ?: @[]) arrayByAddingObject:
                    [NSString stringWithFormat:@"Final Cut Pro finished but %@ is not there.", f[@"path"]]];
            }
        }
    }
    return out;
}
