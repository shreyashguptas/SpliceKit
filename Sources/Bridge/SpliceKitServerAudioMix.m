//
//  SpliceKitServerAudioMix.m
//  SpliceKit - Mixing a clip's audio by handle: fades (audio.setFades), a flat volume
//  (audio.setClipVolume), ducking under speech (audio.duck) and the Audio Enhancements
//  of the Audio inspector (audio.setEnhancements).
//
//  Fades go through -[FFAnchoredTimelineModule actionApplyAudioFades:objects:
//  fadeInNotOut:fadeDuration:error:], what Modify > Adjust Audio Fades calls: it writes
//  +[FFAudioFadeUtilities setAudioFadeIn/OutWithDuration:forItem:] under the model write
//  lock, inside a sequence action. A duration of 0 sets the fade length to 0 (no fade);
//  negative durations are clamped to 0 by FCP itself.
//
//  Volume and ducking write the clip's volume channel (audioLevelChannel of its own audio
//  effects) through the keyframe helpers in SpliceKitServerKeyframes.m.
//
//  Enhancements go through FFEnhanceAudioManager, the object behind the Audio
//  Enhancements section: +enhancementEffectStackForItem:, -initWithEffectStack:
//  andDelegate:, then enableLoudness:error: / setLoudnessAmount:error: / ...; amounts are
//  converted from the percentages the inspector shows with the manager's own
//  +percentageTo...: class methods. As FCP's Audio Enhancements tool does, a manager whose
//  warningState is 2 (needs analysis) is asked to -startAnalysis before a cleanup is
//  turned on.
//

#import "SpliceKit.h"
#import "SpliceKitServerHandlers.h"
#import "SpliceKitServerInternal.h"

#pragma mark - Helpers

static NSNumber *SKA_round(double v, double places) {
    double f = pow(10.0, places);
    return @(round(v * f) / f);
}

static BOOL SKA_isNumber(id v) {
    return [v isKindOfClass:[NSNumber class]] && CFGetTypeID((__bridge CFTypeRef)v) != CFBooleanGetTypeID();
}

static BOOL SKA_isBool(id v) {
    return [v isKindOfClass:[NSNumber class]] && CFGetTypeID((__bridge CFTypeRef)v) == CFBooleanGetTypeID();
}

static double SKA_seconds(NSDictionary *item, NSString *key) {
    id v = item[key];
    if ([v isKindOfClass:[NSDictionary class]]) v = v[@"seconds"];
    return [v isKindOfClass:[NSNumber class]] ? [v doubleValue] : NAN;
}

static double SKA_dbFromLinear(double linear) {
    return (linear <= 0.0000001) ? -96.0 : fmax(-96.0, 20.0 * log10(linear));
}

static CMTime SKA_fadeLength(id clip, BOOL fadeIn) {
    CMTime zero = {0, 0, 0, 0};
    Class cls = objc_getClass("FFAudioFadeUtilities");
    SEL sel = NSSelectorFromString(fadeIn ? @"audioFadeInDurationForItem:" : @"audioFadeOutDurationForItem:");
    if (!cls || ![cls respondsToSelector:sel] || !clip) return zero;
    @try {
        return ((CMTime (*)(Class, SEL, id))STRET_MSG)(cls, sel, clip);
    } @catch (NSException *e) {
        return zero;
    }
}

#pragma mark - audio.setClipVolume

NSDictionary *SpliceKit_handleAudioSetClipVolume(NSDictionary *params) {
    if (!SKA_isNumber(params[@"db"])) return @{@"error": @"db is required: the clip's volume in dB (0 = unchanged level, -96 or lower = silent, at most +12)"};
    double db = [params[@"db"] doubleValue];
    if (!isfinite(db)) return @{@"error": @"db must be a finite number"};
    if (db > 12.0) return @{@"error": [NSString stringWithFormat:@"Final Cut Pro's volume maximum is +12 dB (got %g)", db]};
    double linear = db <= -96.0 ? 0.0 : pow(10.0, db / 20.0);
    BOOL dryRun = [params[@"dryRun"] boolValue];
    NSString *undoName = @"Set Volume";

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            NSString *err = nil;
            double start = 0, end = 0;
            id clip = SpliceKit_keyframeResolveClip(params[@"handle"], &start, &end, NULL, &err);
            if (!clip) { result = @{@"error": err}; return; }
            id channel = SpliceKit_keyframeVolumeChannel(clip);
            if (!channel) {
                result = @{@"error": @"This clip has no volume of its own to set (no audio, or its audio is in components: expand them or use the mixer)"};
                return;
            }
            NSArray *keyTimes = SpliceKit_keyframeVolumeKeyframeTimes(params[@"handle"], NULL) ?: @[];
            double beforeDb = SKA_dbFromLinear(SpliceKit_channelValue(channel));
            NSMutableDictionary *out = [@{@"handle": params[@"handle"], @"name": SpliceKit_displayNameForItem(clip) ?: @"",
                                          @"beforeDb": SKA_round(beforeDb, 2), @"requestedDb": SKA_round(db <= -96.0 ? -96.0 : db, 2),
                                          @"volumeKeyframesBefore": @(keyTimes.count)} mutableCopy];
            if (dryRun) {
                out[@"status"] = @"dry_run";
                if (keyTimes.count) out[@"note"] = @"the clip's volume keyframes would be removed so the level is flat";
                result = out;
                return;
            }
            BOOL opened = SpliceKit_keyframeActionBegin(clip, undoName);
            BOOL ok = NO, removed = NO;
            @try {
                id stack = SpliceKit_keyframeAudioStack(clip);
                SEL about = NSSelectorFromString(@"aboutToModifyEffectStack");
                if ([stack respondsToSelector:about]) ((void (*)(id, SEL))objc_msgSend)(stack, about);
                if (keyTimes.count) {
                    // Bracketed like a keyframe write so the removal is recorded for undo.
                    SEL beginOp = NSSelectorFromString(@"operationBegin"), endOp = NSSelectorFromString(@"operationEnd");
                    BOOL bracket = [channel respondsToSelector:beginOp] && [channel respondsToSelector:endOp];
                    if (bracket) ((void (*)(id, SEL))objc_msgSend)(channel, beginOp);
                    @try {
                        removed = SpliceKit_removeChannelKeyframes(channel);
                    } @finally {
                        if (bracket) ((void (*)(id, SEL))objc_msgSend)(channel, endOp);
                    }
                }
                ok = SpliceKit_mixerSetStaticChannelValue(channel, linear);
            } @finally {
                if (opened) SpliceKit_keyframeActionEnd(clip, undoName);
            }
            double afterDb = SKA_dbFromLinear(SpliceKit_channelValue(channel));
            out[@"status"] = ok ? @"ok" : @"failed";
            out[@"afterDb"] = SKA_round(afterDb, 2);
            out[@"keyframesRemoved"] = @(removed ? keyTimes.count : 0);
            out[@"undoName"] = undoName;
            out[@"undoRegistered"] = @(opened);
            result = out;
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception setting volume: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Setting the volume failed (the main thread did not answer)"};
}

