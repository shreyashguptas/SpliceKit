//
//  SpliceKitTranscriptPanel+Alignment.m
//  Word-edge refinement after a transcription (open_transcript(alignment="refine"), the
//  default), and the "speech without words" spans it finds.
//
//  An engine's word times are estimates (Whisper's were measured up to 0.3 s off), so a
//  cut on them clipped the neighbouring words. helpers/word-aligner.swift moves each edge
//  onto where the speech starts and stops in the audio, with no speech model; its header
//  has the method. It runs once per media file, in file time, after any engine produced
//  the run's words and before they are adopted and placed on the timeline:
//      file time = word.sourceMediaTime - the clip's mediaOrigin
//  (sourceMediaTime is in FCP's source time, which includes a file's embedded timecode).
//  The helper also reports voiced spans no word covers; they are kept in source time and
//  placed on the timeline like words, so get_transcript can warn about a restart or a
//  word the engine dropped.
//

#import "SpliceKitTranscriptPanel+Private.h"
#import "SpliceKitTranscriptPlacement.h"

#pragma mark - The helper

NSString *SpliceKitTranscript_wordAlignerPath(void) {
    return SpliceKit_findHelperTool(@"word-aligner", @"SPLICEKIT_WORD_ALIGNER_PATH");
}

NSDictionary *SpliceKitTranscript_runWordAligner(NSString *helper, NSString *mediaPath,
                                                 NSArray<NSDictionary *> *words, NSString **errorOut) {
    if (errorOut) *errorOut = nil;
    if (helper.length == 0) {
        if (errorOut) *errorOut = @"the word-aligner helper is not installed (make deploy)";
        return nil;
    }
    NSData *json = [NSJSONSerialization dataWithJSONObject:words options:0 error:nil];
    NSString *input = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"splicekit_align_%@.json", [NSUUID UUID].UUIDString]];
    if (![json writeToFile:input atomically:YES]) {
        if (errorOut) *errorOut = @"could not write the words for the word-aligner";
        return nil;
    }
    // Decoding is the slow part: allow a minute plus a second per minute of audio spanned.
    double span = 0;
    for (NSDictionary *w in words) span = MAX(span, [w[@"endTime"] doubleValue]);
    NSTimeInterval timeout = 60.0 + span / 60.0;

    int status = -1;
    NSData *outData = nil, *errData = nil;
    NSError *launchError = nil;
    SpliceKitProcessOutcome outcome = SpliceKit_runProcess(helper, @[mediaPath, @"--words", input], nil,
        SpliceKitProcessNullStdin, timeout, &status, &outData, &errData, &launchError);
    [[NSFileManager defaultManager] removeItemAtPath:input error:nil];
    if (outcome == SpliceKitProcessLaunchFailed) {
        if (errorOut) *errorOut = [NSString stringWithFormat:@"word-aligner did not start: %@",
                                   launchError.localizedDescription ?: @"unknown"];
        return nil;
    }
    if (outcome == SpliceKitProcessTimedOut) {
        if (errorOut) *errorOut = [NSString stringWithFormat:@"word-aligner took longer than %.0f s", timeout];
        return nil;
    }
    if (status != 0) {
        NSString *err = [[NSString alloc] initWithData:errData ?: [NSData data] encoding:NSUTF8StringEncoding] ?: @"";
        err = [err stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([err hasPrefix:@"ERROR:"]) err = [err substringFromIndex:6];
        if (errorOut) *errorOut = [NSString stringWithFormat:@"word-aligner failed (exit %d)%@%@", status,
                                   err.length ? @": " : @"", err];
        return nil;
    }
    id parsed = [NSJSONSerialization JSONObjectWithData:outData ?: [NSData data] options:0 error:nil];
    if (![parsed isKindOfClass:[NSDictionary class]] || ![parsed[@"words"] isKindOfClass:[NSArray class]] ||
        [parsed[@"words"] count] != words.count) {
        if (errorOut) *errorOut = @"word-aligner returned output that could not be read";
        return nil;
    }
    return parsed;
}

static double SpliceKitAlign_round3(double x) { return round(x * 1000.0) / 1000.0; }

@implementation SpliceKitTranscriptPanel (Alignment)

- (void)forgetAlignment {
    self.alignmentReport = nil;
    @synchronized (self.mutableWords) {
        self.sourceSpeechWithoutWords = [NSMutableArray array];
    }
    self.speechWithoutWordsOnTimeline = @[];
}

