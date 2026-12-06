//
//  SpliceKitServerOrganize.m
//  SpliceKit - Organising browser clips by handle (from browser.listClips):
//
//    browser.addKeywords     keywords on the whole clip or a range of it
//    browser.removeKeywords  some or all keywords, on the whole clip or a range
//    browser.setRating       Favorite / Reject / Unrated on the whole clip or a range
//    browser.setNotes        the clip's Notes
//
//  and SpliceKit_organizeDescribeBrowserItem, which adds keywords, ratings and notes to the
//  rows browser.listClips returns.
//
//  A browser clip is an FFAnchoredSequence; its media is its primaryObject. The edits are
//  FCP's own FFMediaActions on the sequence, each one action (one undo step):
//  actionAddKeywordsWithNames:forRange:..., actionRemoveKeywordsWithNames:..., and
//  actionAddFavoriteWithRange:markerCategory:... with "favorite" / "reject" / "unfavorite".
//  Ranges are in the primaryObject's time, from its clippedRange; the tool's seconds count
//  from the clip's first frame.
//

#import "SpliceKitServerInternal.h"

static id SKO_send(id target, NSString *selector) {
    SEL sel = NSSelectorFromString(selector);
    if (!target || ![target respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(target, sel);
}

static BOOL SKO_isNumber(id value) {
    return [value isKindOfClass:[NSNumber class]] && ![value isKindOfClass:objc_getClass("__NSCFBoolean")];
}

static NSArray<NSString *> *SKO_strings(id value) {
    NSMutableOrderedSet *out = [NSMutableOrderedSet orderedSet];
    if ([value isKindOfClass:[NSString class]]) {
        for (NSString *part in [(NSString *)value componentsSeparatedByString:@","]) {
            NSString *t = [part stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            if (t.length) [out addObject:t];
        }
    } else if ([value isKindOfClass:[NSArray class]] || [value isKindOfClass:[NSSet class]] ||
               [value isKindOfClass:[NSOrderedSet class]]) {
        for (id v in value) {
            id s = [v isKindOfClass:[NSString class]] ? v : SKO_send(v, @"displayName");
            if (![s isKindOfClass:[NSString class]]) s = SKO_send(v, @"name");
            if ([s isKindOfClass:[NSString class]] && [(NSString *)s length]) [out addObject:s];
        }
    }
    return out.array;
}

static CMTimeRange SKO_clippedRange(id primary) {
    CMTimeRange r = {{0, 0, 0, 0}, {0, 0, 0, 0}};
    SEL sel = NSSelectorFromString(@"clippedRange");
    if ([primary respondsToSelector:sel]) r = ((CMTimeRange (*)(id, SEL))STRET_MSG)(primary, sel);
    return r;
}

static CMTimeRange SKO_rangeOf(id item, NSString *selector) {
    CMTimeRange r = {{0, 0, 0, 0}, {0, 0, 0, 0}};
    SEL sel = NSSelectorFromString(selector);
    if ([item respondsToSelector:sel]) {
        @try { r = ((CMTimeRange (*)(id, SEL))STRET_MSG)(item, sel); } @catch (__unused NSException *e) {}
    }
    return r;
}

static NSArray *SKO_anchoredMarkers(id primary) {
    NSMutableArray *out = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    for (NSString *sel in @[@"anchoredItems", @"markerAnchoredItems"]) {
        id items = SKO_send(primary, sel);
        if ([items isKindOfClass:[NSSet class]] || [items isKindOfClass:[NSOrderedSet class]]) items = [items allObjects];
        if (![items isKindOfClass:[NSArray class]]) continue;
        for (id item in (NSArray *)items) {
            NSString *cls = NSStringFromClass([item class]) ?: @"";
            if (![cls containsString:@"Marker"]) continue;
            NSValue *key = [NSValue valueWithNonretainedObject:item];
            if ([seen containsObject:key]) continue;
            [seen addObject:key];
            [out addObject:item];
        }
    }
    return out;
}

// {start, end} in seconds from the clip's first frame. A marker's own unclippedRange is in
// its local time (it always starts at 0) and holds its length; where it starts in the clip
// is the start of the primaryObject's effectiveRangeOfObject: (whose duration can be the
// whole clip's for a range FCP split, so it is not used).
static NSDictionary *SKO_rangeJSON(id marker, id primary, CMTimeRange clip) {
    CMTimeRange r = SKO_rangeOf(marker, @"unclippedRange");
    if (r.duration.timescale <= 0) r = SKO_rangeOf(marker, @"clippedRange");
    CMTimeRange placed = {{0, 0, 0, 0}, {0, 0, 0, 0}};
    if (SpliceKit_tryReadTimelineRange(primary, marker, &placed)) {
        r.start = placed.start;
        if (r.duration.timescale <= 0) r.duration = placed.duration;
    }
    double start = SpliceKit_secondsFromTime(r.start) - SpliceKit_secondsFromTime(clip.start);
    double end = start + SpliceKit_secondsFromTime(r.duration);
    return @{@"start": @(round(start * 1000.0) / 1000.0), @"end": @(round(end * 1000.0) / 1000.0)};
}

static NSString *SKO_ratingOfMarker(id marker) {
    // Favorite and Reject are both FFAnchoredFavoriteMarker (type "favoriteMarker"); the
    // marker's metadata says which: {category = favorite | reject}.
    id metadata = SKO_send(marker, @"metadata");
    if ([metadata isKindOfClass:[NSDictionary class]]) {
        id category = ((NSDictionary *)metadata)[@"category"];
        if ([category isKindOfClass:[NSString class]]) {
            NSString *c = [(NSString *)category lowercaseString];
            if ([c containsString:@"reject"] || [c containsString:@"hidden"]) return @"reject";
            if ([c containsString:@"favorite"]) return @"favorite";
        }
    }
    NSString *cls = NSStringFromClass([marker class]) ?: @"";
    id type = SKO_send(marker, @"type");
    NSString *t = [type isKindOfClass:[NSString class]] ? [type lowercaseString] : @"";
    if ([cls containsString:@"Favorite"] || [t containsString:@"favorite"]) return @"favorite";
    if ([cls containsString:@"Hidden"] || [cls containsString:@"Reject"] ||
        [t containsString:@"hidden"] || [t containsString:@"reject"]) return @"reject";
    return nil;
}

static NSString *SKO_notes(id item) {
    for (id target in @[item ?: [NSNull null], SKO_send(item, @"primaryObject") ?: [NSNull null]]) {
        if ([target isKindOfClass:[NSNull class]]) continue;
        id v = nil;
        SEL mdSel = NSSelectorFromString(@"mdValueForKey:");
        if ([target respondsToSelector:mdSel]) {
            @try { v = ((id (*)(id, SEL, id))objc_msgSend)(target, mdSel, @"notes"); } @catch (__unused NSException *e) {}
        }
        if (![v isKindOfClass:[NSString class]]) v = SKO_send(target, @"metadataNotes");
        if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) return v;
    }
    return @"";
}

void SpliceKit_organizeDescribeBrowserItem(id item, NSMutableDictionary *info) {
    @try {
        id primary = SKO_send(item, @"primaryObject");
        info[@"notes"] = SKO_notes(item);
        if (!primary) return;
        CMTimeRange clip = SKO_clippedRange(primary);
        double clipSeconds = SpliceKit_secondsFromTime(clip.duration);
        NSMutableOrderedSet *keywords = [NSMutableOrderedSet orderedSet];
        NSMutableArray *keywordRanges = [NSMutableArray array];
        NSMutableArray *ratingRanges = [NSMutableArray array];
        BOOL anyFavorite = NO, anyReject = NO;
        for (id marker in SKO_anchoredMarkers(primary)) {
            NSString *cls = NSStringFromClass([marker class]) ?: @"";
            if ([cls containsString:@"Keyword"] && ![cls containsString:@"Analysis"]) {
                NSArray *names = SKO_strings(SKO_send(marker, @"markerKeywordDisplayNames"));
                if (!names.count) names = SKO_strings(SKO_send(marker, @"markerKeywords"));
                if (!names.count) continue;
                [keywords addObjectsFromArray:names];
                NSMutableDictionary *r = [SKO_rangeJSON(marker, primary, clip) mutableCopy];
                r[@"keywords"] = names;
                [keywordRanges addObject:r];
                continue;
            }
            NSString *rating = SKO_ratingOfMarker(marker);
            if (!rating) continue;
            if ([rating isEqualToString:@"favorite"]) anyFavorite = YES; else anyReject = YES;
            NSMutableDictionary *r = [SKO_rangeJSON(marker, primary, clip) mutableCopy];
            r[@"rating"] = rating;
            [ratingRanges addObject:r];
        }
        // Keywords set on the whole clip outside a marker (metadata), when FCP keeps any.
        [keywords addObjectsFromArray:SKO_strings(SKO_send(primary, @"metadataKeywords"))];
        info[@"keywords"] = keywords.array;
        info[@"keywordRanges"] = keywordRanges;
        info[@"ratingRanges"] = ratingRanges;
        // One word for the whole clip: favorite / reject when one rating covers (nearly) all
        // of it, mixed when parts differ, none when unrated.
        NSString *rating = @"none";
        if (anyFavorite && anyReject) rating = @"mixed";
        else if (anyFavorite || anyReject) {
            double covered = 0;
            for (NSDictionary *r in ratingRanges) covered += [r[@"end"] doubleValue] - [r[@"start"] doubleValue];
            rating = (clipSeconds <= 0 || covered >= clipSeconds - 0.05)
                ? (anyFavorite ? @"favorite" : @"reject")
                : (anyFavorite ? @"partly favorite" : @"partly reject");
        }
        info[@"rating"] = rating;
    } @catch (NSException *e) {
        info[@"organizeError"] = e.reason ?: @"exception";
    }
}

#pragma mark - Resolving a browser clip and a range

static id SKO_browserClip(NSString *handle, NSString **error) {
    if (![handle isKindOfClass:[NSString class]] || handle.length == 0) {
        *error = @"handle is required (a clip's handle from browser_list_clips())";
        return nil;
    }
    id item = SpliceKit_resolveHandle(handle);
    if (!item) {
        *error = [NSString stringWithFormat:@"Handle %@ not found. Re-read handles with browser_list_clips().", handle];
        return nil;
    }
    Class seqClass = objc_getClass("FFAnchoredSequence");
    if (seqClass && ![item isKindOfClass:seqClass]) {
        *error = [NSString stringWithFormat:@"%@ is a %@, not a browser clip (use a handle from browser_list_clips())",
                  handle, NSStringFromClass([item class])];
        return nil;
    }
    if (SpliceKit_browserItemIsProject(item)) {
        *error = [NSString stringWithFormat:@"%@ is a project, not a source clip: keywords, ratings and notes here are "
                  "for browser clips", handle];
        return nil;
    }
    if (!SKO_send(item, @"primaryObject")) {
        *error = [NSString stringWithFormat:@"%@ has no media (primaryObject)", handle];
        return nil;
    }
    return item;
}

// The range to act on, in the primaryObject's time. Both seconds absent = the whole clip.
static BOOL SKO_range(id item, NSDictionary *params, CMTimeRange *out, NSDictionary **echo, NSString **error) {
    CMTimeRange clip = SKO_clippedRange(SKO_send(item, @"primaryObject"));
    double duration = SpliceKit_secondsFromTime(clip.duration);
    if (clip.duration.timescale <= 0 || duration <= 0) {
        *error = @"The clip has no duration to apply a range to";
        return NO;
    }
    id s = params[@"startSeconds"], e = params[@"endSeconds"];
    BOOL hasStart = SKO_isNumber(s), hasEnd = SKO_isNumber(e);
    if ((s && ![s isKindOfClass:[NSNull class]] && !hasStart) || (e && ![e isKindOfClass:[NSNull class]] && !hasEnd)) {
        *error = @"startSeconds and endSeconds must be numbers";
        return NO;
    }
    if (!hasStart && !hasEnd) {
        *out = clip;
        *echo = @{@"start": @0, @"end": @(duration), @"wholeClip": @YES};
        return YES;
    }
    double start = hasStart ? [s doubleValue] : 0, end = hasEnd ? [e doubleValue] : duration;
    if (start < 0 || end > duration + 1e-6 || end - start <= 1e-6) {
        *error = [NSString stringWithFormat:@"The range must satisfy 0 <= start < end <= %.3f (the clip's length in "
                  "seconds from its first frame); got %.3f-%.3f", duration, start, end];
        return NO;
    }
    int32_t ts = clip.start.timescale > 0 ? clip.start.timescale : 600;
    CMTime startTime = SpliceKit_timeFromSeconds(SpliceKit_secondsFromTime(clip.start) + start, ts);
    CMTime durationTime = SpliceKit_timeFromSeconds(end - start, ts);
    CMTimeRange r = {startTime, durationTime};
    *out = r;
    *echo = @{@"start": @(start), @"end": @(end), @"wholeClip": @NO};
    return YES;
}

static NSDictionary *SKO_state(id item) {
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    SpliceKit_organizeDescribeBrowserItem(item, info);
    id name = SKO_send(item, @"displayName");
    info[@"name"] = [name isKindOfClass:[NSString class]] ? name : @"";
    return info;
}

typedef NSDictionary *(^SKOBody)(id item, NSDictionary *before);

static NSDictionary *SKO_run(NSDictionary *params, SKOBody body) {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            NSString *error = nil;
            id item = SKO_browserClip(params[@"handle"], &error);
            if (!item) { result = @{@"error": error}; return; }
            result = body(item, SKO_state(item));
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"The browser clip could not be changed"};
}

static NSDictionary *SKO_result(id item, NSDictionary *params, NSDictionary *before, NSDictionary *range) {
    NSMutableDictionary *out = [@{@"status": @"ok", @"handle": params[@"handle"],
                                  @"before": before, @"after": SKO_state(item)} mutableCopy];
    if (range) out[@"range"] = range;
    return out;
}

static NSString *SKO_errorText(NSError *err) {
    return err ? [NSString stringWithFormat:@": %@", err.localizedDescription] : @"";
}

#pragma mark - browser.addKeywords / browser.removeKeywords

NSDictionary *SpliceKit_handleBrowserAddKeywords(NSDictionary *params) {
    NSArray<NSString *> *keywords = SKO_strings(params[@"keywords"]);
    if (!keywords.count) return @{@"error": @"keywords is required: a list of keyword names"};
    BOOL dryRun = [params[@"dryRun"] boolValue];
    return SKO_run(params, ^NSDictionary *(id item, NSDictionary *before) {
        CMTimeRange range;
        NSDictionary *echo = nil;
        NSString *error = nil;
        if (!SKO_range(item, params, &range, &echo, &error)) return @{@"error": error};
        if (dryRun) return @{@"status": @"dry_run", @"handle": params[@"handle"], @"keywords": keywords,
                             @"range": echo, @"before": before};
        SEL sel = NSSelectorFromString(@"actionAddKeywordsWithNames:forRange:animationHint:error:");
        if (![item respondsToSelector:sel]) return @{@"error": @"This Final Cut Pro has no actionAddKeywordsWithNames:forRange:"};
        NSError *err = nil;
        BOOL ok = ((BOOL (*)(id, SEL, id, CMTimeRange, id, NSError **))objc_msgSend)(
            item, sel, [NSSet setWithArray:keywords], range, nil, &err);
        if (!ok) return @{@"error": [NSString stringWithFormat:@"Final Cut Pro did not add the keywords%@", SKO_errorText(err)]};
        return SKO_result(item, params, before, echo);
    });
}

NSDictionary *SpliceKit_handleBrowserRemoveKeywords(NSDictionary *params) {
    NSArray<NSString *> *requested = SKO_strings(params[@"keywords"]);
    BOOL dryRun = [params[@"dryRun"] boolValue];
    return SKO_run(params, ^NSDictionary *(id item, NSDictionary *before) {
        NSArray *keywords = requested.count ? requested : (before[@"keywords"] ?: @[]);
        if (!keywords.count) {
            return @{@"status": @"ok", @"handle": params[@"handle"], @"note": @"the clip has no keywords",
                     @"before": before, @"after": before};
        }
        BOOL ranged = SKO_isNumber(params[@"startSeconds"]) || SKO_isNumber(params[@"endSeconds"]);
        CMTimeRange range;
        NSDictionary *echo = nil;
        NSString *error = nil;
        if (!SKO_range(item, params, &range, &echo, &error)) return @{@"error": error};
        if (dryRun) return @{@"status": @"dry_run", @"handle": params[@"handle"], @"keywords": keywords,
                             @"range": echo, @"before": before};
        NSError *err = nil;
        BOOL ok;
        if (ranged) {
            SEL sel = NSSelectorFromString(@"actionRemoveKeywordsWithNames:forRange:animationHint:error:");
            if (![item respondsToSelector:sel]) return @{@"error": @"This Final Cut Pro has no actionRemoveKeywordsWithNames:forRange:"};
            ok = ((BOOL (*)(id, SEL, id, CMTimeRange, id, NSError **))objc_msgSend)(
                item, sel, [NSSet setWithArray:keywords], range, nil, &err);
        } else {
            SEL sel = NSSelectorFromString(@"actionRemoveKeywordsWithNames:error:");
            if (![item respondsToSelector:sel]) return @{@"error": @"This Final Cut Pro has no actionRemoveKeywordsWithNames:error:"};
            ok = ((BOOL (*)(id, SEL, id, NSError **))objc_msgSend)(item, sel, [NSSet setWithArray:keywords], &err);
        }
        if (!ok) return @{@"error": [NSString stringWithFormat:@"Final Cut Pro did not remove the keywords%@", SKO_errorText(err)]};
        NSMutableDictionary *out = [SKO_result(item, params, before, echo) mutableCopy];
        out[@"removed"] = keywords;
        return out;
    });
}

#pragma mark - browser.setRating

NSDictionary *SpliceKit_handleBrowserSetRating(NSDictionary *params) {
    NSString *rating = [params[@"rating"] isKindOfClass:[NSString class]] ? [params[@"rating"] lowercaseString] : @"";
    NSDictionary *categories = @{@"favorite": @"favorite", @"reject": @"reject", @"none": @"unfavorite",
                                 @"unrated": @"unfavorite"};
    NSString *category = categories[rating];
    if (!category) return @{@"error": @"rating must be favorite, reject or none"};
    BOOL dryRun = [params[@"dryRun"] boolValue];
    return SKO_run(params, ^NSDictionary *(id item, NSDictionary *before) {
        CMTimeRange range;
        NSDictionary *echo = nil;
        NSString *error = nil;
        if (!SKO_range(item, params, &range, &echo, &error)) return @{@"error": error};
        if (dryRun) return @{@"status": @"dry_run", @"handle": params[@"handle"], @"rating": rating,
                             @"range": echo, @"before": before};
        SEL sel = NSSelectorFromString(@"actionAddFavoriteWithRange:markerCategory:animationHint:error:");
        if (![item respondsToSelector:sel]) return @{@"error": @"This Final Cut Pro has no actionAddFavoriteWithRange:markerCategory:"};
        NSError *err = nil;
        BOOL ok = ((BOOL (*)(id, SEL, CMTimeRange, id, id, NSError **))objc_msgSend)(
            item, sel, range, category, nil, &err);
        if (!ok) return @{@"error": [NSString stringWithFormat:@"Final Cut Pro did not change the rating%@", SKO_errorText(err)]};
        return SKO_result(item, params, before, echo);
    });
}

#pragma mark - browser.setNotes

NSDictionary *SpliceKit_handleBrowserSetNotes(NSDictionary *params) {
    id raw = params[@"notes"];
    if (raw && ![raw isKindOfClass:[NSString class]] && ![raw isKindOfClass:[NSNull class]]) {
        return @{@"error": @"notes must be text (an empty string clears them)"};
    }
    NSString *notes = [raw isKindOfClass:[NSString class]] ? raw : @"";
    BOOL dryRun = [params[@"dryRun"] boolValue];
    return SKO_run(params, ^NSDictionary *(id item, NSDictionary *before) {
        if (dryRun) return @{@"status": @"dry_run", @"handle": params[@"handle"], @"notes": notes, @"before": before};
        SEL beginSel = NSSelectorFromString(@"actionBeginSetMetadataValue");
        SEL setSel = NSSelectorFromString(@"mdSetValue:forKey:");
        SEL endSel = NSSelectorFromString(@"actionEndSetMetadataValueWithError:");
        if (![item respondsToSelector:beginSel] || ![item respondsToSelector:setSel] || ![item respondsToSelector:endSel]) {
            return @{@"error": @"This Final Cut Pro's browser clip cannot set metadata (mdSetValue:forKey:)"};
        }
        NSError *err = nil;
        ((void (*)(id, SEL))objc_msgSend)(item, beginSel);
        @try {
            ((void (*)(id, SEL, id, id))objc_msgSend)(item, setSel, notes, @"notes");
        } @finally {
            ((BOOL (*)(id, SEL, NSError **))objc_msgSend)(item, endSel, &err);
        }
        if (err) return @{@"error": [NSString stringWithFormat:@"Final Cut Pro did not save the notes%@", SKO_errorText(err)]};
        return SKO_result(item, params, before, nil);
    });
}
