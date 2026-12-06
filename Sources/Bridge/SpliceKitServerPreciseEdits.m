//
//  SpliceKitServerPreciseEdits.m
//  SpliceKit - Precise cutting by clip handle: roll, slip and slide by an exact amount
//  (timeline.rollEdit / slipClip / slideClip), a freeze frame of an exact length
//  (timeline.freezeFrame), a speed ramp between two rates (timeline.speedRamp), a named
//  compound clip from handles (timeline.createCompoundClip) and multicam angles
//  (timeline.listMulticamAngles / setMulticamAngle).
//
//  How Final Cut Pro does these, read from Flexo (12.x / 13):
//
//  Roll, slip and slide are the same entry point as the ripple trim timeline.trimClip
//  uses, -[FFAnchoredSequence operationTrimEdit:endEdits:edgeType:byDelta:trimCommand:
//  trimFlags:temporalResolutionMode:animationHint:error:], with another trimCommand.
//  -[FFAnchoredSequence reportNameForTrimCommand:] names them: 1 Ripple, 2 Roll,
//  3 Resize, 4 Slip, 5 Slide. The edits each command takes are the ones Final Cut Pro's
//  own Trim-tool nudge (-[FFAnchoredTimelineModule _nudgeTrimWithDeltaCore:edgeType:
//  trimCommand:temporalResolution:], Comma / Period with the Trim tool) builds:
//    Roll:  startEdits = [clip after the edit point], endEdits = [clip before it].
//    Slip:  startEdits = [clip], endEdits = nil (the nudge drops the end edits for slip).
//    Slide: startEdits = [clip], endEdits = nil (the nudge turns a selection of the two
//           outer edit points into exactly this).
//  The nudge first asks -[FFAnchoredSequence constrainTrimEdit:endEdits:edgeType:byDelta:
//  trimCommand:temporalResolutionMode:error:], which shortens the delta to what the
//  media allows; SpliceKit asks it too and refuses instead of trimming less than asked.
//  The nudge then runs operationTrimEdit with trimFlags 2 inside actionBegin: /
//  actionEnd:save:error:, as timeline.trimClip does.
//  -[FFAnchoredSequence _operationTrimEditCalculateTimes:...] gives each command's
//  effect on the clip it is handed: roll moves the edit point by the delta; slip moves
//  the clip's start in its own media by MINUS the delta (so the API's "show later
//  material" is byDelta = -delta); slide leaves the clip's own range alone and moves it.
//
//  Freeze frame: -[FFAnchoredTimelineModule freezeCore:] (Edit > Add Freeze Frame) calls
//  -[FFAnchoredSequence actionInsertFreezeFrameAtTime:rootItem:toItems:endTime:error:]
//  with the playhead in the root item's time and the one clip under it. Its length is
//  Final Cut Pro's default; SpliceKit then ripple-trims the new freeze frame to the
//  requested length, both in one undo step.
//
//  Speed ramp: Modify > Retime on a range selection calls -[FFAnchoredSequence
//  actionRetimeSetRatePreset:rate:ripple:allowVariableSpeedRetiming:objectsAndNewRanges:
//  error:] with FigTimeRangeAndObject entries in the clip's own (local) time
//  (-[FFAnchoredTimelineModule applyRetimeSetRate:], _objectsAndRangesToRetimeFrom
//  RangeSelection). SpliceKit cuts the clip into equal steps and gives each its rate,
//  last step first so the earlier steps keep their local times.
//
//  Compound clip: -[FFAnchoredSequence actionCreateCompoundClip:multiClip:spine:error:]
//  is actionBegin: + containersForEdits:editsStartTime:excludeStorylines: +
//  operationCreateCompoundClip:container:createFlags: (which names the clip with FCP's
//  default name through _operationCreateCompoundClip:container:clipName:createFlags:
//  error:) + operationResolveLaneConflictsInContainer:excludedItems:error: +
//  actionEnd:save:error:. SpliceKit runs the same steps with the caller's name.
//
//  Multicam: the multicam clip on a timeline is an FFAnchoredAngle (isAngle). Its angles
//  are -availableMultiAngleObjects (each with -angleID and -displayName); the active
//  ones are -videoAngle and -audioAngles. Switching is what the Viewer's angle switch
//  does (-[FFPlayerVideoModule switchToAngleIndex:cut:]): -[FFAnchoredSequence
//  actionSwitchMultiAngles:rootItem:atTime:audioAngle:videoAngle:createBlade:
//  showOnlyObject:playing:toggleAngle:error:] with the angle's ID, nil for the side that
//  does not switch, createBlade YES for Cut and Switch.
//

#import "SpliceKitServerInternal.h"

// "obj_9: not found; obj_12: a transition ..." for a refusal's message.
static NSString *SKRejectedText(NSArray<NSDictionary *> *rejected) {
    NSMutableArray *parts = [NSMutableArray array];
    for (NSDictionary *row in rejected) {
        [parts addObject:[NSString stringWithFormat:@"%@: %@", row[@"handle"] ?: @"?", row[@"reason"] ?: @"rejected"]];
    }
    return [parts componentsJoinedByString:@"; "];
}

#pragma mark - Shared helpers

static const int kSKTrimCommandRipple = 1;
static const int kSKTrimCommandRoll = 2;
static const int kSKTrimCommandSlip = 4;
static const int kSKTrimCommandSlide = 5;

// The active timeline module, its sequence and the primary storyline; an error
// dictionary when one is missing.
static NSDictionary *SKPE_context(id *outTimeline, id *outSequence, id *outPrimary) {
    id timeline = SpliceKit_getActiveTimelineModule();
    if (!timeline) return @{@"error": @"No active timeline module"};
    id sequence = [timeline respondsToSelector:@selector(sequence)]
        ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence)) : nil;
    if (!sequence) return @{@"error": @"No sequence in timeline"};
    id primary = [sequence respondsToSelector:@selector(primaryObject)]
        ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject)) : nil;
    if (!primary) return @{@"error": @"Cannot access primary storyline"};
    if (outTimeline) *outTimeline = timeline;
    if (outSequence) *outSequence = sequence;
    if (outPrimary) *outPrimary = primary;
    return nil;
}

// The project's frame duration (1/30 s when the sequence does not say).
static CMTime SKPE_frameDuration(id sequence) {
    CMTime fd = SpliceKit_sequenceFrameDuration(sequence);
    if (fd.timescale > 0 && fd.value > 0) return fd;
    return (CMTime){100, 3000, kCMTimeFlags_Valid, 0};
}

static double SKPE_seconds(CMTime t) { return SpliceKit_secondsFromTime(t); }

// A whole number of frames as an exact CMTime.
static CMTime SKPE_frames(long long frames, CMTime frameDuration) {
    return (CMTime){frames * frameDuration.value, frameDuration.timescale, kCMTimeFlags_Valid, 0};
}

static NSDictionary *SKPE_rangeDict(double start, double duration) {
    return @{@"start": @(start), @"end": @(start + duration), @"duration": @(duration)};
}

static id SKPE_container(id item) {
    if (!item || ![item respondsToSelector:@selector(container)]) return nil;
    @try { return ((id (*)(id, SEL))objc_msgSend)(item, @selector(container)); }
    @catch (NSException *e) { return nil; }
}

static BOOL SKPE_isTransition(id item) {
    if (!item) return NO;
    if ([NSStringFromClass([item class]) containsString:@"Transition"]) return YES;
    return SpliceKit_boolForSelector(item, @"isTransition");
}

static BOOL SKPE_isGap(id item) {
    if (!item) return NO;
    return SpliceKit_boolForSelector(item, @"isGap") || SpliceKit_itemIsGapGenerator(item);
}

// The item's range in its container's own time (effectiveRangeOfObject:).
static BOOL SKPE_rangeInContainer(id container, id item, CMTimeRange *out) {
    return SpliceKit_tryReadTimelineRange(container, item, out);
}

// The neighbour of `item` in its storyline (previousItem: / nextItem: on the container).
static id SKPE_neighbour(id container, id item, BOOL next) {
    SEL sel = NSSelectorFromString(next ? @"nextItem:" : @"previousItem:");
    if (!container || ![container respondsToSelector:sel]) return nil;
    @try { return ((id (*)(id, SEL, id))objc_msgSend)(container, sel, item); }
    @catch (NSException *e) { return nil; }
}

// Media available beyond a clip's start point (head) and end point (tail), in its own
// time: clippedRange against unclippedRange. NO when either range is unreadable or the
// media has no real end (gaps, generators, titles answer huge ranges).
static BOOL SKPE_mediaHandles(id item, double *outHead, double *outTail) {
    CMTimeRange clipped, unclipped;
    if (!SpliceKit_tryReadCMTimeRangeSelector(item, @"clippedRange", &clipped)) return NO;
    if (!SpliceKit_tryReadCMTimeRangeSelector(item, @"unclippedRange", &unclipped)) return NO;
    double cs = SKPE_seconds(clipped.start), ce = cs + SKPE_seconds(clipped.duration);
    double us = SKPE_seconds(unclipped.start), ue = us + SKPE_seconds(unclipped.duration);
    if (!isfinite(us) || !isfinite(ue) || SKPE_seconds(unclipped.duration) > 86400.0 * 7) return NO;
    if (outHead) *outHead = MAX(0.0, cs - us);
    if (outTail) *outTail = MAX(0.0, ue - ce);
    return YES;
}

static NSDictionary *SKPE_handlesDict(id item) {
    double head = 0, tail = 0;
    if (!SKPE_mediaHandles(item, &head, &tail)) return nil;
    return @{@"head": @(head), @"tail": @(tail)};
}

// Final Cut Pro's own limit for a trim command: constrainTrimEdit shortens *delta to
// what the media and the neighbours allow (its Trim-tool nudge asks it the same way).
// NO when the sequence does not answer it.
static BOOL SKPE_fcpConstrain(id sequence, NSArray *startEdits, NSArray *endEdits, int trimCommand,
                              CMTime delta, CMTime *outConstrained) {
    SEL sel = NSSelectorFromString(@"constrainTrimEdit:endEdits:edgeType:byDelta:trimCommand:temporalResolutionMode:error:");
    if (![sequence respondsToSelector:sel]) return NO;
    id startArg = startEdits;
    id endArg = endEdits;
    CMTime constrained = delta;
    id constrainError = nil;
    @try {
        ((BOOL (*)(id, SEL, id *, id *, int, CMTime *, int, int, id *))objc_msgSend)(
            sequence, sel, &startArg, &endArg, 0, &constrained, trimCommand, 0, &constrainError);
    } @catch (NSException *e) {
        return NO;
    }
    if (constrained.timescale <= 0) return NO;
    if (outConstrained) *outConstrained = constrained;
    return YES;
}