#pragma mark - audio.setFades

static NSString *SKA_fadeArg(NSDictionary *params, NSString *key, BOOL *outHave, double *outValue) {
    id v = params[key];
    *outHave = NO;
    if (!v || v == [NSNull null]) return nil;
    if (!SKA_isNumber(v)) return [NSString stringWithFormat:@"%@ must be a number of seconds (0 removes the fade)", key];
    double d = [v doubleValue];
    if (!isfinite(d) || d < 0) return [NSString stringWithFormat:@"%@ must be 0 or more seconds (got %@)", key, v];
    *outHave = YES;
    *outValue = d;
    return nil;
}

NSDictionary *SpliceKit_handleAudioSetFades(NSDictionary *params) {
    BOOL haveIn = NO, haveOut = NO;
    double fadeIn = 0, fadeOut = 0;
    NSString *argErr = SKA_fadeArg(params, @"fadeIn", &haveIn, &fadeIn) ?: SKA_fadeArg(params, @"fadeOut", &haveOut, &fadeOut);
    if (argErr) return @{@"error": argErr};
    if (!haveIn && !haveOut) return @{@"error": @"Give a fade-in and/or fade-out length in seconds (fade_in_seconds / fade_out_seconds; 0 removes that fade)"};
    BOOL dryRun = [params[@"dryRun"] boolValue];
    NSString *undoName = @"Audio Fades";

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            NSString *err = nil;
            double start = 0, end = 0;
            id clip = SpliceKit_keyframeResolveClip(params[@"handle"], &start, &end, NULL, &err);
            if (!clip) { result = @{@"error": err}; return; }
            if (!SpliceKit_keyframeVolumeChannel(clip)) {
                result = @{@"error": @"This clip has no audio of its own to fade (no audio, or its audio is in components)"};
                return;
            }
            id timeline = SpliceKit_getActiveTimelineModule();
            SEL sel = NSSelectorFromString(@"actionApplyAudioFades:objects:fadeInNotOut:fadeDuration:error:");
            if (![timeline respondsToSelector:sel]) {
                result = @{@"error": @"This Final Cut Pro has no -[FFAnchoredTimelineModule actionApplyAudioFades:objects:fadeInNotOut:fadeDuration:error:]"};
                return;
            }
            double duration = end - start;
            double beforeIn = SpliceKit_secondsFromTime(SKA_fadeLength(clip, YES));
            double beforeOut = SpliceKit_secondsFromTime(SKA_fadeLength(clip, NO));
            double wantIn = haveIn ? fadeIn : beforeIn, wantOut = haveOut ? fadeOut : beforeOut;
            if (wantIn + wantOut > duration + 0.0005) {
                result = @{@"error": [NSString stringWithFormat:
                    @"fade in (%.3f s) + fade out (%.3f s) is longer than the clip (%.3f s)", wantIn, wantOut, duration]};
                return;
            }
            NSMutableDictionary *out = [@{@"handle": params[@"handle"], @"name": SpliceKit_displayNameForItem(clip) ?: @"",
                                          @"clipDuration": SKA_round(duration, 4),
                                          @"before": @{@"fadeIn": SKA_round(beforeIn, 4), @"fadeOut": SKA_round(beforeOut, 4)},
                                          @"requested": @{@"fadeIn": haveIn ? SKA_round(fadeIn, 4) : [NSNull null],
                                                          @"fadeOut": haveOut ? SKA_round(fadeOut, 4) : [NSNull null]}} mutableCopy];
            if (dryRun) { out[@"status"] = @"dry_run"; result = out; return; }

            NSMutableArray *errors = [NSMutableArray array];
            BOOL opened = SpliceKit_keyframeActionBegin(clip, undoName);
            @try {
                for (int edge = 0; edge < 2; edge++) {
                    BOOL isIn = edge == 0;
                    if (isIn ? !haveIn : !haveOut) continue;
                    NSError *error = nil;
                    NSString *step = isIn ? @"Apply Audio Fade In" : @"Apply Audio Fade Out";
                    BOOL ok = ((BOOL (*)(id, SEL, id, id, BOOL, float, NSError **))objc_msgSend)(
                        timeline, sel, step, [@[clip] mutableCopy], isIn, (float)(isIn ? fadeIn : fadeOut), &error);
                    if (!ok || error) [errors addObject:[NSString stringWithFormat:@"%@: %@", step, error.localizedDescription ?: @"Final Cut Pro refused"]];
                }
            } @finally {
                if (opened) SpliceKit_keyframeActionEnd(clip, undoName);
            }
            double afterIn = SpliceKit_secondsFromTime(SKA_fadeLength(clip, YES));
            double afterOut = SpliceKit_secondsFromTime(SKA_fadeLength(clip, NO));
            out[@"after"] = @{@"fadeIn": SKA_round(afterIn, 4), @"fadeOut": SKA_round(afterOut, 4)};
            out[@"status"] = errors.count ? @"partial" : @"ok";
            if (errors.count) out[@"errors"] = errors;
            out[@"undoName"] = undoName;
            out[@"undoRegistered"] = @(opened);
            result = out;
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception applying fades: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Applying fades failed (the main thread did not answer)"};
}

#pragma mark - audio.duck

static BOOL SKA_roleMatches(NSString *role, NSString *wanted) {
    if (![role isKindOfClass:[NSString class]] || role.length == 0 || wanted.length == 0) return NO;
    NSString *r = role.lowercaseString, *w = wanted.lowercaseString;
    return [r isEqualToString:w] || [r hasPrefix:[w stringByAppendingString:@"."]] || [r hasPrefix:[w stringByAppendingString:@"-"]]
        || [r hasPrefix:[w stringByAppendingString:@" "]] || [r hasPrefix:w];
}