- (void)refineWordEdgesForClips:(NSArray<NSDictionary *> *)clipInfos then:(dispatch_block_t)finish {
    BOOL refine = ![self.alignment isEqualToString:@"none"];
    NSString *engineName = [self engineIdentifier];
    BOOL verbatimSupported = (self.engine == SpliceKitTranscriptEngineWhisper ||
                              self.engine == SpliceKitTranscriptEngineParakeet);
    BOOL verbatim = self.verbatim && verbatimSupported;
    BOOL verbatimIgnored = self.verbatim && !verbatimSupported;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableDictionary *report = [NSMutableDictionary dictionary];
        report[@"mode"] = refine ? @"refine" : @"none";
        report[@"verbatim"] = @(verbatim);
        if (verbatimIgnored) {
            report[@"verbatimNote"] = [NSString stringWithFormat:
                @"verbatim is supported by Whisper and Parakeet only; %@ ran as usual", engineName];
        }
        @synchronized (self.mutableWords) {
            self.sourceSpeechWithoutWords = [NSMutableArray array];
        }
        self.speechWithoutWordsOnTimeline = @[];
        if (refine) {
            self.progressMessage = @"Refining word edges from the audio";
            [self refineWordEdgesNowForClips:clipInfos report:report];
        }
        self.alignmentReport = report;
        dispatch_async(dispatch_get_main_queue(), finish);
    });
}