// Run one operationTrimEdit with `trimCommand` as one undo step named `undoName` (or
// inside the open begin_edit group). Fills out[@"undoStep"...] and returns the error
// text, nil on success (the caller still verifies the result by re-reading ranges).
static NSString *SKPE_runTrimCommand(id sequence, NSArray *startEdits, NSArray *endEdits,
                                     int trimCommand, CMTime delta, NSString *undoName,
                                     NSMutableDictionary *out) {
    SEL trimSel = NSSelectorFromString(
        @"operationTrimEdit:endEdits:edgeType:byDelta:trimCommand:trimFlags:temporalResolutionMode:animationHint:error:");
    if (![sequence respondsToSelector:trimSel]) {
        return @"Sequence does not respond to operationTrimEdit:endEdits:edgeType:byDelta:trimCommand:trimFlags:temporalResolutionMode:animationHint:error:";
    }
    NSMethodSignature *sig = [sequence methodSignatureForSelector:trimSel];
    if (!sig) return @"No method signature for operationTrimEdit";

    SEL beginSel = NSSelectorFromString(@"actionBegin:");
    SEL endSel = NSSelectorFromString(@"actionEnd:save:error:");
    BOOL openedStep = NO;
    NSString *stepUnavailable = nil;
    if (sOpenEditGroupName) {
        // The open begin_edit group's step covers it.
    } else if (![sequence respondsToSelector:beginSel] || ![sequence respondsToSelector:endSel]) {
        stepUnavailable = @"the sequence does not answer actionBegin: / actionEnd:save:error:";
    } else {
        @try {
            ((void (*)(id, SEL, id))objc_msgSend)(sequence, beginSel, undoName);
            openedStep = YES;
        } @catch (NSException *e) {
            stepUnavailable = [NSString stringWithFormat:@"actionBegin: raised: %@", e.reason ?: @"exception"];
        }
    }

    BOOL ok = NO;
    NSString *invokeError = nil;
    NSError * __autoreleasing trimError = nil;
    @try {
        if ([sequence respondsToSelector:@selector(beginEditing)]) {
            ((void (*)(id, SEL))objc_msgSend)(sequence, @selector(beginEditing));
        }
        id startArg = startEdits;
        id endArg = endEdits;
        int edgeType = 0;
        int command = trimCommand;
        int trimFlags = 2;      // what Final Cut Pro's own nudge and edge drag pass
        int temporalRes = 0;
        id animHint = nil;
        NSError * __autoreleasing *trimErrorPtr = &trimError;
        CMTime deltaArg = delta;
        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
        [inv setTarget:sequence];
        [inv setSelector:trimSel];
        [inv setArgument:&startArg atIndex:2];
        [inv setArgument:&endArg atIndex:3];
        [inv setArgument:&edgeType atIndex:4];
        [inv setArgument:&deltaArg atIndex:5];
        [inv setArgument:&command atIndex:6];
        [inv setArgument:&trimFlags atIndex:7];
        [inv setArgument:&temporalRes atIndex:8];
        [inv setArgument:&animHint atIndex:9];
        [inv setArgument:&trimErrorPtr atIndex:10];
        [inv invoke];
        [inv getReturnValue:&ok];
    } @catch (NSException *e) {
        invokeError = e.reason ?: @"operationTrimEdit raised an exception";
    } @finally {
        if ([sequence respondsToSelector:@selector(endEditing)]) {
            @try { ((void (*)(id, SEL))objc_msgSend)(sequence, @selector(endEditing)); }
            @catch (NSException *e) {}
        }
        if (openedStep) {
            NSError *endErr = nil;
            NSString *stepError = nil;
            @try {
                if (SpliceKit_selectorReturnsBOOL(sequence, endSel)) {
                    BOOL endOK = ((BOOL (*)(id, SEL, id, BOOL, NSError **))objc_msgSend)(
                        sequence, endSel, undoName, YES, &endErr);
                    if (!endOK && !endErr) stepError = @"actionEnd:save:error: returned NO";
                } else {
                    ((void (*)(id, SEL, id, BOOL, NSError **))objc_msgSend)(sequence, endSel, undoName, YES, &endErr);
                }
            } @catch (NSException *e) {
                stepError = e.reason ?: @"actionEnd:save:error: raised an exception";
            }
            if (endErr) stepError = endErr.localizedDescription ?: [endErr description];
            out[@"undoStep"] = undoName;
            if (stepError) out[@"undoStepError"] = stepError;
        }
    }
    if (!openedStep) {
        if (sOpenEditGroupName) {
            out[@"undoStep"] = sOpenEditGroupName;
            out[@"undoStepNote"] = @"inside the open begin_edit group; end_edit closes the step";
        } else {
            out[@"undoStepNote"] = [NSString stringWithFormat:@"%@, so no undo step could be registered",
                                    stepUnavailable ?: @"no undo step was opened"];
        }
    }
    out[@"returnedOK"] = @(ok);
    if (invokeError) return invokeError;
    if (trimError) return trimError.localizedDescription ?: [trimError description];
    if (!ok) return @"operationTrimEdit returned NO";
    return nil;
}

// Resolve `handle` to a clip that may be trimmed: not a transition, not a storyline,
// with a readable timeline range. Returns nil and fills *outError otherwise.
static id SKPE_resolveClip(NSString *handle, id primary, NSString *what, CMTimeRange *outRange,
                           NSString **outError) {
    if (handle.length == 0) {
        *outError = @"handle parameter required (a clip handle from timeline.getDetailedState)";
        return nil;
    }
    CMTimeRange range;
    NSString *resolveError = nil;
    id item = SpliceKit_handleResolveTimelineClip(handle, primary, &range, &resolveError);
    if (!item) { *outError = resolveError ?: @"clip is not in the active sequence"; return nil; }
    if (range.start.timescale <= 0 || range.duration.timescale <= 0) {
        *outError = [NSString stringWithFormat:@"the clip's timeline range could not be determined (nested connected clip); %@ needs a clip on a storyline", what];
        return nil;
    }
    NSString *cls = NSStringFromClass([item class]) ?: @"";
    if (SKPE_isTransition(item)) {
        *outError = [NSString stringWithFormat:@"%@ is a transition; %@ works on clips", cls, what];
        return nil;
    }
    if (item == primary || SpliceKit_boolForSelector(item, @"isConnectedStoryline")) {
        *outError = [NSString stringWithFormat:@"%@ is a storyline; %@ works on the clips inside it", cls, what];
        return nil;
    }
    if (outRange) *outRange = range;
    return item;
}

// Absolute (timeline) range of a sibling of `item` in the same container: the
// container-local range shifted by the offset `item` shows between local and absolute.
static BOOL SKPE_siblingAbsoluteRange(id container, id item, CMTimeRange itemAbs, id sibling,
                                      double *outStart, double *outDuration) {
    CMTimeRange itemLocal, sibLocal;
    if (!SKPE_rangeInContainer(container, item, &itemLocal)) return NO;
    if (!SKPE_rangeInContainer(container, sibling, &sibLocal)) return NO;
    double offset = SKPE_seconds(itemAbs.start) - SKPE_seconds(itemLocal.start);
    if (outStart) *outStart = SKPE_seconds(sibLocal.start) + offset;
    if (outDuration) *outDuration = SKPE_seconds(sibLocal.duration);
    return YES;
}

// The offset between a container's own time and timeline time, read from `item`
// before an edit. Roll, slip and slide never move the container itself, so the same
// offset turns container ranges back into timeline ranges after the edit.
static double SKPE_containerOffset(id container, id item, CMTimeRange itemAbs) {
    CMTimeRange local;
    if (!SKPE_rangeInContainer(container, item, &local)) return 0;
    return SKPE_seconds(itemAbs.start) - SKPE_seconds(local.start);
}

static BOOL SKPE_absRange(id container, id obj, double offset, double *outStart, double *outDuration) {
    CMTimeRange local;
    if (!SKPE_rangeInContainer(container, obj, &local)) return NO;
    if (outStart) *outStart = SKPE_seconds(local.start) + offset;
    if (outDuration) *outDuration = SKPE_seconds(local.duration);
    return YES;
}

// Parse a delta (deltaSeconds | toSeconds relative to `current`) and snap it to frames.
static NSString *SKPE_parseDelta(NSDictionary *params, BOOL allowTo, double current, double frameSeconds,
                                 double *outRequested, long long *outFrames) {
    BOOL hasDelta = [params[@"deltaSeconds"] isKindOfClass:[NSNumber class]];
    BOOL hasTo = allowTo && [params[@"toSeconds"] isKindOfClass:[NSNumber class]];
    if (allowTo && hasDelta == hasTo) return @"provide exactly one of deltaSeconds or toSeconds";
    if (!allowTo && !hasDelta) return @"deltaSeconds parameter required";
    double requested = hasDelta ? [params[@"deltaSeconds"] doubleValue]
                                : ([params[@"toSeconds"] doubleValue] - current);
    if (!isfinite(requested)) return @"deltaSeconds / toSeconds must be a finite number";
    if (fabs(requested) > 1000000.0) return @"delta out of range (limit 1000000 s)";
    if (fabs(requested) < frameSeconds / 2.0) {
        return [NSString stringWithFormat:@"no-op: requested delta %.4fs is less than half a frame (%.4fs)",
                requested, frameSeconds / 2.0];
    }
    long long frames = llround(requested / frameSeconds);
    if (frames == 0) frames = requested > 0 ? 1 : -1;
    *outRequested = requested;
    *outFrames = frames;
    return nil;
}

// The FCP limit check shared by the three commands: refuses when constrainTrimEdit
// shortens the delta by half a frame or more.
static NSString *SKPE_checkFcpLimit(id sequence, NSArray *startEdits, NSArray *endEdits, int command,
                                    CMTime fcpDelta, double fcpDeltaSeconds, double frameSeconds,
                                    NSMutableDictionary *info) {
    CMTime constrained;
    if (!SKPE_fcpConstrain(sequence, startEdits, endEdits, command, fcpDelta, &constrained)) {
        info[@"fcpLimitChecked"] = @NO;
        return nil;
    }
    double allowed = SKPE_seconds(constrained);
    info[@"fcpLimitChecked"] = @YES;
    info[@"fcpAllowedDelta"] = @(allowed);
    if (fabs(allowed - fcpDeltaSeconds) >= frameSeconds / 2.0) {
        return [NSString stringWithFormat:@"Final Cut Pro allows at most %.4fs of this %.4fs move (not enough media or neighbouring clip length)",
                fabs(allowed), fabs(fcpDeltaSeconds)];
    }
    return nil;
}

static NSDictionary *SKPE_failure(NSString *error, NSDictionary *info) {
    NSMutableDictionary *out = [info mutableCopy] ?: [NSMutableDictionary dictionary];
    out[@"error"] = error ?: @"failed";
    return out;
}

#pragma mark - timeline.rollEdit