// [[start, end], ...] sorted and merged where the gap is shorter than mergeGap.
static NSArray<NSArray<NSNumber *> *> *SKA_mergeRanges(NSArray<NSArray<NSNumber *> *> *ranges, double mergeGap) {
    NSArray *sorted = [ranges sortedArrayUsingComparator:^NSComparisonResult(NSArray *a, NSArray *b) {
        return [a[0] compare:b[0]];
    }];
    NSMutableArray *out = [NSMutableArray array];
    double cs = NAN, ce = NAN;
    for (NSArray<NSNumber *> *r in sorted) {
        double s = r[0].doubleValue, e = r[1].doubleValue;
        if (e <= s) continue;
        if (isnan(cs)) { cs = s; ce = e; continue; }
        if (s - ce < mergeGap) { ce = fmax(ce, e); continue; }
        [out addObject:@[@(cs), @(ce)]];
        cs = s; ce = e;
    }
    if (!isnan(cs)) [out addObject:@[@(cs), @(ce)]];
    return out;
}

static NSArray *SKA_parseSpeechRanges(id raw, NSString **outError) {
    if (![raw isKindOfClass:[NSArray class]]) { *outError = @"speechRanges must be an array of [start, end] pairs or {start, end} objects in timeline seconds"; return nil; }
    NSMutableArray *out = [NSMutableArray array];
    for (id r in (NSArray *)raw) {
        id s = nil, e = nil;
        if ([r isKindOfClass:[NSArray class]] && [(NSArray *)r count] == 2) { s = r[0]; e = r[1]; }
        else if ([r isKindOfClass:[NSDictionary class]]) { s = r[@"start"]; e = r[@"end"]; }
        if (!SKA_isNumber(s) || !SKA_isNumber(e) || [e doubleValue] <= [s doubleValue]) {
            *outError = @"each speech range needs a numeric start and a larger end (timeline seconds)";
            return nil;
        }
        [out addObject:@[s, e]];
    }
    return out;
}

static NSDictionary *SKA_clipEntry(NSDictionary *item, BOOL connected) {
    if (![item isKindOfClass:[NSDictionary class]]) return nil;
    NSString *h = [item[@"handle"] isKindOfClass:[NSString class]] ? item[@"handle"] : nil;
    NSString *cls = [item[@"class"] isKindOfClass:[NSString class]] ? item[@"class"] : @"";
    if (!h.length || [cls containsString:@"Transition"] || [cls containsString:@"Gap"]) return nil;
    double s = SKA_seconds(item, @"startTime"), e = SKA_seconds(item, @"endTime");
    if (isnan(e)) e = s + SKA_seconds(item, @"duration");
    if (isnan(s) || isnan(e) || e <= s) return nil;
    return @{@"handle": h, @"name": [item[@"name"] isKindOfClass:[NSString class]] ? item[@"name"] : @"",
             @"role": [item[@"audioRole"] isKindOfClass:[NSString class]] ? item[@"audioRole"] : @"",
             @"hasAudio": @([item[@"hasAudio"] boolValue]), @"connected": @(connected),
             @"start": @(s), @"end": @(e)};
}