// The refinement itself, on a background thread. clipInfos: the run's clips (mediaURL,
// mediaOrigin, rateFactor); nil in file mode (the words' times are already file times).
- (void)refineWordEdgesNowForClips:(NSArray<NSDictionary *> *)clipInfos report:(NSMutableDictionary *)report {
    NSString *helper = SpliceKitTranscript_wordAlignerPath();
    if (!helper) {
        report[@"applied"] = @NO;
        report[@"note"] = @"word edges not refined: the word-aligner helper is not installed (make deploy, then restart Final Cut Pro)";
        SpliceKit_log(@"[Transcript] word-aligner not found; word edges left as the engine gave them");
        return;
    }

    NSMutableDictionary<NSString *, NSNumber *> *origins = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSNumber *> *rates = [NSMutableDictionary dictionary];
    for (NSDictionary *info in clipInfos) {
        NSString *path = [info[@"mediaURL"] isKindOfClass:[NSURL class]] ? [info[@"mediaURL"] path] : nil;
        if (!path.length || origins[path]) continue;
        origins[path] = @([info[@"mediaOrigin"] doubleValue]);
        double rate = info[@"rateFactor"] ? [info[@"rateFactor"] doubleValue] : 1.0;
        rates[path] = @(rate > 0 ? rate : 1.0);
    }

    // One entry per transcribed word (a clip used twice gives its words twice here), in
    // file order per media file.
    NSMutableDictionary<NSString *, NSMutableArray<NSMutableArray<SpliceKitTranscriptWord *> *> *> *byPath =
        [NSMutableDictionary dictionary];
    @synchronized (self.mutableWords) {
        NSMutableDictionary<NSString *, NSMutableArray<SpliceKitTranscriptWord *> *> *byPlace = [NSMutableDictionary dictionary];
        for (SpliceKitTranscriptWord *word in self.mutableWords) {
            NSString *path = word.sourceMediaPath;
            if (path.length == 0) continue;
            NSString *key = [NSString stringWithFormat:@"%@|%.3f|%@", path, word.sourceMediaTime, word.text ?: @""];
            NSMutableArray *same = byPlace[key];
            if (!same) {
                same = [NSMutableArray array];
                byPlace[key] = same;
                if (!byPath[path]) byPath[path] = [NSMutableArray array];
                [byPath[path] addObject:same];
            }
            [same addObject:word];
        }
    }

    NSMutableArray<NSNumber *> *moves = [NSMutableArray array];
    NSMutableArray<NSString *> *problems = [NSMutableArray array];
    NSMutableArray<SpliceKitTranscriptWord *> *spans = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *placedSpans = [NSMutableArray array];
    NSUInteger filesDone = 0, fileIndex = 0;
    for (NSString *path in byPath) {
        fileIndex++;
        if (clipInfos && !origins[path]) {
            // Without its clip's mediaOrigin the words' source times cannot be turned into
            // file times; refining at the wrong place would move good edges.
            [problems addObject:[NSString stringWithFormat:@"%@: no clip on the timeline names this file",
                                 path.lastPathComponent]];
            continue;
        }
        self.progressMessage =[NSString stringWithFormat:@"Refining word edges %lu/%lu: %@",
                                (unsigned long)fileIndex, (unsigned long)byPath.count, path.lastPathComponent];
        double origin = [origins[path] doubleValue];
        double rate = rates[path] ? [rates[path] doubleValue] : 1.0;
        NSMutableArray<NSMutableArray<SpliceKitTranscriptWord *> *> *groups = byPath[path];
        [groups sortUsingComparator:^NSComparisonResult(NSArray *a, NSArray *b) {
            double ta = [(SpliceKitTranscriptWord *)a.firstObject sourceMediaTime];
            double tb = [(SpliceKitTranscriptWord *)b.firstObject sourceMediaTime];
            return ta < tb ? NSOrderedAscending : (ta > tb ? NSOrderedDescending : NSOrderedSame);
        }];
        NSMutableArray<NSDictionary *> *input = [NSMutableArray arrayWithCapacity:groups.count];
        for (NSArray<SpliceKitTranscriptWord *> *group in groups) {
            SpliceKitTranscriptWord *first = group.firstObject;
            double duration = 0;
            for (SpliceKitTranscriptWord *w in group) duration = MAX(duration, w.duration);
            double start = first.sourceMediaTime - origin;
            [input addObject:@{@"word": first.text ?: @"", @"startTime": @(start),
                               @"endTime": @(start + MAX(duration / rate, 0.001))}];
        }
        NSString *problem = nil;
        NSDictionary *result = SpliceKitTranscript_runWordAligner(helper, path, input, &problem);
        if (!result) {
            [problems addObject:[NSString stringWithFormat:@"%@: %@", path.lastPathComponent, problem]];
            SpliceKit_log(@"[Transcript] Word edges of %@ not refined: %@", path.lastPathComponent, problem);
            continue;
        }
        filesDone++;
        NSArray<NSDictionary *> *refined = result[@"words"];
        // In file mode the timeline position is the file time plus where the file was placed.
        double fileModeOffset = 0;
        BOOL haveOffset = NO;
        @synchronized (self.mutableWords) {
            for (NSUInteger i = 0; i < groups.count && i < refined.count; i++) {
                NSDictionary *r = refined[i];
                if (![r[@"start"] isKindOfClass:[NSNumber class]] || ![r[@"end"] isKindOfClass:[NSNumber class]]) continue;
                double oldStart = [input[i][@"startTime"] doubleValue];
                double newStart = [r[@"start"] doubleValue];
                double newEnd = [r[@"end"] doubleValue];
                if (!(newEnd > newStart)) continue;
                for (SpliceKitTranscriptWord *word in groups[i]) {
                    if (!haveOffset && !clipInfos) {
                        fileModeOffset = word.startTime - oldStart;
                        haveOffset = YES;
                    }
                    word.startTime += (newStart - oldStart) * rate;
                    word.duration = (newEnd - newStart) * rate;
                    word.endTime = word.startTime + word.duration;
                    word.sourceMediaTime = newStart + origin;
                }
                [moves addObject:@([r[@"adjusted"] doubleValue])];
            }
        }
        for (NSDictionary *span in [result[@"speechWithoutWords"] isKindOfClass:[NSArray class]]
                                    ? result[@"speechWithoutWords"] : @[]) {
            double s = [span[@"start"] doubleValue], e = [span[@"end"] doubleValue];
            if (!(e > s)) continue;
            SpliceKitTranscriptWord *spanWord = [[SpliceKitTranscriptWord alloc] init];
            spanWord.text = @"";
            spanWord.sourceMediaPath = path;
            spanWord.sourceMediaTime = s + origin;
            spanWord.duration = (e - s) * rate;
            spanWord.startTime = fileModeOffset + s;
            spanWord.endTime = spanWord.startTime + spanWord.duration;
            [spans addObject:spanWord];
            if (!clipInfos) {
                [placedSpans addObject:@{@"startTime": @(fileModeOffset + s), @"endTime": @(fileModeOffset + e)}];
            }
        }
    }

    [moves sortUsingSelector:@selector(compare:)];
    report[@"applied"] = @(filesDone > 0);
    report[@"files"] = @(filesDone);
    report[@"wordsAligned"] = @(moves.count);
    NSUInteger moved = 0;
    for (NSNumber *m in moves) if (m.doubleValue >= 0.02) moved++;
    report[@"wordsMoved"] = @(moved);
    if (moves.count > 0) {
        report[@"medianAdjustedMs"] = @(round([moves[moves.count / 2] doubleValue] * 1000.0));
        report[@"maxAdjustedMs"] = @(round([moves.lastObject doubleValue] * 1000.0));
    }
    if (problems.count > 0) {
        report[@"note"] = [NSString stringWithFormat:@"word edges not refined for %lu file(s): %@",
                           (unsigned long)problems.count, [problems componentsJoinedByString:@"; "]];
    }
    @synchronized (self.mutableWords) {
        self.sourceSpeechWithoutWords = spans;
    }
    if (!clipInfos) self.speechWithoutWordsOnTimeline = placedSpans;
    SpliceKit_log(@"[Transcript] Word edges refined in %lu file(s): %lu words, median move %@ ms, "
                  @"%lu voiced span(s) with no words",
                  (unsigned long)filesDone, (unsigned long)moves.count, report[@"medianAdjustedMs"] ?: @0,
                  (unsigned long)spans.count);
}