// timeline.rollEdit — move the edit point between a clip and its neighbour by an exact
// amount (FCP: Roll edit, the Trim tool on an edit point). The two clips' total
// duration stays the same; nothing else moves.
//   params: handle, edge ("start" | "end"), exactly one of deltaSeconds | toSeconds,
//           dryRun
NSDictionary *SpliceKit_handleTimelineRollEdit(NSDictionary *params) {
    NSString *handle = [params[@"handle"] isKindOfClass:[NSString class]] ? params[@"handle"] : nil;
    NSString *edge = [params[@"edge"] isKindOfClass:[NSString class]] ? [params[@"edge"] lowercaseString] : nil;
    if (![edge isEqualToString:@"start"] && ![edge isEqualToString:@"end"]) {
        return @{@"error": @"edge parameter required: \"start\" (the edit point before the clip) or \"end\" (after it)"};
    }
    BOOL dryRun = [params[@"dryRun"] boolValue];
    BOOL atEnd = [edge isEqualToString:@"end"];

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = nil, sequence = nil, primary = nil;
            NSDictionary *ctxError = SKPE_context(&timeline, &sequence, &primary);
            if (ctxError) { result = ctxError; return; }

            CMTimeRange itemAbs;
            NSString *err = nil;
            id item = SKPE_resolveClip(handle, primary, @"roll_edit", &itemAbs, &err);
            if (!item) { result = @{@"error": err, @"handle": handle ?: @""}; return; }

            id container = SKPE_container(item);
            id other = SKPE_neighbour(container, item, atEnd);
            NSString *name = SpliceKit_displayNameForItem(item) ?: @"";
            if (!other) {
                result = @{@"error": [NSString stringWithFormat:
                    @"'%@' has no clip %@ it in its storyline; a roll needs a clip on both sides of the edit point (use trim_clip for a ripple trim)",
                    name, atEnd ? @"after" : @"before"], @"handle": handle};
                return;
            }
            if (SKPE_isTransition(other)) {
                result = @{@"error": @"a transition sits on this edit point; roll_edit does not roll through a transition (remove it, roll, then apply_transition again)",
                           @"handle": handle};
                return;
            }
            id left = atEnd ? item : other;      // the clip before the edit point
            id right = atEnd ? other : item;     // the clip after it

            double itemStart = SKPE_seconds(itemAbs.start), itemDur = SKPE_seconds(itemAbs.duration);
            double otherStart = 0, otherDur = 0;
            if (!SKPE_siblingAbsoluteRange(container, item, itemAbs, other, &otherStart, &otherDur)) {
                result = @{@"error": @"could not read the neighbouring clip's range", @"handle": handle};
                return;
            }
            double leftStart = atEnd ? itemStart : otherStart, leftDur = atEnd ? itemDur : otherDur;
            double rightStart = atEnd ? otherStart : itemStart, rightDur = atEnd ? otherDur : itemDur;
            double editPoint = leftStart + leftDur;

            CMTime frameDuration = SKPE_frameDuration(sequence);
            double frameSeconds = MAX(0.001, SKPE_seconds(frameDuration));
            double requested = 0;
            long long frames = 0;
            NSString *deltaError = SKPE_parseDelta(params, YES, editPoint, frameSeconds, &requested, &frames);
            if (deltaError) { result = @{@"error": deltaError, @"handle": handle, @"editPoint": @(editPoint)}; return; }
            double delta = (double)frames * frameSeconds;

            NSMutableDictionary *info = [NSMutableDictionary dictionary];
            info[@"handle"] = handle;
            info[@"name"] = name;
            info[@"edge"] = edge;
            info[@"trimCommand"] = @"roll";
            info[@"requestedDelta"] = @(requested);
            info[@"deltaSeconds"] = @(delta);
            info[@"deltaFrames"] = @(frames);
            info[@"frameSeconds"] = @(frameSeconds);
            info[@"editPointBefore"] = @(editPoint);
            info[@"editPointProjected"] = @(editPoint + delta);
            NSMutableDictionary *leftInfo = [@{@"handle": SpliceKit_storeHandle(left) ?: @"",
                                               @"name": SpliceKit_displayNameForItem(left) ?: @"",
                                               @"before": SKPE_rangeDict(leftStart, leftDur),
                                               @"projected": SKPE_rangeDict(leftStart, leftDur + delta)} mutableCopy];
            NSMutableDictionary *rightInfo = [@{@"handle": SpliceKit_storeHandle(right) ?: @"",
                                                @"name": SpliceKit_displayNameForItem(right) ?: @"",
                                                @"before": SKPE_rangeDict(rightStart, rightDur),
                                                @"projected": SKPE_rangeDict(rightStart + delta, rightDur - delta)} mutableCopy];
            NSDictionary *leftHandles = SKPE_isGap(left) ? nil : SKPE_handlesDict(left);
            NSDictionary *rightHandles = SKPE_isGap(right) ? nil : SKPE_handlesDict(right);
            if (leftHandles) leftInfo[@"mediaHandles"] = leftHandles;
            if (rightHandles) rightInfo[@"mediaHandles"] = rightHandles;
            info[@"left"] = leftInfo;
            info[@"right"] = rightInfo;

            if (leftDur + delta < frameSeconds - 1e-9 || rightDur - delta < frameSeconds - 1e-9) {
                result = SKPE_failure([NSString stringWithFormat:
                    @"roll would leave a clip shorter than one frame: '%@' %.4fs -> %.4fs, '%@' %.4fs -> %.4fs",
                    leftInfo[@"name"], leftDur, leftDur + delta, rightInfo[@"name"], rightDur, rightDur - delta], info);
                return;
            }
            // Media: a later edit point extends the left clip's end (its tail), an earlier
            // one extends the right clip's start (its head).
            if (delta > 0 && leftHandles && [leftHandles[@"tail"] doubleValue] + frameSeconds / 2.0 < delta) {
                result = SKPE_failure([NSString stringWithFormat:
                    @"not enough media: '%@' has %.4fs of media after its end point, the roll needs %.4fs",
                    leftInfo[@"name"], [leftHandles[@"tail"] doubleValue], delta], info);
                return;
            }
            if (delta < 0 && rightHandles && [rightHandles[@"head"] doubleValue] + frameSeconds / 2.0 < -delta) {
                result = SKPE_failure([NSString stringWithFormat:
                    @"not enough media: '%@' has %.4fs of media before its start point, the roll needs %.4fs",
                    rightInfo[@"name"], [rightHandles[@"head"] doubleValue], -delta], info);
                return;
            }

            CMTime deltaTime = SKPE_frames(frames, frameDuration);
            NSArray *startEdits = @[right];
            NSArray *endEdits = @[left];
            NSString *limitError = SKPE_checkFcpLimit(sequence, startEdits, endEdits, kSKTrimCommandRoll,
                                                      deltaTime, delta, frameSeconds, info);
            if (limitError) { result = SKPE_failure(limitError, info); return; }

            if (dryRun) {
                info[@"dryRun"] = @YES;
                result = info;
                return;
            }

            double offset = SKPE_containerOffset(container, item, itemAbs);
            NSString *runError = SKPE_runTrimCommand(sequence, startEdits, endEdits, kSKTrimCommandRoll,
                                                     deltaTime, @"Roll", info);
            double lS = leftStart, lD = leftDur, rS = rightStart, rD = rightDur;
            BOOL readable = SKPE_absRange(container, left, offset, &lS, &lD) &&
                            SKPE_absRange(container, right, offset, &rS, &rD);
            leftInfo[@"after"] = SKPE_rangeDict(lS, lD);
            rightInfo[@"after"] = SKPE_rangeDict(rS, rD);
            double editAfter = lS + lD;
            info[@"editPointAfter"] = @(editAfter);
            info[@"appliedDelta"] = @(editAfter - editPoint);
            double half = frameSeconds / 2.0;
            if (!runError) {
                if (!readable) runError = @"the clips' ranges could not be re-read after the roll";
                else if (fabs((editAfter - editPoint) - delta) >= half) {
                    runError = [NSString stringWithFormat:@"the edit point moved %+.4fs, %+.4fs was asked",
                                editAfter - editPoint, delta];
                } else if (fabs(lS - leftStart) >= half || fabs((rS + rD) - (rightStart + rightDur)) >= half) {
                    runError = @"the outer edges of the two clips moved; this was not a roll";
                }
            }
            if (runError) { info[@"status"] = @"failed"; result = SKPE_failure(runError, info); return; }
            info[@"status"] = @"ok";
            result = info;
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason], @"handle": handle ?: @""};
        }
    });
    return result ?: @{@"error": @"Failed to roll the edit point"};
}

#pragma mark - timeline.slipClip