NSDictionary *SpliceKit_handleAudioDuck(NSDictionary *params) {
    if ([NSThread isMainThread]) return @{@"error": @"audio.duck reads audio levels and must not run on the main thread"};

    double amountDb = SKA_isNumber(params[@"amountDb"]) ? [params[@"amountDb"] doubleValue] : -12.0;
    double fade = SKA_isNumber(params[@"fadeSeconds"]) ? [params[@"fadeSeconds"] doubleValue] : 0.3;
    double padding = SKA_isNumber(params[@"paddingSeconds"]) ? [params[@"paddingSeconds"] doubleValue] : 0.15;
    double minGap = SKA_isNumber(params[@"minGapSeconds"]) ? [params[@"minGapSeconds"] doubleValue] : 0.5;
    double thresholdDb = SKA_isNumber(params[@"thresholdDb"]) ? [params[@"thresholdDb"] doubleValue] : -40.0;
    double minSpeech = SKA_isNumber(params[@"minSpeechSeconds"]) ? [params[@"minSpeechSeconds"] doubleValue] : 0.2;
    if (!isfinite(amountDb) || amountDb >= 0 || amountDb < -96) return @{@"error": @"The duck amount (amount_db) must be negative dB, -96 to below 0 (e.g. -12)"};
    if (!isfinite(fade) || fade < 0 || fade > 5) return @{@"error": @"The ramp length (fade_seconds) must be 0-5 s"};
    if (!isfinite(padding) || padding < 0 || padding > 5) return @{@"error": @"The padding around speech (padding_seconds) must be 0-5 s"};
    if (!isfinite(minGap) || minGap < 0 || minGap > 30) return @{@"error": @"The gap that stays ducked (min_gap_seconds) must be 0-30 s"};
    if (!isfinite(thresholdDb) || thresholdDb > 0 || thresholdDb < -100) return @{@"error": @"The speech level (threshold_db) must be -100 to 0 dB"};
    NSString *source = [params[@"source"] isKindOfClass:[NSString class]] ? [params[@"source"] lowercaseString] : @"auto";
    if (![@[@"auto", @"transcript", @"levels"] containsObject:source]) return @{@"error": @"source must be auto, transcript or levels"};
    BOOL dryRun = [params[@"dryRun"] boolValue];

    NSArray *targetHandles = [params[@"targetHandles"] isKindOfClass:[NSArray class]] ? params[@"targetHandles"] : @[];
    NSString *targetRole = [params[@"targetRole"] isKindOfClass:[NSString class]] && [params[@"targetRole"] length] ? params[@"targetRole"] : @"Music";
    NSArray *underHandles = [params[@"underHandles"] isKindOfClass:[NSArray class]] ? params[@"underHandles"] : @[];
    NSString *underRole = [params[@"underRole"] isKindOfClass:[NSString class]] && [params[@"underRole"] length] ? params[@"underRole"] : @"Dialogue";

    NSArray *explicitRanges = nil;
    if (params[@"speechRanges"] && params[@"speechRanges"] != [NSNull null]) {
        NSString *err = nil;
        explicitRanges = SKA_parseSpeechRanges(params[@"speechRanges"], &err);
        if (!explicitRanges) return @{@"error": err};
    }

    // --- The timeline's clips.
    NSDictionary *state = SpliceKit_handleTimelineGetDetailedState(@{@"limit": @100000, @"connected_limit": @100000,
                                                                     @"include_markers": @NO, @"include_roles": @YES});
    if (![state isKindOfClass:[NSDictionary class]]) return @{@"error": @"Could not read the timeline"};
    if (state[@"error"]) return @{@"error": state[@"error"]};
    NSMutableArray<NSDictionary *> *clips = [NSMutableArray array];
    for (NSDictionary *item in ([state[@"items"] isKindOfClass:[NSArray class]] ? state[@"items"] : @[])) {
        NSDictionary *c = SKA_clipEntry(item, NO); if (c) [clips addObject:c];
    }
    for (NSDictionary *item in ([state[@"connectedItems"] isKindOfClass:[NSArray class]] ? state[@"connectedItems"] : @[])) {
        NSDictionary *c = SKA_clipEntry(item, YES); if (c) [clips addObject:c];
    }
    double frameRate = [state[@"frameRate"] isKindOfClass:[NSNumber class]] ? [state[@"frameRate"] doubleValue] : 0;
    double frame = frameRate > 0 ? 1.0 / frameRate : 1.0 / 30.0;

    NSMutableArray<NSDictionary *> *targets = [NSMutableArray array];
    NSMutableSet *targetSet = [NSMutableSet set];
    if (targetHandles.count) {
        for (NSString *h in targetHandles) {
            NSDictionary *found = nil;
            for (NSDictionary *c in clips) if ([c[@"handle"] isEqual:h]) { found = c; break; }
            if (!found) return @{@"error": [NSString stringWithFormat:@"target handle %@ is not a clip on the open timeline (get_timeline_clips lists them)", h]};
            [targets addObject:found];
            [targetSet addObject:h];
        }
    } else {
        for (NSDictionary *c in clips) {
            if ([c[@"hasAudio"] boolValue] && SKA_roleMatches(c[@"role"], targetRole)) { [targets addObject:c]; [targetSet addObject:c[@"handle"]]; }
        }
        if (!targets.count) return @{@"error": [NSString stringWithFormat:@"No clips with the audio role %@ on the timeline; pass target_handles", targetRole]};
    }

    NSMutableArray<NSDictionary *> *speakers = [NSMutableArray array];
    if (underHandles.count) {
        for (NSString *h in underHandles) {
            NSDictionary *found = nil;
            for (NSDictionary *c in clips) if ([c[@"handle"] isEqual:h]) { found = c; break; }
            if (!found) return @{@"error": [NSString stringWithFormat:@"under handle %@ is not a clip on the open timeline", h]};
            if ([targetSet containsObject:h]) return @{@"error": [NSString stringWithFormat:@"%@ is both a target and a speech clip", h]};
            [speakers addObject:found];
        }
    } else {
        for (NSDictionary *c in clips) {
            if ([c[@"hasAudio"] boolValue] && ![targetSet containsObject:c[@"handle"]] && SKA_roleMatches(c[@"role"], underRole)) [speakers addObject:c];
        }
    }
    if (!explicitRanges && speakers.count == 0) {
        return @{@"error": [NSString stringWithFormat:@"No clips with the audio role %@ to duck under; pass under_handles or speech_ranges", underRole]};
    }

    // --- Speech.
    NSString *speechSource = nil;
    NSMutableArray *raw = [NSMutableArray array];
    NSMutableArray *notes = [NSMutableArray array];
    if (explicitRanges) {
        speechSource = @"speechRanges";
        [raw addObjectsFromArray:explicitRanges];
    }
    if (!speechSource && ![source isEqualToString:@"levels"]) {
        NSDictionary *ts = SpliceKit_handleTranscriptGetState(@{@"wordsOnly": @YES, @"includeSkipped": @NO});
        BOOL ready = [ts[@"status"] isEqual:@"ready"];
        BOOL timelineMode = [ts[@"source"] isKindOfClass:[NSDictionary class]] && [ts[@"source"][@"mode"] isEqual:@"timeline"];
        NSArray *words = [ts[@"words"] isKindOfClass:[NSArray class]] ? ts[@"words"] : @[];
        if (ready && timelineMode && words.count) {
            for (NSDictionary *w in words) {
                if (![w isKindOfClass:[NSDictionary class]]) continue;
                double s = [w[@"startTime"] doubleValue], e = [w[@"endTime"] doubleValue];
                if (e <= s) continue;
                for (NSDictionary *c in speakers) {
                    double cs = [c[@"start"] doubleValue], ce = [c[@"end"] doubleValue];
                    if (e > cs && s < ce) { [raw addObject:@[@(fmax(s, cs)), @(fmin(e, ce))]]; break; }
                }
            }
            speechSource = @"transcript";
            if (raw.count == 0) [notes addObject:@"the transcript has no words inside the speech clips"];
        } else if ([source isEqualToString:@"transcript"]) {
            return @{@"error": [NSString stringWithFormat:@"No timeline transcript is ready (status %@); run open_transcript first, or use source=\"levels\"",
                                ts[@"status"] ?: @"idle"]};
        }
    }
    if (!speechSource) {
        NSMutableArray *handles = [NSMutableArray array];
        for (NSDictionary *c in speakers) [handles addObject:c[@"handle"]];
        NSDictionary *levels = SpliceKit_handleTimelineGetAudioLevels(@{@"handles": handles, @"sliceSeconds": @0.05,
                                                                       @"maxSlicesPerClip": @4000, @"includeSlices": @YES});
        if (levels[@"error"]) return @{@"error": [NSString stringWithFormat:@"Could not measure the speech clips' audio: %@", levels[@"error"]]};
        for (NSDictionary *entry in ([levels[@"clips"] isKindOfClass:[NSArray class]] ? levels[@"clips"] : @[])) {
            NSDictionary *sl = [entry[@"slices"] isKindOfClass:[NSDictionary class]] ? entry[@"slices"] : nil;
            NSArray *rms = [sl[@"rmsDb"] isKindOfClass:[NSArray class]] ? sl[@"rmsDb"] : nil;
            if (!rms.count) continue;
            double s0 = [sl[@"startSeconds"] doubleValue], step = [sl[@"sliceSeconds"] doubleValue];
            if (step <= 0) continue;
            double clipStart = SKA_isNumber(entry[@"startSeconds"]) ? [entry[@"startSeconds"] doubleValue] : -INFINITY;
            double clipEnd = SKA_isNumber(entry[@"endSeconds"]) ? [entry[@"endSeconds"] doubleValue] : INFINITY;
            NSInteger runStart = -1;
            for (NSInteger i = 0; i <= (NSInteger)rms.count; i++) {
                BOOL loud = i < (NSInteger)rms.count && [rms[i] isKindOfClass:[NSNumber class]] && [rms[i] doubleValue] >= thresholdDb;
                if (loud && runStart < 0) runStart = i;
                if (!loud && runStart >= 0) {
                    double s = fmax(clipStart, s0 + runStart * step), e = fmin(clipEnd, s0 + i * step);
                    if (e > s) [raw addObject:@[@(s), @(e)]];
                    runStart = -1;
                }
            }
        }
        speechSource = @"audioLevels";
    }

    // Drop level blips shorter than minSpeech before padding, then pad and merge.
    NSArray *joined = SKA_mergeRanges(raw, [speechSource isEqualToString:@"audioLevels"] ? 0.25 : 0.0);
    NSMutableArray *padded = [NSMutableArray array];
    for (NSArray<NSNumber *> *r in joined) {
        double s = r[0].doubleValue, e = r[1].doubleValue;
        if ([speechSource isEqualToString:@"audioLevels"] && e - s < minSpeech) continue;
        [padded addObject:@[@(s - padding), @(e + padding)]];
    }
    double mergeGap = fmax(minGap, 2.0 * fade + frame);
    NSArray<NSArray<NSNumber *> *> *ranges = SKA_mergeRanges(padded, mergeGap);

    // --- Points per target (timeline seconds): base -> ducked over `fade`, held, back to base.
    NSMutableArray *plans = [NSMutableArray array];
    for (NSDictionary *t in targets) {
        double cs = [t[@"start"] doubleValue], ce = [t[@"end"] doubleValue] - frame;
        // Keyframes land on the clip's frame grid: plan (and report) the frame-snapped times.
        double (^snap)(double) = ^double(double x) { return cs + round((x - cs) / frame) * frame; };
        NSMutableArray *pts = [NSMutableArray array];   // {time, kind: base|duck}
        NSMutableArray *tRanges = [NSMutableArray array];
        for (NSArray<NSNumber *> *r in ranges) {
            double ds = snap(fmax(r[0].doubleValue, cs)), de = snap(fmin(r[1].doubleValue, ce));
            if (de <= ds) continue;
            double rampIn = snap(fmax(cs, r[0].doubleValue - fade)), rampOut = snap(fmin(ce, r[1].doubleValue + fade));
            if (rampIn < ds - frame / 2) [pts addObject:@{@"time": @(rampIn), @"kind": @"base"}];
            [pts addObject:@{@"time": @(ds), @"kind": @"duck"}];
            [pts addObject:@{@"time": @(de), @"kind": @"duck"}];
            if (rampOut > de + frame / 2) [pts addObject:@{@"time": @(rampOut), @"kind": @"base"}];
            [tRanges addObject:@[SKA_round(ds, 3), SKA_round(de, 3)]];
        }
        [plans addObject:[@{@"target": t, @"points": pts, @"ranges": tRanges} mutableCopy]];
    }

    // --- Values (the curve before the change) and the write, on the main thread.
    NSString *undoName = @"Duck Audio";
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            NSMutableArray *targetOut = [NSMutableArray array];
            for (NSMutableDictionary *plan in plans) {
                NSString *h = plan[@"target"][@"handle"];
                NSMutableArray *pts = [plan[@"points"] mutableCopy];
                NSString *err = nil;
                // Existing volume keyframes inside a ducked range are lowered too.
                NSArray *existing = SpliceKit_keyframeVolumeKeyframeTimes(h, &err) ?: @[];
                for (NSNumber *k in existing) {
                    for (NSArray *r in plan[@"ranges"]) {
                        if (k.doubleValue > [r[0] doubleValue] + frame / 2 && k.doubleValue < [r[1] doubleValue] - frame / 2) {
                            [pts addObject:@{@"time": k, @"kind": @"duck"}];
                            break;
                        }
                    }
                }
                NSMutableArray *times = [NSMutableArray array];
                for (NSDictionary *p in pts) [times addObject:p[@"time"]];
                NSArray<NSNumber *> *base = times.count ? SpliceKit_keyframeVolumeAtTimes(h, times, &err) : @[];
                if (times.count && base.count != times.count) {
                    [targetOut addObject:@{@"handle": h, @"error": err ?: @"could not read the clip's volume"}];
                    plan[@"skip"] = @YES;
                    continue;
                }
                NSMutableArray *writes = [NSMutableArray array];
                for (NSUInteger i = 0; i < pts.count; i++) {
                    double b = base[i].doubleValue;
                    double v = [pts[i][@"kind"] isEqual:@"duck"] ? (b <= -96 ? -96 : fmax(-96, b + amountDb)) : b;
                    [writes addObject:@{@"time": SKA_round([pts[i][@"time"] doubleValue], 4), @"db": SKA_round(v, 2), @"kind": pts[i][@"kind"]}];
                }
                [writes sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [a[@"time"] compare:b[@"time"]]; }];
                plan[@"writes"] = writes;
                NSDictionary *t = plan[@"target"];
                [targetOut addObject:[@{@"handle": h, @"name": t[@"name"], @"role": t[@"role"],
                                        @"start": SKA_round([t[@"start"] doubleValue], 3), @"end": SKA_round([t[@"end"] doubleValue], 3),
                                        @"duckedRanges": plan[@"ranges"], @"keyframes": writes} mutableCopy]];
            }

            NSMutableArray *rangesOut = [NSMutableArray array];
            for (NSArray<NSNumber *> *r in ranges) [rangesOut addObject:@[SKA_round(r[0].doubleValue, 3), SKA_round(r[1].doubleValue, 3)]];
            NSMutableDictionary *out = [@{@"speechSource": speechSource, @"speechRangeCount": @(ranges.count),
                                          @"speechRanges": rangesOut.count > 500 ? [rangesOut subarrayWithRange:NSMakeRange(0, 500)] : rangesOut,
                                          @"amountDb": @(amountDb), @"fadeSeconds": @(fade), @"paddingSeconds": @(padding),
                                          @"targets": targetOut} mutableCopy];
            if (speakers.count) {
                NSMutableArray *sp = [NSMutableArray array];
                for (NSDictionary *c in speakers) [sp addObject:c[@"handle"]];
                out[@"speechClips"] = sp;
            }
            if (notes.count) out[@"notes"] = notes;
            if (dryRun) { out[@"status"] = @"dry_run"; result = out; return; }
            if (ranges.count == 0) { out[@"status"] = @"ok"; out[@"note"] = @"no speech found; nothing changed"; result = out; return; }

            id anchor = nil;
            for (NSDictionary *plan in plans) {
                if ([plan[@"skip"] boolValue] || [plan[@"writes"] count] == 0) continue;
                anchor = SpliceKit_keyframeResolveClip(plan[@"target"][@"handle"], NULL, NULL, NULL, NULL);
                if (anchor) break;
            }
            if (!anchor) { out[@"status"] = @"ok"; out[@"note"] = @"no target clip overlaps the speech; nothing changed"; result = out; return; }
            BOOL opened = SpliceKit_keyframeActionBegin(anchor, undoName);
            NSUInteger total = 0;
            @try {
                NSUInteger idx = 0;
                for (NSDictionary *plan in plans) {
                    NSMutableDictionary *tOut = targetOut[idx++];
                    if ([plan[@"skip"] boolValue] || [plan[@"writes"] count] == 0) continue;
                    NSString *err = nil;
                    NSUInteger n = SpliceKit_keyframeWriteVolumePoints(plan[@"target"][@"handle"], plan[@"writes"], &err);
                    tOut[@"keyframesWritten"] = @(n);
                    if (err) tOut[@"error"] = err;
                    total += n;
                }
            } @finally {
                if (opened) SpliceKit_keyframeActionEnd(anchor, undoName);
            }
            out[@"status"] = total ? @"ok" : @"failed";
            out[@"keyframesWritten"] = @(total);
            out[@"undoName"] = undoName;
            out[@"undoRegistered"] = @(opened);
            result = out;
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception ducking audio: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Ducking failed (the main thread did not answer)"};
}