// Places the speech-without-words spans on the timeline's clips like words. Called by
// -placeWordsFromTimeline with the clip rows it built.
- (void)placeSpeechWithoutWordsOnClips:(NSArray<NSDictionary *> *)clips frame:(double)frame {
    NSArray<SpliceKitTranscriptWord *> *spans;
    @synchronized (self.mutableWords) {
        spans = [self.sourceSpeechWithoutWords copy];
    }
    if (spans.count == 0) {
        self.speechWithoutWordsOnTimeline = @[];
        return;
    }
    NSMutableArray<NSDictionary *> *rows = [NSMutableArray arrayWithCapacity:spans.count];
    for (SpliceKitTranscriptWord *span in spans) {
        [rows addObject:@{@"path": span.sourceMediaPath ?: @"",
                          @"sourceMediaTime": @(span.sourceMediaTime),
                          @"duration": @(span.duration)}];
    }
    NSMutableArray<NSDictionary *> *placed = [NSMutableArray array];
    for (NSDictionary *p in SpliceKitTranscript_placeWords(rows, clips, frame)) {
        double s = [p[@"startTime"] doubleValue], d = [p[@"duration"] doubleValue];
        if (d <= 0) continue;
        [placed addObject:@{@"startTime": @(s), @"endTime": @(s + d)}];
    }
    self.speechWithoutWordsOnTimeline = placed;
}

- (NSArray<NSDictionary *> *)speechWithoutWordsSourceDictionaries {
    NSMutableArray *out = [NSMutableArray array];
    @synchronized (self.mutableWords) {
        for (SpliceKitTranscriptWord *span in self.sourceSpeechWithoutWords) {
            [out addObject:@{@"path": span.sourceMediaPath ?: @"",
                             @"sourceMediaTime": @(span.sourceMediaTime),
                             @"duration": @(span.duration),
                             @"startTime": @(span.startTime)}];
        }
    }
    return out;
}

- (void)restoreSpeechWithoutWordsFromDictionaries:(NSArray *)dicts {
    NSMutableArray<SpliceKitTranscriptWord *> *spans = [NSMutableArray array];
    for (NSDictionary *d in [dicts isKindOfClass:[NSArray class]] ? dicts : @[]) {
        if (![d isKindOfClass:[NSDictionary class]]) continue;
        SpliceKitTranscriptWord *span = [[SpliceKitTranscriptWord alloc] init];
        span.text = @"";
        span.sourceMediaPath = [d[@"path"] isKindOfClass:[NSString class]] ? d[@"path"] : @"";
        span.sourceMediaTime = [d[@"sourceMediaTime"] doubleValue];
        span.duration = [d[@"duration"] doubleValue];
        span.startTime = [d[@"startTime"] doubleValue];
        span.endTime = span.startTime + span.duration;
        if (span.duration > 0) [spans addObject:span];
    }
    @synchronized (self.mutableWords) {
        self.sourceSpeechWithoutWords = spans;
    }
}

// The state getState reports: the alignment used, and each span as a warning.
- (void)addAlignmentStateTo:(NSMutableDictionary *)state windowStart:(double)windowStart windowEnd:(double)windowEnd {
    NSDictionary *report = self.alignmentReport;
    if (report) {
        state[@"alignment"] = report;
        state[@"verbatim"] = report[@"verbatim"] ?: @NO;
    } else {
        // A transcript made before word-edge refinement, or none yet: say what the next
        // run will do.
        state[@"alignment"] = @{@"mode": [self.alignment isEqualToString:@"none"] ? @"none" : @"refine",
                                @"applied": @NO,
                                @"note": self.mutableWords.count
                                    ? @"this transcript was made without word-edge refinement; transcribe again to refine"
                                    : @"applies to the next transcription"};
    }
    NSArray<NSDictionary *> *spans = self.speechWithoutWordsOnTimeline ?: @[];
    NSMutableArray *list = [NSMutableArray array];
    for (NSDictionary *span in spans) {
        double s = [span[@"startTime"] doubleValue], e = [span[@"endTime"] doubleValue];
        if (e <= windowStart || s >= windowEnd) continue;
        [list addObject:@{
            @"startTime": @(SpliceKitAlign_round3(s)),
            @"endTime": @(SpliceKitAlign_round3(e)),
            @"duration": @(SpliceKitAlign_round3(e - s)),
            @"warning": [NSString stringWithFormat:@"voice with no words at %.1f–%.1f s — a restart or word may be missing", s, e],
        }];
    }
    [list sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"startTime"] compare:b[@"startTime"]];
    }];
    state[@"speechWithoutWords"] = list;
}

@end