// timeline.slipClip — change which part of the source media a clip shows, by an exact
// amount, without moving it or changing its duration (FCP: Slip edit, the Trim tool
// in the middle of a clip).
//   params: handle, deltaSeconds (+ = show later material), dryRun
NSDictionary *SpliceKit_handleTimelineSlipClip(NSDictionary *params) {
    NSString *handle = [params[@"handle"] isKindOfClass:[NSString class]] ? params[@"handle"] : nil;
    BOOL dryRun = [params[@"dryRun"] boolValue];

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = nil, sequence = nil, primary = nil;
            NSDictionary *ctxError = SKPE_context(&timeline, &sequence, &primary);
            if (ctxError) { result = ctxError; return; }

            CMTimeRange itemAbs;
            NSString *err = nil;
            id item = SKPE_resolveClip(handle, primary, @"slip_clip", &itemAbs, &err);
            if (!item) { result = @{@"error": err, @"handle": handle ?: @""}; return; }
            NSString *name = SpliceKit_displayNameForItem(item) ?: @"";
            if (SKPE_isGap(item)) {
                result = @{@"error": @"a gap has no media to slip", @"handle": handle};
                return;
            }

            CMTime frameDuration = SKPE_frameDuration(sequence);
            double frameSeconds = MAX(0.001, SKPE_seconds(frameDuration));
            double requested = 0;
            long long frames = 0;
            NSString *deltaError = SKPE_parseDelta(params, NO, 0, frameSeconds, &requested, &frames);
            if (deltaError) { result = @{@"error": deltaError, @"handle": handle}; return; }
            double delta = (double)frames * frameSeconds;

            CMTimeRange clippedBefore;
            BOOL haveClipped = SpliceKit_tryReadCMTimeRangeSelector(item, @"clippedRange", &clippedBefore);
            double start = SKPE_seconds(itemAbs.start), dur = SKPE_seconds(itemAbs.duration);
            NSMutableDictionary *info = [NSMutableDictionary dictionary];
            info[@"handle"] = handle;
            info[@"name"] = name;
            info[@"trimCommand"] = @"slip";
            info[@"requestedDelta"] = @(requested);
            info[@"deltaSeconds"] = @(delta);
            info[@"deltaFrames"] = @(frames);
            info[@"frameSeconds"] = @(frameSeconds);
            info[@"timelineRange"] = SKPE_rangeDict(start, dur);
            if (haveClipped) {
                double s = SKPE_seconds(clippedBefore.start), d = SKPE_seconds(clippedBefore.duration);
                info[@"sourceBefore"] = SKPE_rangeDict(s, d);
                info[@"sourceProjected"] = SKPE_rangeDict(s + delta, d);
            }
            NSDictionary *handles = SKPE_handlesDict(item);
            if (handles) info[@"mediaHandles"] = handles;
            if (handles && delta > 0 && [handles[@"tail"] doubleValue] + frameSeconds / 2.0 < delta) {
                result = SKPE_failure([NSString stringWithFormat:
                    @"not enough media: '%@' has %.4fs of media after its end point, the slip needs %.4fs",
                    name, [handles[@"tail"] doubleValue], delta], info);
                return;
            }
            if (handles && delta < 0 && [handles[@"head"] doubleValue] + frameSeconds / 2.0 < -delta) {
                result = SKPE_failure([NSString stringWithFormat:
                    @"not enough media: '%@' has %.4fs of media before its start point, the slip needs %.4fs",
                    name, [handles[@"head"] doubleValue], -delta], info);
                return;
            }

            // FCP's slip moves the clip's start in its media by MINUS byDelta.
            CMTime fcpDelta = SKPE_frames(-frames, frameDuration);
            NSArray *startEdits = @[item];
            NSString *limitError = SKPE_checkFcpLimit(sequence, startEdits, nil, kSKTrimCommandSlip,
                                                      fcpDelta, -delta, frameSeconds, info);
            if (limitError) { result = SKPE_failure(limitError, info); return; }
            if (dryRun) { info[@"dryRun"] = @YES; result = info; return; }

            id container = SKPE_container(item);
            double offset = SKPE_containerOffset(container, item, itemAbs);
            NSString *runError = SKPE_runTrimCommand(sequence, startEdits, nil, kSKTrimCommandSlip,
                                                     fcpDelta, @"Slip", info);
            double half = frameSeconds / 2.0;
            double aStart = start, aDur = dur;
            BOOL readable = SKPE_absRange(container, item, offset, &aStart, &aDur);
            info[@"timelineRangeAfter"] = SKPE_rangeDict(aStart, aDur);
            CMTimeRange clippedAfter;
            if (haveClipped && SpliceKit_tryReadCMTimeRangeSelector(item, @"clippedRange", &clippedAfter)) {
                double s = SKPE_seconds(clippedAfter.start), d = SKPE_seconds(clippedAfter.duration);
                info[@"sourceAfter"] = SKPE_rangeDict(s, d);
                info[@"appliedDelta"] = @(s - SKPE_seconds(clippedBefore.start));
                if (!runError && fabs((s - SKPE_seconds(clippedBefore.start)) - delta) >= half) {
                    runError = [NSString stringWithFormat:@"the clip's media moved %+.4fs, %+.4fs was asked",
                                s - SKPE_seconds(clippedBefore.start), delta];
                }
            }
            if (!runError && readable && (fabs(aStart - start) >= half || fabs(aDur - dur) >= half)) {
                runError = @"the clip moved or changed duration; this was not a slip";
            }
            if (runError) { info[@"status"] = @"failed"; result = SKPE_failure(runError, info); return; }
            info[@"status"] = @"ok";
            result = info;
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason], @"handle": handle ?: @""};
        }
    });
    return result ?: @{@"error": @"Failed to slip the clip"};
}

#pragma mark - timeline.slideClip

// timeline.slideClip — move a clip between its neighbours by an exact amount (FCP:
// Slide edit, Option-drag with the Trim tool). The clip keeps its media and duration;
// the clip before it gets longer or shorter and the clip after it the opposite.
//   params: handle, deltaSeconds (+ = later), dryRun
NSDictionary *SpliceKit_handleTimelineSlideClip(NSDictionary *params) {
    NSString *handle = [params[@"handle"] isKindOfClass:[NSString class]] ? params[@"handle"] : nil;
    BOOL dryRun = [params[@"dryRun"] boolValue];

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = nil, sequence = nil, primary = nil;
            NSDictionary *ctxError = SKPE_context(&timeline, &sequence, &primary);
            if (ctxError) { result = ctxError; return; }

            CMTimeRange itemAbs;
            NSString *err = nil;
            id item = SKPE_resolveClip(handle, primary, @"slide_clip", &itemAbs, &err);
            if (!item) { result = @{@"error": err, @"handle": handle ?: @""}; return; }
            NSString *name = SpliceKit_displayNameForItem(item) ?: @"";
            id container = SKPE_container(item);
            id prev = SKPE_neighbour(container, item, NO);
            id next = SKPE_neighbour(container, item, YES);
            if (!prev || !next) {
                result = @{@"error": [NSString stringWithFormat:
                    @"'%@' needs a clip on both sides in its storyline to slide (it has none %@)",
                    name, !prev ? @"before it" : @"after it"], @"handle": handle};
                return;
            }
            if (SKPE_isTransition(prev) || SKPE_isTransition(next)) {
                result = @{@"error": @"a transition touches this clip; slide_clip does not slide through a transition (remove it, slide, then apply_transition again)",
                           @"handle": handle};
                return;
            }

            CMTime frameDuration = SKPE_frameDuration(sequence);
            double frameSeconds = MAX(0.001, SKPE_seconds(frameDuration));
            double requested = 0;
            long long frames = 0;
            NSString *deltaError = SKPE_parseDelta(params, NO, 0, frameSeconds, &requested, &frames);
            if (deltaError) { result = @{@"error": deltaError, @"handle": handle}; return; }
            double delta = (double)frames * frameSeconds;

            double start = SKPE_seconds(itemAbs.start), dur = SKPE_seconds(itemAbs.duration);
            double pS = 0, pD = 0, nS = 0, nD = 0;
            if (!SKPE_siblingAbsoluteRange(container, item, itemAbs, prev, &pS, &pD) ||
                !SKPE_siblingAbsoluteRange(container, item, itemAbs, next, &nS, &nD)) {
                result = @{@"error": @"could not read the neighbouring clips' ranges", @"handle": handle};
                return;
            }
            NSMutableDictionary *info = [NSMutableDictionary dictionary];
            info[@"handle"] = handle;
            info[@"name"] = name;
            info[@"trimCommand"] = @"slide";
            info[@"requestedDelta"] = @(requested);
            info[@"deltaSeconds"] = @(delta);
            info[@"deltaFrames"] = @(frames);
            info[@"frameSeconds"] = @(frameSeconds);
            info[@"before"] = SKPE_rangeDict(start, dur);
            info[@"projected"] = SKPE_rangeDict(start + delta, dur);
            NSMutableDictionary *prevInfo = [@{@"handle": SpliceKit_storeHandle(prev) ?: @"",
                                               @"name": SpliceKit_displayNameForItem(prev) ?: @"",
                                               @"before": SKPE_rangeDict(pS, pD),
                                               @"projected": SKPE_rangeDict(pS, pD + delta)} mutableCopy];
            NSMutableDictionary *nextInfo = [@{@"handle": SpliceKit_storeHandle(next) ?: @"",
                                               @"name": SpliceKit_displayNameForItem(next) ?: @"",
                                               @"before": SKPE_rangeDict(nS, nD),
                                               @"projected": SKPE_rangeDict(nS + delta, nD - delta)} mutableCopy];
            NSDictionary *prevHandles = SKPE_isGap(prev) ? nil : SKPE_handlesDict(prev);
            NSDictionary *nextHandles = SKPE_isGap(next) ? nil : SKPE_handlesDict(next);
            if (prevHandles) prevInfo[@"mediaHandles"] = prevHandles;
            if (nextHandles) nextInfo[@"mediaHandles"] = nextHandles;
            info[@"previous"] = prevInfo;
            info[@"next"] = nextInfo;

            if (pD + delta < frameSeconds - 1e-9 || nD - delta < frameSeconds - 1e-9) {
                result = SKPE_failure([NSString stringWithFormat:
                    @"slide would leave a neighbouring clip shorter than one frame: '%@' %.4fs -> %.4fs, '%@' %.4fs -> %.4fs",
                    prevInfo[@"name"], pD, pD + delta, nextInfo[@"name"], nD, nD - delta], info);
                return;
            }
            if (delta > 0 && prevHandles && [prevHandles[@"tail"] doubleValue] + frameSeconds / 2.0 < delta) {
                result = SKPE_failure([NSString stringWithFormat:
                    @"not enough media: '%@' (before the clip) has %.4fs of media after its end point, the slide needs %.4fs",
                    prevInfo[@"name"], [prevHandles[@"tail"] doubleValue], delta], info);
                return;
            }
            if (delta < 0 && nextHandles && [nextHandles[@"head"] doubleValue] + frameSeconds / 2.0 < -delta) {
                result = SKPE_failure([NSString stringWithFormat:
                    @"not enough media: '%@' (after the clip) has %.4fs of media before its start point, the slide needs %.4fs",
                    nextInfo[@"name"], [nextHandles[@"head"] doubleValue], -delta], info);
                return;
            }

            CMTime deltaTime = SKPE_frames(frames, frameDuration);
            NSArray *startEdits = @[item];
            NSString *limitError = SKPE_checkFcpLimit(sequence, startEdits, nil, kSKTrimCommandSlide,
                                                      deltaTime, delta, frameSeconds, info);
            if (limitError) { result = SKPE_failure(limitError, info); return; }
            if (dryRun) { info[@"dryRun"] = @YES; result = info; return; }

            double offset = SKPE_containerOffset(container, item, itemAbs);
            NSString *runError = SKPE_runTrimCommand(sequence, startEdits, nil, kSKTrimCommandSlide,
                                                     deltaTime, @"Slide", info);
            double half = frameSeconds / 2.0;
            double aS = start, aD = dur, apS = pS, apD = pD, anS = nS, anD = nD;
            BOOL readable = SKPE_absRange(container, prev, offset, &apS, &apD) &&
                            SKPE_absRange(container, item, offset, &aS, &aD) &&
                            SKPE_absRange(container, next, offset, &anS, &anD);
            info[@"after"] = SKPE_rangeDict(aS, aD);
            prevInfo[@"after"] = SKPE_rangeDict(apS, apD);
            nextInfo[@"after"] = SKPE_rangeDict(anS, anD);
            info[@"appliedDelta"] = @(aS - start);
            if (!runError) {
                if (!readable) runError = @"the clips' ranges could not be re-read after the slide";
                else if (fabs((aS - start) - delta) >= half) {
                    runError = [NSString stringWithFormat:@"the clip moved %+.4fs, %+.4fs was asked", aS - start, delta];
                } else if (fabs(aD - dur) >= half) {
                    runError = @"the clip's duration changed; this was not a slide";
                } else if (fabs((anS + anD) - (nS + nD)) >= half) {
                    runError = @"the end of the next clip moved; this was not a slide";
                }
            }
            if (runError) { info[@"status"] = @"failed"; result = SKPE_failure(runError, info); return; }
            info[@"status"] = @"ok";
            result = info;
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason], @"handle": handle ?: @""};
        }
    });
    return result ?: @{@"error": @"Failed to slide the clip"};
}

#pragma mark - timeline.freezeFrame