#pragma mark - audio.setEnhancements

@protocol SKAEnhanceAudioManagerInit
- (instancetype)initWithEffectStack:(id)effectStack andDelegate:(id)delegate;
@end

static id SKA_managerFor(id clip, id *outStack) {
    Class mgrClass = objc_getClass("FFEnhanceAudioManager");
    if (!mgrClass) return nil;
    id stack = nil;
    @try {
        SEL sel = NSSelectorFromString(@"enhancementEffectStackForItem:");
        if ([mgrClass respondsToSelector:sel]) stack = ((id (*)(Class, SEL, id))objc_msgSend)(mgrClass, sel, clip);
        if (!stack) {
            SEL ae = NSSelectorFromString(@"audioEffectsForIdentifier:");
            if ([clip respondsToSelector:ae]) stack = ((id (*)(id, SEL, unsigned long long))objc_msgSend)(clip, ae, 3ULL);
        }
    } @catch (NSException *e) {}
    if (!stack) return nil;
    if (outStack) *outStack = stack;
    @try {
        // Through a declared init so ARC treats it as one (it consumes the alloc'd object).
        if (![mgrClass instancesRespondToSelector:@selector(initWithEffectStack:andDelegate:)]) return nil;
        return [(id<SKAEnhanceAudioManagerInit>)[mgrClass alloc] initWithEffectStack:stack andDelegate:nil];
    } @catch (NSException *e) {
        return nil;
    }
}