// The playhead in timeline seconds (NAN when unreadable).
static double SKPE_playheadSeconds(id timeline) {
    if (![timeline respondsToSelector:@selector(playheadTime)]) return NAN;
    @try {
        CMTime t = ((CMTime (*)(id, SEL))STRET_MSG)(timeline, @selector(playheadTime));
        return t.timescale > 0 ? SKPE_seconds(t) : NAN;
    } @catch (NSException *e) { return NAN; }
}

// The primary-storyline clip (not a transition or gap) under `seconds`.
static id SKPE_spineClipAt(id primary, double seconds, CMTimeRange *outRange) {
    NSArray *items = nil;
    @try {
        items = SpliceKit_mixerArrayFromContainer(((id (*)(id, SEL))objc_msgSend)(primary, @selector(containedItems)));
    } @catch (NSException *e) { items = nil; }
    for (id it in items) {
        if (SKPE_isTransition(it) || SKPE_isGap(it)) continue;
        CMTimeRange r;
        if (!SpliceKit_tryReadTimelineRange(primary, it, &r)) continue;
        double s = SKPE_seconds(r.start), e = s + SKPE_seconds(r.duration);
        if (seconds >= s - 1e-6 && seconds < e - 1e-6) {
            if (outRange) *outRange = r;
            return it;
        }
    }
    return nil;
}

// timeline.freezeFrame — a freeze frame of an exact length at a time (FCP: Edit > Add
// Freeze Frame, then its length set). One undo step.
//   params: handle (optional; else the primary-storyline clip at the time),
//           atSeconds (optional; else the playhead), durationSeconds (default 2), dryRun
NSDictionary *SpliceKit_handleTimelineFreezeFrame(NSDictionary *params) {
    NSString *handle = [params[@"handle"] isKindOfClass:[NSString class]] && [params[@"handle"] length] > 0
        ? params[@"handle"] : nil;
    BOOL hasAt = [params[@"atSeconds"] isKindOfClass:[NSNumber class]];
    double atParam = hasAt ? [params[@"atSeconds"] doubleValue] : 0;
    double durationParam = [params[@"durationSeconds"] isKindOfClass:[NSNumber class]]
        ? [params[@"durationSeconds"] doubleValue] : 2.0;
    BOOL dryRun = [params[@"dryRun"] boolValue];
    if (!isfinite(durationParam) || durationParam <= 0 || durationParam > 3600) {
        return @{@"error": @"durationSeconds must be > 0 and at most 3600"};
    }
    if (hasAt && (!isfinite(atParam) || atParam < 0)) return @{@"error": @"atSeconds must be >= 0"};

    __block NSDictionary *result = nil;
    __block BOOL groupOpened = NO;
    __block id groupSequence = nil;
    NSString *undoName = @"Freeze Frame";
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = nil, sequence = nil, primary = nil;
            NSDictionary *ctxError = SKPE_context(&timeline, &sequence, &primary);
            if (ctxError) { result = ctxError; return; }
            CMTime frameDuration = SKPE_frameDuration(sequence);
            double frameSeconds = MAX(0.001, SKPE_seconds(frameDuration));
            double half = frameSeconds / 2.0;

            double at = hasAt ? atParam : SKPE_playheadSeconds(timeline);
            if (!isfinite(at)) { result = @{@"error": @"could not read the playhead; pass atSeconds"}; return; }
            // Snap down to a frame, as Final Cut Pro reads the playhead for a freeze frame.
            long long atFrames = (long long)floor(at / frameSeconds + 1e-6);
            double atSnapped = (double)atFrames * frameSeconds;

            CMTimeRange clipAbs;
            id clip = nil;
            if (handle) {
                NSString *err = nil;
                clip = SKPE_resolveClip(handle, primary, @"freeze_frame", &clipAbs, &err);
                if (!clip) { result = @{@"error": err, @"handle": handle}; return; }
            } else {
                clip = SKPE_spineClipAt(primary, atSnapped, &clipAbs);
                if (!clip) {
                    result = @{@"error": [NSString stringWithFormat:@"no primary-storyline clip at %.3fs; pass handle", atSnapped]};
                    return;
                }
            }
            double cs = SKPE_seconds(clipAbs.start), cd = SKPE_seconds(clipAbs.duration);
            if (!hasAt && handle && (atSnapped < cs - half || atSnapped > cs + cd - half)) {
                result = @{@"error": [NSString stringWithFormat:
                    @"the playhead (%.3fs) is not over the clip (%.3fs - %.3fs); pass atSeconds", atSnapped, cs, cs + cd],
                           @"handle": handle};
                return;
            }
            if (atSnapped < cs - half || atSnapped > cs + cd - half) {
                result = @{@"error": [NSString stringWithFormat:@"%.3fs is outside the clip (%.3fs - %.3fs)", atSnapped, cs, cs + cd],
                           @"handle": handle ?: @""};
                return;
            }
            NSString *clipHandle = SpliceKit_storeHandle(clip) ?: @"";
            long long durFrames = MAX(1, llround(durationParam / frameSeconds));
            double durSnapped = (double)durFrames * frameSeconds;
            NSMutableDictionary *info = [@{
                @"handle": clipHandle, @"name": SpliceKit_displayNameForItem(clip) ?: @"",
                @"atSeconds": @(atSnapped), @"requestedDuration": @(durationParam),
                @"durationSeconds": @(durSnapped), @"frameSeconds": @(frameSeconds),
                @"clipRange": SKPE_rangeDict(cs, cd),
            } mutableCopy];

            // The time in the clip's container (the root item for a spine clip).
            id container = SKPE_container(clip) ?: primary;
            CMTimeRange clipLocal;
            double containerOffset = 0;
            if (SKPE_rangeInContainer(container, clip, &clipLocal)) {
                containerOffset = cs - SKPE_seconds(clipLocal.start);
            }
            CMTime atTime = SKPE_frames(atFrames, frameDuration);

            SEL canSel = NSSelectorFromString(@"actionCanFreezeItem:atTime:forContainer:");
            if ([sequence respondsToSelector:canSel]) {
                BOOL can = YES;
                @try {
                    can = ((BOOL (*)(id, SEL, id, CMTime, id))objc_msgSend)(sequence, canSel, clip, atTime, primary);
                } @catch (NSException *e) { can = YES; }
                info[@"fcpCanFreeze"] = @(can);
                if (!can) { result = SKPE_failure(@"Final Cut Pro cannot add a freeze frame to this clip at this time (actionCanFreezeItem)", info); return; }
            }
            if (dryRun) { info[@"dryRun"] = @YES; result = info; return; }

            SEL freezeSel = NSSelectorFromString(@"actionInsertFreezeFrameAtTime:rootItem:toItems:endTime:error:");
            if (![sequence respondsToSelector:freezeSel]) {
                result = SKPE_failure(@"freeze frame is not supported on this Final Cut Pro build (actionInsertFreezeFrameAtTime:rootItem:toItems:endTime:error: is missing)", info);
                return;
            }

            groupOpened = SpliceKit_internalBeginEditGroupIfNeeded(sequence, undoName);
            groupSequence = sequence;
            info[@"undoStep"] = sOpenEditGroupName ?: undoName;

            CMTime endTime = {0, 0, 0, 0};
            NSError *freezeError = nil;
            BOOL ok = ((BOOL (*)(id, SEL, CMTime, id, id, CMTime *, NSError **))objc_msgSend)(
                sequence, freezeSel, atTime, primary, @[clip], &endTime, &freezeError);
            if (!ok || freezeError) {
                SpliceKit_internalEndEditGroupIfOpened(sequence, timeline, undoName, groupOpened);
                groupOpened = NO;
                result = SKPE_failure(freezeError.localizedDescription ?: @"Final Cut Pro declined the freeze frame", info);
                return;
            }

            // Find the new freeze frame: an item that answers isFreezeFrame, starting at the time.
            id freeze = nil;
            double fStart = 0, fDur = 0;
            NSMutableArray *candidates = [NSMutableArray array];
            @try {
                [candidates addObjectsFromArray:SpliceKit_mixerArrayFromContainer(
                    ((id (*)(id, SEL))objc_msgSend)(container, @selector(containedItems)))];
            } @catch (NSException *e) {}
            if (container != primary) {
                @try {
                    [candidates addObjectsFromArray:SpliceKit_mixerArrayFromContainer(
                        ((id (*)(id, SEL))objc_msgSend)(primary, @selector(containedItems)))];
                } @catch (NSException *e) {}
            }
            for (id it in candidates) {
                if (!SpliceKit_boolForSelector(it, @"isFreezeFrame")) continue;
                CMTimeRange r;
                id itContainer = SKPE_container(it) ?: primary;
                if (!SKPE_rangeInContainer(itContainer, it, &r)) continue;
                double s = SKPE_seconds(r.start) + (itContainer == container ? containerOffset : 0);
                if (fabs(s - atSnapped) < half) {
                    freeze = it; fStart = s; fDur = SKPE_seconds(r.duration);
                    break;
                }
            }
            double defaultDur = endTime.timescale > 0 ? SKPE_seconds(endTime) - atSnapped : fDur;
            info[@"fcpDefaultDuration"] = @(freeze ? fDur : defaultDur);
            if (!freeze) {
                SpliceKit_internalEndEditGroupIfOpened(sequence, timeline, undoName, groupOpened);
                groupOpened = NO;
                info[@"status"] = @"ok";
                info[@"warning"] = @"the freeze frame was added, but SpliceKit could not find it to set its length; it has Final Cut Pro's default length";
                result = info;
                return;
            }
            info[@"freezeHandle"] = SpliceKit_storeHandle(freeze) ?: @"";
            if (fabs(fDur - durSnapped) >= half) {
                long long trimFrames = llround((durSnapped - fDur) / frameSeconds);
                NSMutableDictionary *trimInfo = [NSMutableDictionary dictionary];
                NSString *trimError = SKPE_runTrimCommand(sequence, nil, @[freeze], kSKTrimCommandRipple,
                                                          SKPE_frames(trimFrames, frameDuration), undoName, trimInfo);
                if (trimError) info[@"lengthError"] = trimError;
            }
            SpliceKit_internalEndEditGroupIfOpened(sequence, timeline, undoName, groupOpened);
            groupOpened = NO;

            CMTimeRange after;
            id fc = SKPE_container(freeze) ?: primary;
            if (SKPE_rangeInContainer(fc, freeze, &after)) {
                fStart = SKPE_seconds(after.start) + (fc == container ? containerOffset : 0);
                fDur = SKPE_seconds(after.duration);
            }
            info[@"freezeRange"] = SKPE_rangeDict(fStart, fDur);
            if (fabs(fDur - durSnapped) >= half) {
                info[@"status"] = @"failed";
                result = SKPE_failure([NSString stringWithFormat:
                    @"the freeze frame was added but is %.4fs long, %.4fs was asked%@", fDur, durSnapped,
                    info[@"lengthError"] ? [NSString stringWithFormat:@" (%@)", info[@"lengthError"]] : @""], info);
                return;
            }
            info[@"status"] = @"ok";
            result = info;
        } @catch (NSException *e) {
            if (groupOpened && groupSequence) {
                SpliceKit_internalEndEditGroupIfOpened(groupSequence, nil, undoName, YES);
                groupOpened = NO;
            }
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to add the freeze frame"};
}

#pragma mark - timeline.speedRamp

// The clip's range in its own time, the way Final Cut Pro's retime commands read it for
// a selected clip: containerToLocalTimeRange of effectiveRangeOfObjectIncludingTransitions;
// clippedRange when those are missing.
static BOOL SKPE_localRetimeRange(id clip, CMTimeRange *out) {
    id container = SKPE_container(clip);
    SEL effSel = NSSelectorFromString(@"effectiveRangeOfObjectIncludingTransitions:");
    SEL convSel = NSSelectorFromString(@"containerToLocalTimeRange:container:");
    if (container && [container respondsToSelector:effSel] && [clip respondsToSelector:convSel]) {
        @try {
            CMTimeRange eff = ((CMTimeRange (*)(id, SEL, id))STRET_MSG)(container, effSel, clip);
            CMTimeRange local = ((CMTimeRange (*)(id, SEL, CMTimeRange, id))STRET_MSG)(clip, convSel, eff, container);
            if (local.start.timescale > 0 && local.duration.timescale > 0 && local.duration.value > 0) {
                *out = local;
                return YES;
            }
        } @catch (NSException *e) {}
    }
    return SpliceKit_tryReadCMTimeRangeSelector(clip, @"clippedRange", out);
}

// timeline.speedRamp — ramp a clip's speed from one rate to another in equal steps
// (FCP: Modify > Retime on range selections; each step is one speed segment).
//   params: handle, fromRate, toRate (1.0 = 100%), steps (default 5), ripple (default YES),
//           dryRun
NSDictionary *SpliceKit_handleTimelineSpeedRamp(NSDictionary *params) {
    NSString *handle = [params[@"handle"] isKindOfClass:[NSString class]] ? params[@"handle"] : nil;
    if (![params[@"fromRate"] isKindOfClass:[NSNumber class]] || ![params[@"toRate"] isKindOfClass:[NSNumber class]]) {
        return @{@"error": @"fromRate and toRate are required (1.0 = 100% speed)"};
    }
    double fromRate = [params[@"fromRate"] doubleValue];
    double toRate = [params[@"toRate"] doubleValue];
    NSInteger steps = [params[@"steps"] isKindOfClass:[NSNumber class]] ? [params[@"steps"] integerValue] : 5;
    BOOL ripple = params[@"ripple"] ? [params[@"ripple"] boolValue] : YES;
    BOOL dryRun = [params[@"dryRun"] boolValue];
    if (!isfinite(fromRate) || !isfinite(toRate) || fromRate < 0.02 || toRate < 0.02 || fromRate > 20 || toRate > 20) {
        return @{@"error": @"fromRate and toRate must be between 0.02 (2%) and 20 (2000%); for a ramp to a stop use direct_timeline_action(\"retimeSpeedRamp\", to_zero=True)"};
    }
    if (steps < 2 || steps > 20) return @{@"error": @"steps must be between 2 and 20"};

    __block NSDictionary *result = nil;
    __block BOOL groupOpened = NO;
    __block id groupSequence = nil;
    NSString *undoName = @"Speed Ramp";
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = nil, sequence = nil, primary = nil;
            NSDictionary *ctxError = SKPE_context(&timeline, &sequence, &primary);
            if (ctxError) { result = ctxError; return; }
            CMTimeRange clipAbs;
            NSString *err = nil;
            id clip = SKPE_resolveClip(handle, primary, @"speed_ramp", &clipAbs, &err);
            if (!clip) { result = @{@"error": err, @"handle": handle ?: @""}; return; }
            if (SKPE_isGap(clip)) { result = @{@"error": @"a gap cannot be retimed", @"handle": handle}; return; }
            BOOL canRetime = YES;
            if (SpliceKit_tryReadBoolSelector(clip, @"canBeRetimed", &canRetime) && !canRetime) {
                result = @{@"error": @"Final Cut Pro cannot retime this clip (canBeRetimed is NO)", @"handle": handle};
                return;
            }
            CMTimeRange local;
            if (!SKPE_localRetimeRange(clip, &local)) {
                result = @{@"error": @"could not read the clip's own time range", @"handle": handle};
                return;
            }
            double speed = SpliceKit_clipPlaybackSpeed(clip, local);
            if (!isfinite(speed)) {
                result = @{@"error": @"the clip already has a variable, reversed or frozen speed; reset it to Normal (100%) first (timeline_destructive_action(\"retimeNormal\") on the selected clip)",
                           @"handle": handle};
                return;
            }

            CMTime frameDuration = SKPE_frameDuration(sequence);
            double frameSeconds = MAX(0.001, SKPE_seconds(frameDuration));
            int32_t ts = local.duration.timescale;
            long long totalValue = local.duration.value;
            long long stepValue = totalValue / steps;
            if (stepValue <= 0 || ((double)stepValue / ts) < frameSeconds) {
                result = @{@"error": [NSString stringWithFormat:@"the clip is too short for %ld steps of at least one frame", (long)steps],
                           @"handle": handle};
                return;
            }
            // Snap each step to whole frames of the clip's own time where the timescales allow.
            if (frameDuration.timescale == ts && frameDuration.value > 0) {
                stepValue = (stepValue / frameDuration.value) * frameDuration.value;
                if (stepValue <= 0) stepValue = frameDuration.value;
            }

            NSMutableArray *plan = [NSMutableArray array];
            double expectedDuration = 0;
            for (NSInteger i = 0; i < steps; i++) {
                long long segStart = local.start.value + stepValue * i;
                long long segDur = (i == steps - 1) ? (local.start.value + totalValue - segStart) : stepValue;
                double rate = fromRate + (toRate - fromRate) * (double)i / (double)(steps - 1);
                double localDur = (double)segDur / ts;
                // Each step plays localDur * speed of source; at `rate` that lasts this long.
                double newDur = localDur * speed / rate;
                expectedDuration += newDur;
                [plan addObject:@{@"step": @(i + 1), @"rate": @(rate),
                                  @"localStart": @((double)segStart / ts), @"localDuration": @(localDur),
                                  @"projectedDuration": @(newDur)}];
            }
            double beforeDur = SKPE_seconds(clipAbs.duration);
            NSMutableDictionary *info = [@{
                @"handle": handle, @"name": SpliceKit_displayNameForItem(clip) ?: @"",
                @"fromRate": @(fromRate), @"toRate": @(toRate), @"steps": @(steps), @"ripple": @(ripple),
                @"currentRate": @(speed), @"plan": plan,
                @"before": SKPE_rangeDict(SKPE_seconds(clipAbs.start), beforeDur),
                @"projectedDuration": @(ripple ? expectedDuration : beforeDur),
            } mutableCopy];
            if (!ripple) {
                info[@"note"] = [NSString stringWithFormat:
                    @"ripple off: the clip keeps its length (%.3fs) on the timeline; the step lengths in the plan "
                    @"(%.3fs in all) are what the steps take with ripple on, so how much of its media the clip shows changes",
                    beforeDur, expectedDuration];
            }
            if (dryRun) { info[@"dryRun"] = @YES; result = info; return; }

            SEL rateSel = NSSelectorFromString(@"actionRetimeSetRatePreset:rate:ripple:allowVariableSpeedRetiming:objectsAndNewRanges:error:");
            Class rangeCls = NSClassFromString(@"FigTimeRangeAndObject");
            SEL makeSel = NSSelectorFromString(@"rangeAndObjectWithRange:andObject:");
            if (![sequence respondsToSelector:rateSel] || !rangeCls || ![rangeCls respondsToSelector:makeSel]) {
                result = SKPE_failure(@"speed ramps are not supported on this Final Cut Pro build (actionRetimeSetRatePreset:rate:ripple:allowVariableSpeedRetiming:objectsAndNewRanges:error: or FigTimeRangeAndObject is missing)", info);
                return;
            }

            groupOpened = SpliceKit_internalBeginEditGroupIfNeeded(sequence, undoName);
            groupSequence = sequence;
            info[@"undoStep"] = sOpenEditGroupName ?: undoName;
            id target = clip;
            NSInteger applied = 0;
            NSString *stepError = nil;
            // Last step first: changing a step's speed moves only what comes after it, so
            // the earlier steps keep their local times.
            for (NSInteger i = steps - 1; i >= 0; i--) {
                NSDictionary *step = plan[i];
                long long segStart = local.start.value + stepValue * i;
                long long segDur = (i == steps - 1) ? (local.start.value + totalValue - segStart) : stepValue;
                CMTimeRange seg = {{segStart, ts, kCMTimeFlags_Valid, 0}, {segDur, ts, kCMTimeFlags_Valid, 0}};
                id entry = ((id (*)(id, SEL, CMTimeRange, id))objc_msgSend)((id)rangeCls, makeSel, seg, target);
                if (!entry) { stepError = @"could not build the range for a step"; break; }
                id newRanges = nil;
                NSError *rateError = nil;
                BOOL ok = ((BOOL (*)(id, SEL, id, double, BOOL, BOOL, id *, NSError **))objc_msgSend)(
                    sequence, rateSel, [NSMutableArray arrayWithObject:entry], [step[@"rate"] doubleValue],
                    ripple, YES, &newRanges, &rateError);
                if (!ok || rateError) {
                    stepError = [NSString stringWithFormat:@"step %ld (rate %.3f): %@", (long)(i + 1),
                                 [step[@"rate"] doubleValue],
                                 rateError.localizedDescription ?: @"Final Cut Pro declined the speed change"];
                    break;
                }
                applied++;
                // Retiming can hand back the clip as a new object; keep acting on that one.
                NSArray *returned = [newRanges isKindOfClass:[NSArray class]] ? newRanges : nil;
                id first = returned.firstObject;
                if (first && [first respondsToSelector:@selector(object)]) {
                    id obj = ((id (*)(id, SEL))objc_msgSend)(first, @selector(object));
                    if (obj) target = obj;
                }
            }
            SpliceKit_internalEndEditGroupIfOpened(sequence, timeline, undoName, groupOpened);
            groupOpened = NO;
            info[@"stepsApplied"] = @(applied);
            if (target != clip) info[@"newHandle"] = SpliceKit_storeHandle(target) ?: @"";
            CMTimeRange afterAbs = {{0, 0, 0, 0}, {0, 0, 0, 0}};
            NSString *ignored = nil;
            id reread = SpliceKit_handleResolveTimelineClip(SpliceKit_storeHandle(target), primary, &afterAbs, &ignored);
            if (reread && afterAbs.duration.timescale > 0) {
                double afterDur = SKPE_seconds(afterAbs.duration);
                info[@"after"] = SKPE_rangeDict(SKPE_seconds(afterAbs.start), afterDur);
                if (!stepError && ripple && fabs(afterDur - expectedDuration) > MAX(frameSeconds * (double)steps, 0.05)) {
                    info[@"warning"] = [NSString stringWithFormat:
                        @"the clip is %.3fs long after the ramp; %.3fs was expected from the rates (speed transitions between steps change it slightly)",
                        afterDur, expectedDuration];
                }
            }
            if (stepError) {
                info[@"status"] = @"failed";
                result = SKPE_failure([NSString stringWithFormat:@"%@; %ld of %ld steps were applied (undo removes them)",
                                       stepError, (long)applied, (long)steps], info);
                return;
            }
            info[@"status"] = @"ok";
            result = info;
        } @catch (NSException *e) {
            if (groupOpened && groupSequence) {
                SpliceKit_internalEndEditGroupIfOpened(groupSequence, nil, undoName, YES);
                groupOpened = NO;
            }
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason], @"handle": handle ?: @""};
        }
    });
    return result ?: @{@"error": @"Failed to ramp the clip's speed"};
}