static BOOL SKA_bool0(id obj, NSString *sel) {
    SEL s = NSSelectorFromString(sel);
    if (![obj respondsToSelector:s]) return NO;
    @try { return ((BOOL (*)(id, SEL))objc_msgSend)(obj, s); } @catch (NSException *e) { return NO; }
}

static double SKA_double0(id obj, NSString *sel) {
    SEL s = NSSelectorFromString(sel);
    if (![obj respondsToSelector:s]) return NAN;
    @try { return ((double (*)(id, SEL))objc_msgSend)(obj, s); } @catch (NSException *e) { return NAN; }
}

static int SKA_int0(id obj, NSString *sel) {
    SEL s = NSSelectorFromString(sel);
    if (![obj respondsToSelector:s]) return -1;
    @try { return ((int (*)(id, SEL))objc_msgSend)(obj, s); } @catch (NSException *e) { return -1; }
}

// Manager value -> inspector percent with the manager's own converter (NSNull when unknown).
static id SKA_toPercent(NSString *converter, double value) {
    Class mgrClass = objc_getClass("FFEnhanceAudioManager");
    SEL s = NSSelectorFromString(converter);
    if (isnan(value) || !mgrClass || ![mgrClass respondsToSelector:s]) return [NSNull null];
    @try { return @(((int (*)(Class, SEL, double))objc_msgSend)(mgrClass, s, value)); } @catch (NSException *e) { return [NSNull null]; }
}

static BOOL SKA_fromPercent(NSString *converter, int percent, double *out) {
    Class mgrClass = objc_getClass("FFEnhanceAudioManager");
    SEL s = NSSelectorFromString(converter);
    if (!mgrClass || ![mgrClass respondsToSelector:s]) return NO;
    @try { *out = ((double (*)(Class, SEL, int))objc_msgSend)(mgrClass, s, percent); return YES; } @catch (NSException *e) { return NO; }
}

// FCP's hum frequency codes: 7 = 50 Hz, 6 = 60 Hz (as its FCPXML export and import map
// them: <adjust-humReduction frequency="50"> <-> 7).
static NSString *SKA_humName(int f) {
    switch (f) {
        case 7: return @"50Hz";
        case 6: return @"60Hz";
        default: return f < 0 ? @"unknown" : [NSString stringWithFormat:@"code %d", f];
    }
}