#pragma mark - timeline.createCompoundClip

// timeline.createCompoundClip — make a compound clip from clips given by handle, with a
// name (FCP: File > New > Compound Clip, the name sheet answered). One undo step.
//   params: handles (array), name (optional; FCP's default name when empty)
NSDictionary *SpliceKit_handleTimelineCreateCompoundClip(NSDictionary *params) {
    NSArray *handles = [params[@"handles"] isKindOfClass:[NSArray class]] ? params[@"handles"] : nil;
    NSString *name = [params[@"name"] isKindOfClass:[NSString class]]
        ? [params[@"name"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
    if (handles.count == 0) return @{@"error": @"handles parameter required: the clips to combine"};

    __block NSDictionary *result = nil;
    NSString *undoName = @"Create Compound Clip";
    SpliceKit_executeOnMainThread(^{
        BOOL openedStep = NO;
        id stepSequence = nil;
        SEL beginSel = NSSelectorFromString(@"actionBegin:");
        SEL endSel = NSSelectorFromString(@"actionEnd:save:error:");
        @try {
            id timeline = nil, sequence = nil, primary = nil;
            NSDictionary *ctxError = SKPE_context(&timeline, &sequence, &primary);
            if (ctxError) { result = ctxError; return; }

            NSMutableArray *items = [NSMutableArray array];
            NSMutableArray *rejected = [NSMutableArray array];
            NSMutableSet *seen = [NSMutableSet set];
            for (id raw in handles) {
                NSString *h = [raw isKindOfClass:[NSString class]] ? raw : [raw description];
                NSString *err = nil;
                id item = SpliceKit_handleResolveTimelineClip(h, primary, NULL, &err);
                if (!item) { [rejected addObject:@{@"handle": h ?: @"", @"reason": err ?: @"not found"}]; continue; }
                if (SKPE_isTransition(item)) {
                    [rejected addObject:@{@"handle": h, @"reason": @"a transition; include the clips on both sides instead"}];
                    continue;
                }
                NSString *key = SpliceKit_handlePointerKey(item);
                if (key.length && [seen containsObject:key]) continue;
                if (key.length) [seen addObject:key];
                [items addObject:item];
            }
            if (rejected.count > 0) {
                // The bridge sends an error as {code, message}: the rejected handles go in the message.
                result = @{@"error": [NSString stringWithFormat:@"some handles are not clips in the active sequence; nothing was changed (%@)", SKRejectedText(rejected)],
                           @"rejected": rejected};
                return;
            }

            // FCP makes a compound clip of a lone gap too; nothing in it is worth one.
            BOOL allGaps = items.count > 0;
            for (id item in items) if (!SKPE_isGap(item)) { allGaps = NO; break; }
            if (allGaps) {
                result = @{@"error": @"only gaps were given; a compound clip needs at least one clip with content"};
                return;
            }

            SEL canSel = NSSelectorFromString(@"canCreateCompoundClip:spine:");
            if ([sequence respondsToSelector:canSel] &&
                !((BOOL (*)(id, SEL, id, BOOL))objc_msgSend)(sequence, canSel, items, NO)) {
                result = @{@"error": @"Final Cut Pro cannot make a compound clip from these clips (canCreateCompoundClip:spine: is NO)"};
                return;
            }
            SEL containersSel = NSSelectorFromString(@"containersForEdits:editsStartTime:excludeStorylines:");
            SEL namedSel = NSSelectorFromString(@"_operationCreateCompoundClip:container:clipName:createFlags:error:");
            SEL defaultSel = NSSelectorFromString(@"operationCreateCompoundClip:container:createFlags:error:");
            SEL lanesSel = NSSelectorFromString(@"operationResolveLaneConflictsInContainer:excludedItems:error:");
            if (![sequence respondsToSelector:containersSel] ||
                ![sequence respondsToSelector:(name.length ? namedSel : defaultSel)]) {
                result = @{@"error": @"compound clips by handle are not supported on this Final Cut Pro build (containersForEdits:editsStartTime:excludeStorylines: or operationCreateCompoundClip is missing)"};
                return;
            }

            NSArray *containers = ((id (*)(id, SEL, id, CMTime *, BOOL))objc_msgSend)(sequence, containersSel, items, NULL, NO);
            if (containers.count >= 2) {
                containers = ((id (*)(id, SEL, id, CMTime *, BOOL))objc_msgSend)(sequence, containersSel, items, NULL, YES);
            }
            if (containers.count == 0) {
                result = @{@"error": @"could not find the storyline that holds these clips"};
                return;
            }
            if (containers.count > 1) {
                result = @{@"error": @"the clips are in different storylines; a compound clip is made from clips in one storyline (or the primary storyline and clips connected to it)"};
                return;
            }
            id container = containers.firstObject;

            if (!sOpenEditGroupName && [sequence respondsToSelector:beginSel] && [sequence respondsToSelector:endSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(sequence, beginSel, undoName);
                openedStep = YES;
                stepSequence = sequence;
            }
            id inOut = [items copy];
            NSError *opError = nil;
            BOOL ok = NO;
            if (name.length) {
                ok = ((BOOL (*)(id, SEL, id *, id, id, int, NSError **))objc_msgSend)(
                    sequence, namedSel, &inOut, container, name, 0, &opError);
            } else {
                ok = ((BOOL (*)(id, SEL, id *, id, int, NSError **))objc_msgSend)(
                    sequence, defaultSel, &inOut, container, 0, &opError);
            }
            if (ok && [sequence respondsToSelector:lanesSel]) {
                NSError *laneError = nil;
                ((BOOL (*)(id, SEL, id, id, NSError **))objc_msgSend)(sequence, lanesSel, container, inOut, &laneError);
            }
            if (openedStep) {
                NSError *endErr = nil;
                ((BOOL (*)(id, SEL, id, BOOL, NSError **))objc_msgSend)(sequence, endSel, undoName, ok ? YES : NO, &endErr);
                openedStep = NO;
            }
            if (!ok || opError) {
                result = @{@"error": opError.localizedDescription ?: @"Final Cut Pro declined to create the compound clip"};
                return;
            }

            NSArray *created = [inOut isKindOfClass:[NSArray class]] ? inOut : (inOut ? @[inOut] : @[]);
            NSMutableArray *rows = [NSMutableArray array];
            for (id obj in created) {
                NSMutableDictionary *row = [@{@"handle": SpliceKit_storeHandle(obj) ?: @"",
                                              @"name": SpliceKit_displayNameForItem(obj) ?: @"",
                                              @"class": NSStringFromClass([obj class]) ?: @""} mutableCopy];
                CMTimeRange r;
                NSString *ignored = nil;
                if (SpliceKit_handleResolveTimelineClip(row[@"handle"], primary, &r, &ignored) && r.duration.timescale > 0) {
                    row[@"range"] = SKPE_rangeDict(SKPE_seconds(r.start), SKPE_seconds(r.duration));
                }
                [rows addObject:row];
            }
            NSMutableDictionary *out = [@{@"status": @"ok", @"clipsCombined": @(items.count),
                                          @"compoundClips": rows,
                                          @"undoStep": sOpenEditGroupName ?: undoName} mutableCopy];
            if (name.length) {
                out[@"requestedName"] = name;
                NSString *got = rows.count ? rows.firstObject[@"name"] : nil;
                if (got && ![got isEqualToString:name]) {
                    out[@"warning"] = [NSString stringWithFormat:@"the compound clip is named '%@', not '%@'", got, name];
                }
            }
            result = out;
        } @catch (NSException *e) {
            if (openedStep && stepSequence) {
                @try {
                    NSError *closeErr = nil;
                    ((BOOL (*)(id, SEL, id, BOOL, NSError **))objc_msgSend)(stepSequence, endSel, undoName, NO, &closeErr);
                } @catch (NSException *e2) {}
            }
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to create the compound clip"};
}

#pragma mark - Multicam

// The multicam clip (FFAnchoredAngle, isAngle) for a timeline item: the item itself, or
// one directly inside it (an audio/video wrapper).
static id SKPE_multicamAngleItem(id item) {
    if (!item) return nil;
    if (SpliceKit_boolForSelector(item, @"isAngle") ||
        [NSStringFromClass([item class]) isEqualToString:@"FFAnchoredAngle"]) return item;
    NSArray *inner = nil;
    @try {
        if ([item respondsToSelector:@selector(containedItems)]) {
            inner = SpliceKit_mixerArrayFromContainer(((id (*)(id, SEL))objc_msgSend)(item, @selector(containedItems)));
        }
    } @catch (NSException *e) {}
    for (id it in inner) {
        if (SpliceKit_boolForSelector(it, @"isAngle")) return it;
    }
    return nil;
}

static id SKPE_objectForSelector(id obj, NSString *name) {
    SEL sel = NSSelectorFromString(name);
    if (!obj || ![obj respondsToSelector:sel] || !SpliceKit_selectorReturnsObject(obj, sel)) return nil;
    @try { return ((id (*)(id, SEL))objc_msgSend)(obj, sel); }
    @catch (NSException *e) { return nil; }
}

// An angle ID from whatever a getter answers (an ID string or an angle object).
static NSString *SKPE_angleIDFrom(id value) {
    if ([value isKindOfClass:[NSString class]]) return value;
    id angleID = SKPE_objectForSelector(value, @"angleID");
    return [angleID isKindOfClass:[NSString class]] ? angleID : nil;
}

static NSArray<NSDictionary *> *SKPE_multicamAngles(id angleItem) {
    NSMutableArray *rows = [NSMutableArray array];
    id objects = SKPE_objectForSelector(angleItem, @"availableMultiAngleObjects");
    NSInteger index = 1;
    for (id angle in SpliceKit_mixerArrayFromContainer(objects)) {
        NSString *angleID = SKPE_angleIDFrom(angle) ?: @"";
        NSString *display = SKPE_objectForSelector(angle, @"displayName");
        [rows addObject:@{@"index": @(index), @"angleID": angleID,
                          @"name": [display isKindOfClass:[NSString class]] ? display : @""}];
        index++;
    }
    return rows;
}

static NSDictionary *SKPE_activeAngles(id angleItem, NSArray<NSDictionary *> *angles) {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    NSString *(^nameFor)(NSString *) = ^NSString *(NSString *angleID) {
        for (NSDictionary *row in angles) if ([row[@"angleID"] isEqualToString:angleID]) return row[@"name"];
        return @"";
    };
    NSString *video = SKPE_angleIDFrom(SKPE_objectForSelector(angleItem, @"videoAngle"));
    if (video.length) out[@"video"] = @{@"angleID": video, @"name": nameFor(video)};
    else {
        NSString *vname = SKPE_objectForSelector(angleItem, @"videoAngleName");
        if ([vname isKindOfClass:[NSString class]]) out[@"video"] = @{@"angleID": @"", @"name": vname};
    }
    NSMutableArray *audio = [NSMutableArray array];
    for (id a in SpliceKit_mixerArrayFromContainer(SKPE_objectForSelector(angleItem, @"audioAngles"))) {
        NSString *aid = SKPE_angleIDFrom(a);
        if (aid.length) [audio addObject:@{@"angleID": aid, @"name": nameFor(aid)}];
    }
    if (audio.count == 0) {
        NSString *aname = SKPE_objectForSelector(angleItem, @"audioAngleName");
        if ([aname isKindOfClass:[NSString class]] && aname.length) [audio addObject:@{@"angleID": @"", @"name": aname}];
    }
    out[@"audio"] = audio;
    return out;
}

// timeline.listMulticamAngles — the angles of a multicam clip and which are active.
//   params: handle
NSDictionary *SpliceKit_handleTimelineListMulticamAngles(NSDictionary *params) {
    NSString *handle = [params[@"handle"] isKindOfClass:[NSString class]] ? params[@"handle"] : nil;
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = nil, sequence = nil, primary = nil;
            NSDictionary *ctxError = SKPE_context(&timeline, &sequence, &primary);
            if (ctxError) { result = ctxError; return; }
            CMTimeRange range;
            NSString *err = nil;
            id item = SKPE_resolveClip(handle, primary, @"list_multicam_angles", &range, &err);
            if (!item) { result = @{@"error": err, @"handle": handle ?: @""}; return; }
            id angleItem = SKPE_multicamAngleItem(item);
            if (!angleItem) {
                result = @{@"error": [NSString stringWithFormat:@"%@ is not a multicam clip", handle],
                           @"handle": handle, @"class": NSStringFromClass([item class]) ?: @""};
                return;
            }
            NSArray *angles = SKPE_multicamAngles(angleItem);
            result = @{@"status": @"ok", @"handle": handle,
                       @"name": SpliceKit_displayNameForItem(item) ?: @"",
                       @"range": SKPE_rangeDict(SKPE_seconds(range.start), SKPE_seconds(range.duration)),
                       @"angles": angles, @"angleCount": @(angles.count),
                       @"active": SKPE_activeAngles(angleItem, angles)};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to read the multicam clip"};
}

// timeline.setMulticamAngle — switch a multicam clip's active angle (FCP: Switch Angle,
// or Cut and Switch when atSeconds is given: blade there, switch the part after it).
//   params: handle, angle (name, angle ID or 1-based index), atSeconds (optional),
//           video (default YES), audio (default YES)
NSDictionary *SpliceKit_handleTimelineSetMulticamAngle(NSDictionary *params) {
    NSString *handle = [params[@"handle"] isKindOfClass:[NSString class]] ? params[@"handle"] : nil;
    id angleParam = params[@"angle"];
    if (!angleParam || [angleParam isKindOfClass:[NSNull class]] ||
        ([angleParam isKindOfClass:[NSString class]] && [angleParam length] == 0)) {
        return @{@"error": @"angle parameter required: the angle's name, its angle ID or its 1-based number"};
    }
    BOOL video = params[@"video"] ? [params[@"video"] boolValue] : YES;
    BOOL audio = params[@"audio"] ? [params[@"audio"] boolValue] : YES;
    if (!video && !audio) return @{@"error": @"video and audio are both false; switch at least one"};
    BOOL hasAt = [params[@"atSeconds"] isKindOfClass:[NSNumber class]];
    double atParam = hasAt ? [params[@"atSeconds"] doubleValue] : 0;

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = nil, sequence = nil, primary = nil;
            NSDictionary *ctxError = SKPE_context(&timeline, &sequence, &primary);
            if (ctxError) { result = ctxError; return; }
            CMTimeRange range;
            NSString *err = nil;
            id item = SKPE_resolveClip(handle, primary, @"set_multicam_angle", &range, &err);
            if (!item) { result = @{@"error": err, @"handle": handle ?: @""}; return; }
            id angleItem = SKPE_multicamAngleItem(item);
            if (!angleItem) {
                result = @{@"error": [NSString stringWithFormat:@"%@ is not a multicam clip", handle], @"handle": handle};
                return;
            }
            NSArray<NSDictionary *> *angles = SKPE_multicamAngles(angleItem);
            NSDictionary *chosen = nil;
            if ([angleParam isKindOfClass:[NSNumber class]]) {
                NSInteger idx = [angleParam integerValue];
                if (idx >= 1 && idx <= (NSInteger)angles.count) chosen = angles[idx - 1];
            } else {
                NSString *wanted = [angleParam description];
                for (NSDictionary *row in angles) {
                    if ([row[@"angleID"] isEqualToString:wanted]) { chosen = row; break; }
                }
                if (!chosen) {
                    for (NSDictionary *row in angles) {
                        if ([row[@"name"] caseInsensitiveCompare:wanted] == NSOrderedSame) { chosen = row; break; }
                    }
                }
                if (!chosen) {
                    NSInteger idx = [wanted integerValue];
                    if ([[NSString stringWithFormat:@"%ld", (long)idx] isEqualToString:wanted] &&
                        idx >= 1 && idx <= (NSInteger)angles.count) chosen = angles[idx - 1];
                }
            }
            if (!chosen || [chosen[@"angleID"] length] == 0) {
                result = @{@"error": [NSString stringWithFormat:@"no angle '%@' in this multicam clip", angleParam],
                           @"handle": handle, @"angles": angles};
                return;
            }

            CMTime frameDuration = SKPE_frameDuration(sequence);
            double frameSeconds = MAX(0.001, SKPE_seconds(frameDuration));
            double half = frameSeconds / 2.0;
            double cs = SKPE_seconds(range.start), cd = SKPE_seconds(range.duration);
            BOOL blade = NO;
            double at = cs + cd / 2.0;
            if (hasAt) {
                if (!isfinite(atParam) || atParam < cs - half || atParam > cs + cd - half) {
                    result = @{@"error": [NSString stringWithFormat:@"atSeconds %.3f is outside the clip (%.3fs - %.3fs)",
                                          atParam, cs, cs + cd], @"handle": handle};
                    return;
                }
                at = atParam;
                blade = fabs(atParam - cs) >= half;   // at the clip's start: switch the whole clip
            }
            long long atFrames = (long long)floor(at / frameSeconds + 1e-6);
            if (!blade) atFrames = llround(at / frameSeconds);
            double atSnapped = (double)atFrames * frameSeconds;
            CMTime atTime = SKPE_frames(atFrames, frameDuration);
            // Final Cut Pro passes the time in the root item's container time when the root
            // is the primary storyline.
            SEL toContainerSel = NSSelectorFromString(@"localToContainerTime:container:");
            id rootContainer = SKPE_container(primary);
            if (SpliceKit_boolForSelector(primary, @"isSpine") && rootContainer &&
                [primary respondsToSelector:toContainerSel]) {
                @try {
                    CMTime converted = ((CMTime (*)(id, SEL, CMTime, id))STRET_MSG)(primary, toContainerSel, atTime, rootContainer);
                    if (converted.timescale > 0) atTime = converted;
                } @catch (NSException *e) {}
            }

            NSDictionary *before = SKPE_activeAngles(angleItem, angles);
            SEL switchSel = NSSelectorFromString(@"actionSwitchMultiAngles:rootItem:atTime:audioAngle:videoAngle:createBlade:showOnlyObject:playing:toggleAngle:error:");
            if (![sequence respondsToSelector:switchSel]) {
                result = @{@"error": @"switching multicam angles is not supported on this Final Cut Pro build (actionSwitchMultiAngles:... is missing)"};
                return;
            }
            NSString *angleID = chosen[@"angleID"];
            NSError *switchError = nil;
            BOOL ok = ((BOOL (*)(id, SEL, id, id, CMTime, id, id, BOOL, id, BOOL, BOOL, NSError **))objc_msgSend)(
                sequence, switchSel, @[angleItem], primary, atTime, audio ? angleID : nil, video ? angleID : nil,
                blade, nil, NO, NO, &switchError);
            if (!ok || switchError) {
                result = @{@"error": switchError.localizedDescription ?: @"Final Cut Pro declined the angle switch",
                           @"handle": handle, @"angle": chosen};
                return;
            }

            // Read back the clip that now plays at the time (after a blade, the second part).
            id container = SKPE_container(angleItem) ?: primary;
            id switched = nil;
            double probe = blade ? atSnapped + half : at;
            NSArray *siblings = nil;
            @try {
                siblings = SpliceKit_mixerArrayFromContainer(((id (*)(id, SEL))objc_msgSend)(container, @selector(containedItems)));
            } @catch (NSException *e) {}
            CMTimeRange itemLocal;
            double offset = 0;
            if (SKPE_rangeInContainer(container, angleItem, &itemLocal)) offset = cs - SKPE_seconds(itemLocal.start);
            for (id it in siblings) {
                if (!SKPE_multicamAngleItem(it)) continue;
                CMTimeRange r;
                if (!SKPE_rangeInContainer(container, it, &r)) continue;
                double s = SKPE_seconds(r.start) + offset, e = s + SKPE_seconds(r.duration);
                if (probe >= s && probe < e) { switched = it; break; }
            }
            if (!switched) switched = angleItem;
            id switchedAngle = SKPE_multicamAngleItem(switched) ?: switched;
            NSDictionary *after = SKPE_activeAngles(switchedAngle, angles);
            NSMutableDictionary *out = [@{@"status": @"ok", @"handle": handle, @"angle": chosen,
                                          @"video": @(video), @"audio": @(audio), @"bladed": @(blade),
                                          @"atSeconds": @(atSnapped), @"before": before, @"after": after,
                                          @"switchedHandle": SpliceKit_storeHandle(switched) ?: @""} mutableCopy];
            BOOL videoOK = !video || [after[@"video"][@"angleID"] isEqualToString:angleID];
            BOOL audioOK = !audio;
            for (NSDictionary *a in after[@"audio"]) if ([a[@"angleID"] isEqualToString:angleID]) audioOK = YES;
            out[@"verified"] = @(videoOK && audioOK);
            if (!(videoOK && audioOK)) {
                out[@"warning"] = @"Final Cut Pro accepted the switch, but the clip read back does not show the angle as active";
            }
            result = out;
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to switch the multicam angle"};
}