static NSDictionary *SKA_enhancementState(id m) {
    double la = SKA_double0(m, @"loudnessAmount"), lu = SKA_double0(m, @"loudnessUniformity");
    double nr = SKA_double0(m, @"noiseReductionAmount"), vi = SKA_double0(m, @"voiceIsolationAmount");
    int hum = SKA_int0(m, @"humFrequency");
    return @{
        @"loudness": @{@"enabled": @(SKA_bool0(m, @"loudnessEnabled")),
                       @"amount": SKA_toPercent(@"loudnessAmountToPercentage:", la),
                       @"uniformity": SKA_toPercent(@"loudnessUniformityToPercentage:", lu),
                       @"rawAmount": isnan(la) ? [NSNull null] : SKA_round(la, 4),
                       @"rawUniformity": isnan(lu) ? [NSNull null] : SKA_round(lu, 4)},
        @"noiseRemoval": @{@"enabled": @(SKA_bool0(m, @"noiseReductionEnabled")),
                           @"amount": SKA_toPercent(@"noiseReductionToPercentage:", nr),
                           @"rawAmount": isnan(nr) ? [NSNull null] : SKA_round(nr, 4)},
        @"voiceIsolation": @{@"enabled": @(SKA_bool0(m, @"voiceIsolationEnabled")),
                             @"amount": SKA_toPercent(@"voiceIsolationAmountToPercentage:", vi),
                             @"rawAmount": isnan(vi) ? [NSNull null] : SKA_round(vi, 4)},
        @"humRemoval": @{@"enabled": @(SKA_bool0(m, @"humEnabled")), @"frequency": SKA_humName(hum), @"rawFrequency": @(hum)},
        @"analyzing": @(SKA_bool0(m, @"analyzing")),
        @"warningState": @(SKA_int0(m, @"warningState")),
    };
}

// A cleanup argument: a number 0-100 (on, at that percent), true/"on" (on, amount kept),
// false/"off" (off). Returns NO with an error for anything else.
static BOOL SKA_parseCleanup(id v, NSString *name, BOOL *outEnable, int *outPercent, BOOL *outHavePercent, NSString **outError) {
    *outHavePercent = NO;
    if (SKA_isBool(v)) { *outEnable = [v boolValue]; return YES; }
    if (SKA_isNumber(v)) {
        double d = [v doubleValue];
        if (!isfinite(d) || d < 0 || d > 100) { *outError = [NSString stringWithFormat:@"%@ must be 0-100 (percent), true or \"off\"", name]; return NO; }
        *outEnable = YES; *outPercent = (int)llround(d); *outHavePercent = YES;
        return YES;
    }
    if ([v isKindOfClass:[NSString class]]) {
        NSString *s = [v lowercaseString];
        if ([s isEqualToString:@"off"] || [s isEqualToString:@"false"] || [s isEqualToString:@"none"]) { *outEnable = NO; return YES; }
        if ([s isEqualToString:@"on"] || [s isEqualToString:@"true"]) { *outEnable = YES; return YES; }
    }
    *outError = [NSString stringWithFormat:@"%@ must be 0-100 (percent), true/\"on\" or \"off\"", name];
    return NO;
}

NSDictionary *SpliceKit_handleAudioSetEnhancements(NSDictionary *params) {
    typedef struct { BOOL given, enable, havePercent; int percent; } Change;
    Change loud = {0}, noise = {0}, voice = {0};
    BOOL haveUniformity = NO; int uniformity = 0;
    BOOL haveHum = NO, humOn = NO; int humCode = 0;
    NSString *err = nil;
    id v;
    if ((v = params[@"loudness"]) && v != [NSNull null]) {
        loud.given = YES;
        if (!SKA_parseCleanup(v, @"loudness", &loud.enable, &loud.percent, &loud.havePercent, &err)) return @{@"error": err};
    }
    if ((v = params[@"loudnessUniformity"]) && v != [NSNull null]) {
        if (!SKA_isNumber(v) || [v doubleValue] < 0 || [v doubleValue] > 100) return @{@"error": @"loudnessUniformity must be 0-100 (percent)"};
        haveUniformity = YES; uniformity = (int)llround([v doubleValue]);
        if (!loud.given) { loud.given = YES; loud.enable = YES; }
        if (!loud.enable) return @{@"error": @"loudnessUniformity needs loudness on"};
    }
    if ((v = params[@"noiseRemoval"]) && v != [NSNull null]) {
        noise.given = YES;
        if (!SKA_parseCleanup(v, @"noiseRemoval", &noise.enable, &noise.percent, &noise.havePercent, &err)) return @{@"error": err};
    }
    if ((v = params[@"voiceIsolation"]) && v != [NSNull null]) {
        voice.given = YES;
        if (!SKA_parseCleanup(v, @"voiceIsolation", &voice.enable, &voice.percent, &voice.havePercent, &err)) return @{@"error": err};
    }
    if ((v = params[@"humRemoval"]) && v != [NSNull null]) {
        NSString *s = [v isKindOfClass:[NSString class]] ? [[[v lowercaseString] stringByReplacingOccurrencesOfString:@" " withString:@""] copy] : nil;
        if (SKA_isBool(v) && ![v boolValue]) s = @"off";
        if ([s isEqualToString:@"off"] || [s isEqualToString:@"none"]) { haveHum = YES; humOn = NO; }
        else if ([s isEqualToString:@"50hz"] || [s isEqualToString:@"50"]) { haveHum = YES; humOn = YES; humCode = 7; }
        else if ([s isEqualToString:@"60hz"] || [s isEqualToString:@"60"]) { haveHum = YES; humOn = YES; humCode = 6; }
        else return @{@"error": @"humRemoval must be \"off\", \"50Hz\" or \"60Hz\""};
    }
    BOOL anyChange = loud.given || noise.given || voice.given || haveHum;
    BOOL dryRun = [params[@"dryRun"] boolValue];
    NSString *undoName = @"Audio Enhancements";

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            NSString *rerr = nil;
            id clip = SpliceKit_keyframeResolveClip(params[@"handle"], NULL, NULL, NULL, &rerr);
            if (!clip) { result = @{@"error": rerr}; return; }
            if (!objc_getClass("FFEnhanceAudioManager")) { result = @{@"error": @"This Final Cut Pro has no FFEnhanceAudioManager"}; return; }
            id stack = nil;
            id m = SKA_managerFor(clip, &stack);
            if (!m) { result = @{@"error": @"This clip has no audio enhancements to set (no audio, or Final Cut Pro offers none for it)"}; return; }
            NSDictionary *before = SKA_enhancementState(m);
            NSMutableDictionary *out = [@{@"handle": params[@"handle"], @"name": SpliceKit_displayNameForItem(clip) ?: @"",
                                          @"before": before} mutableCopy];
            if (!anyChange) { out[@"status"] = @"ok"; out[@"note"] = @"nothing requested; this is the current state"; result = out; return; }
            if (dryRun) {
                // What would change: each setting given, on or off with its amount.
                NSMutableDictionary *requested = [NSMutableDictionary dictionary];
                Change changes[3] = {loud, noise, voice};
                NSArray *names = @[@"loudness", @"noiseRemoval", @"voiceIsolation"];
                for (int k = 0; k < 3; k++) {
                    if (!changes[k].given) continue;
                    NSMutableDictionary *r = [@{@"enabled": @(changes[k].enable)} mutableCopy];
                    if (changes[k].havePercent) r[@"percent"] = @(changes[k].percent);
                    requested[names[k]] = r;
                }
                if (haveUniformity) requested[@"loudnessUniformity"] = @(uniformity);
                if (haveHum) requested[@"humRemoval"] = humOn ? (humCode == 7 ? @"50Hz" : @"60Hz") : @"off";
                out[@"requested"] = requested;
                out[@"status"] = @"dry_run"; result = out; return;
            }

            NSMutableArray *errors = [NSMutableArray array];
            NSMutableArray *done = [NSMutableArray array];
            BOOL analysisStarted = NO;
            BOOL (^call)(NSString *, NSString *, BOOL (^)(NSError **)) = ^BOOL(NSString *label, NSString *selName, BOOL (^invoke)(NSError **)) {
                if (![m respondsToSelector:NSSelectorFromString(selName)]) {
                    [errors addObject:[NSString stringWithFormat:@"%@: FFEnhanceAudioManager has no %@", label, selName]];
                    return NO;
                }
                NSError *e = nil;
                BOOL ok = NO;
                @try { ok = invoke(&e); } @catch (NSException *ex) { e = nil; [errors addObject:[NSString stringWithFormat:@"%@: %@", label, ex.reason]]; return NO; }
                if (!ok || e) [errors addObject:[NSString stringWithFormat:@"%@: %@", label, e.localizedDescription ?: @"Final Cut Pro refused"]];
                else [done addObject:label];
                return ok && !e;
            };
            BOOL (^enable)(NSString *, NSString *, BOOL) = ^BOOL(NSString *label, NSString *selName, BOOL on) {
                return call(label, selName, ^BOOL(NSError **e) {
                    return ((BOOL (*)(id, SEL, BOOL, NSError **))objc_msgSend)(m, NSSelectorFromString(selName), on, e);
                });
            };
            BOOL (^amount)(NSString *, NSString *, NSString *, int) = ^BOOL(NSString *label, NSString *selName, NSString *conv, int pct) {
                double value = 0;
                if (!SKA_fromPercent(conv, pct, &value)) { [errors addObject:[NSString stringWithFormat:@"%@: no converter %@", label, conv]]; return NO; }
                return call(label, selName, ^BOOL(NSError **e) {
                    return ((BOOL (*)(id, SEL, double, NSError **))objc_msgSend)(m, NSSelectorFromString(selName), value, e);
                });
            };

            BOOL opened = SpliceKit_keyframeActionBegin(clip, undoName);
            @try {
                SEL about = NSSelectorFromString(@"aboutToModifyEffectStack");
                if ([stack respondsToSelector:about]) ((void (*)(id, SEL))objc_msgSend)(stack, about);
                // As FCP's Audio Enhancements tool: analysis first when the clip needs it.
                BOOL turningOn = (loud.given && loud.enable) || (noise.given && noise.enable) || (voice.given && voice.enable);
                if (turningOn && SKA_int0(m, @"warningState") == 2 && [m respondsToSelector:NSSelectorFromString(@"startAnalysis")]) {
                    ((void (*)(id, SEL))objc_msgSend)(m, NSSelectorFromString(@"startAnalysis"));
                    analysisStarted = YES;
                }
                if (loud.given) {
                    if (enable(loud.enable ? @"loudness on" : @"loudness off", @"enableLoudness:error:", loud.enable) && loud.enable) {
                        if (loud.havePercent) amount(@"loudness amount", @"setLoudnessAmount:error:", @"percentageToLoudnessAmount:", loud.percent);
                        if (haveUniformity) amount(@"loudness uniformity", @"setLoudnessUniformity:error:", @"percentageToLoudnessUniformity:", uniformity);
                    }
                }
                if (noise.given) {
                    if (enable(noise.enable ? @"noise removal on" : @"noise removal off", @"enableNoiseReduction:error:", noise.enable) && noise.enable && noise.havePercent) {
                        amount(@"noise removal amount", @"setNoiseReductionAmount:error:", @"percentageToNoiseReduction:", noise.percent);
                    }
                }
                if (voice.given) {
                    if (enable(voice.enable ? @"voice isolation on" : @"voice isolation off", @"enableVoiceIsolation:error:", voice.enable) && voice.enable && voice.havePercent) {
                        amount(@"voice isolation amount", @"setVoiceIsolationAmount:error:", @"percentageToVoiceIsolationAmount:", voice.percent);
                    }
                }
                if (haveHum) {
                    if (enable(humOn ? @"hum removal on" : @"hum removal off", @"enableHumReduction:error:", humOn) && humOn) {
                        int code = humCode;
                        call(@"hum frequency", @"setHumFrequency:error:", ^BOOL(NSError **e) {
                            return ((BOOL (*)(id, SEL, int, NSError **))objc_msgSend)(m, NSSelectorFromString(@"setHumFrequency:error:"), code, e);
                        });
                    }
                }
            } @finally {
                if (opened) SpliceKit_keyframeActionEnd(clip, undoName);
            }
            id after = SKA_managerFor(clip, NULL) ?: m;
            out[@"after"] = SKA_enhancementState(after);
            out[@"applied"] = done;
            if (errors.count) out[@"errors"] = errors;
            if (analysisStarted) out[@"analysisStarted"] = @YES;
            out[@"status"] = errors.count ? (done.count ? @"partial" : @"failed") : @"ok";
            out[@"undoName"] = undoName;
            out[@"undoRegistered"] = @(opened);
            result = out;
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception setting audio enhancements: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Setting audio enhancements failed (the main thread did not answer)"};
}
