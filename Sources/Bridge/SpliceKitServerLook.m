//
//  SpliceKitServerLook.m
//  SpliceKit - A clip's look and the project's format, by handle, each change one undo step:
//
//    color.setWheels         Color Wheels (adds the effect when the clip has none)
//    color.setCurves         Color Curves (the same)
//    color.applyLUT          Custom LUT (the same), with a LUT file from disk
//    clip.setSpatialConform  Spatial Conform: Fit / Fill / None
//    project.getFormat       the open project's video format
//    project.setFormat       resolution (and frame rate while the project is empty)
//
//  The color effects are FCP's own FxPlug filters (PAECorrectorEffect, PAEColorCurvesEffect,
//  PAELUTEffect). Their settings are FxPlug parameters on the FFFxPlugEffect: plain numbers
//  live in CHChannels (-chChannelWithID:), the wheels and curves are custom parameters whose
//  value is a data object (PAEColorWheelChannelData, PAEColorCurveChannelData).
//
//  Adding the effect and setting it share one bracket on the clip's effect stack
//  (actionBegin:animationHint:deferUpdates: / actionEnd:save:error:), so one undo removes both.
//

#import "SpliceKitServerInternal.h"

#pragma mark - Effect IDs and parameter IDs

static NSString * const kSKLColorWheelsID = @"FxPlug:52A68C6D-B49C-41AA-B3EA-03945D0C8EB4_wrapper";
static NSString * const kSKLColorCurvesID = @"FxPlug:920273EF-948C-4556-8EB8-8EFEF7A34111_wrapper";
static NSString * const kSKLCustomLUTID   = @"FxPlug:14B39AEF-607D-42DF-98DD-DB3DD345E925";

// PAECorrectorEffect (Color Wheels): custom PAEColorWheelChannelData per wheel, and three
// sliders (temperature in Kelvin, tint, hue as an angle in radians).
static const unsigned kSKLWheelMaster = 1, kSKLWheelShadows = 2, kSKLWheelMidtones = 3, kSKLWheelHighlights = 4;
static const unsigned kSKLWheelTemperature = 8890, kSKLWheelTint = 8891, kSKLWheelHue = 8892;

// PAELUTEffect: the LUT reference ("md5:name"), input and output conversion menus.
static const unsigned kSKLLUTReference = 3, kSKLLUTInput = 101, kSKLLUTOutput = 102;

#pragma mark - Small helpers

static id SKL_send(id target, NSString *selector) {
    SEL sel = NSSelectorFromString(selector);
    if (!target || ![target respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(target, sel);
}

static BOOL SKL_isKind(id obj, const char *className) {
    Class cls = objc_getClass(className);
    return obj && cls && [obj isKindOfClass:cls];
}

static CMTime SKL_indefinite(void) {
    CMTime t = {0, 0, 17, 0};   // kCMTimeIndefinite: the channel's constant value
    return t;
}

static CMTime SKL_zero(void) {
    return SpliceKit_timeFromSeconds(0, 600);
}

static NSInteger SKL_keyframeCount(id channel) {
    SEL sel = NSSelectorFromString(@"keyframeCount");
    if (![channel respondsToSelector:sel]) return 0;
    @try { return ((NSInteger (*)(id, SEL))objc_msgSend)(channel, sel); } @catch (__unused NSException *e) {}
    return 0;
}

static void SKL_operation(id channel, dispatch_block_t block) {
    SEL beginSel = NSSelectorFromString(@"operationBegin"), endSel = NSSelectorFromString(@"operationEnd");
    if ([channel respondsToSelector:beginSel]) ((void (*)(id, SEL))objc_msgSend)(channel, beginSel);
    @try {
        block();
    } @finally {
        if ([channel respondsToSelector:endSel]) ((void (*)(id, SEL))objc_msgSend)(channel, endSel);
    }
}

static double SKL_number(id value, double fallback) {
    return [value isKindOfClass:[NSNumber class]] ? [value doubleValue] : fallback;
}

static BOOL SKL_isNumber(id value) {
    return [value isKindOfClass:[NSNumber class]] && ![value isKindOfClass:objc_getClass("__NSCFBoolean")];
}

static id SKL_round(double v) {
    return @(round(v * 10000.0) / 10000.0);
}

#pragma mark - Clip and effect stack

// A timeline clip by handle (from get_timeline_clips), in the open project.
static id SKL_timelineClip(NSString *handle, NSString **error) {
    if (![handle isKindOfClass:[NSString class]] || handle.length == 0) {
        *error = @"handle is required (a clip's handle from get_timeline_clips())";
        return nil;
    }
    id timeline = SpliceKit_getActiveTimelineModule();
    id sequence = SKL_send(timeline, @"sequence");
    id primary = SKL_send(sequence, @"primaryObject");
    if (!primary) {
        *error = @"No project is open: open_project() first";
        return nil;
    }
    NSString *reason = nil;
    id clip = SpliceKit_handleResolveTimelineClip(handle, primary, NULL, &reason);
    if (!clip) {
        *error = [NSString stringWithFormat:@"%@: %@. Re-read handles with get_timeline_clips().", handle,
                  reason ?: @"not a clip in the open project"];
        return nil;
    }
    NSString *cls = NSStringFromClass([clip class]) ?: @"";
    if ([cls containsString:@"Transition"]) {
        *error = [NSString stringWithFormat:@"%@ is a transition, not a clip", handle];
        return nil;
    }
    return clip;
}

// The effect stack FCP's Video inspector shows for the clip: -videoEffects (a synced or
// compound clip answers its own), else -effectStack, else its first inner clip's.
static id SKL_videoEffectStack(id clip) {
    id stack = SKL_send(clip, @"videoEffects");
    if (!stack) stack = SKL_send(clip, @"effectStack");
    if (!stack && SKL_isKind(clip, "FFAnchoredCollection")) {
        id items = SKL_send(clip, @"containedItems");
        id first = [items isKindOfClass:[NSArray class]] ? [(NSArray *)items firstObject] : nil;
        stack = SKL_send(first, @"effectStack");
    }
    return stack;
}

static NSArray *SKL_userEffects(id stack) {
    NSMutableArray *out = [NSMutableArray array];
    SEL countSel = NSSelectorFromString(@"effectCount"), atSel = NSSelectorFromString(@"effectAtIndex:");
    if (![stack respondsToSelector:countSel] || ![stack respondsToSelector:atSel]) return out;
    NSUInteger count = ((NSUInteger (*)(id, SEL))objc_msgSend)(stack, countSel);
    for (NSUInteger i = 0; i < count; i++) {
        id effect = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(stack, atSel, i);
        if (effect) [out addObject:effect];
    }
    return out;
}

static id SKL_findEffect(id stack, NSString *effectID) {
    for (id effect in SKL_userEffects(stack)) {
        id eid = SKL_send(effect, @"effectID");
        if ([eid isKindOfClass:[NSString class]] && [eid isEqualToString:effectID]) return effect;
    }
    return nil;
}

// The clip's effect, added when it has none. Call inside the stack's action bracket.
static id SKL_ensureEffect(id stack, NSString *effectID, BOOL *added, NSString **error) {
    id effect = SKL_findEffect(stack, effectID);
    if (effect) return effect;
    SEL addSel = NSSelectorFromString(@"operationAddEffectID:ranges:error:");
    if (![stack respondsToSelector:addSel]) {
        *error = @"This Final Cut Pro has no -[FFEffectStack operationAddEffectID:ranges:error:]";
        return nil;
    }
    NSError *err = nil;
    BOOL ok = ((BOOL (*)(id, SEL, id, id, NSError **))objc_msgSend)(stack, addSel, effectID, nil, &err);
    effect = SKL_findEffect(stack, effectID);
    if (!ok || !effect) {
        *error = [NSString stringWithFormat:@"Final Cut Pro did not add the effect %@%@", effectID,
                  err ? [NSString stringWithFormat:@": %@", err.localizedDescription] : @""];
        return nil;
    }
    if (added) *added = YES;
    return effect;
}

// A new effect that belongs to no clip (+[FFEffect newEffectWithID:]), for reading its
// parameters' menus without changing anything. nil when Final Cut Pro cannot make one.
static id SKL_detachedEffect(NSString *effectID) {
    Class cls = NSClassFromString(@"FFEffect");
    SEL sel = NSSelectorFromString(@"newEffectWithID:");
    if (![cls respondsToSelector:sel]) return nil;
    // A "new" method returns an owned reference: take it over rather than retain it again.
    return (__bridge_transfer id)((void *(*)(id, SEL, id))objc_msgSend)(cls, sel, effectID);
}

static void SKL_actionBegin(id stack, NSString *name) {
    ((void (*)(id, SEL, id, id, BOOL))objc_msgSend)(
        stack, NSSelectorFromString(@"actionBegin:animationHint:deferUpdates:"), name, nil, YES);
}

static void SKL_actionEnd(id stack, NSString *name) {
    NSError *err = nil;
    ((BOOL (*)(id, SEL, id, BOOL, NSError **))objc_msgSend)(
        stack, NSSelectorFromString(@"actionEnd:save:error:"), name, YES, &err);
    if (err) SpliceKit_log(@"[Look] actionEnd \"%@\": %@", name, err.localizedDescription);
}

// Resolves the clip and its stack, then runs `body` on the main thread inside one action.
// `body` returns the result dictionary; any error it returns still closes the action.
typedef NSDictionary *(^SKLBody)(id clip, id stack);

static NSDictionary *SKL_runOnClip(NSDictionary *params, NSString *actionName, BOOL dryRun, SKLBody check, SKLBody body) {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            NSString *error = nil;
            id clip = SKL_timelineClip(params[@"handle"], &error);
            if (!clip) { result = @{@"error": error}; return; }
            // An audio-only clip (a collection of audio) still answers -videoEffects.
            SEL hasVideoSel = NSSelectorFromString(@"hasVideo");
            if ([clip respondsToSelector:hasVideoSel] && !((BOOL (*)(id, SEL))objc_msgSend)(clip, hasVideoSel)) {
                BOOL gap = [NSStringFromClass([clip class]) containsString:@"Gap"];
                result = @{@"error": [NSString stringWithFormat:@"%@ (%@) is %@: it has no picture for %@",
                                      params[@"handle"], SpliceKit_displayNameForItem(clip) ?: @"",
                                      gap ? @"a gap" : @"audio only", actionName]};
                return;
            }
            id stack = SKL_videoEffectStack(clip);
            if (!stack) {
                result = @{@"error": [NSString stringWithFormat:@"%@ (%@) has no video effects: it is not a video clip",
                                      params[@"handle"], NSStringFromClass([clip class])]};
                return;
            }
            if (check) {
                NSDictionary *checked = check(clip, stack);
                if (checked[@"error"] || dryRun) { result = checked; return; }
            }
            SKL_actionBegin(stack, actionName);
            @try {
                result = body(clip, stack);
            } @finally {
                SKL_actionEnd(stack, actionName);
            }
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": [NSString stringWithFormat:@"%@ failed", actionName]};
}

#pragma mark - FxPlug parameters

// The FxPlug effect that holds the parameters. A color effect added from the browser is an
// FFInnerOuterCorrectionBaseEffect (the "..._wrapper" ID, with an optional mask) whose
// parameters live on its -innerCorrection, a plain FFFxPlugEffect.
static id SKL_paramEffect(id effect) {
    SEL inner = NSSelectorFromString(@"innerCorrection");
    if (effect && ![effect respondsToSelector:NSSelectorFromString(@"chChannelWithID:")] && [effect respondsToSelector:inner]) {
        id fx = ((id (*)(id, SEL))objc_msgSend)(effect, inner);
        if (fx) return fx;
    }
    return effect;
}

static id SKL_channel(id effect, unsigned paramID) {
    effect = SKL_paramEffect(effect);
    SEL sel = NSSelectorFromString(@"chChannelWithID:");
    if (![effect respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL, unsigned))objc_msgSend)(effect, sel, paramID);
}

static id SKL_unarchiveIfData(id value) {
    if (![value isKindOfClass:[NSData class]]) return value;
    NSError *err = nil;
    NSKeyedUnarchiver *u = [[NSKeyedUnarchiver alloc] initForReadingFromData:value error:&err];
    if (!u) return value;
    u.requiresSecureCoding = NO;
    id decoded = [u decodeObjectForKey:NSKeyedArchiveRootObjectKey];
    [u finishDecoding];
    return decoded ?: value;
}

static id SKL_customValue(id effect, unsigned paramID) {
    effect = SKL_paramEffect(effect);
    SEL sel = NSSelectorFromString(@"getCustomParameterValue:fromParm:");
    if (![effect respondsToSelector:sel]) return nil;
    __autoreleasing id value = nil;
    BOOL ok = ((BOOL (*)(id, SEL, id __autoreleasing *, unsigned))objc_msgSend)(effect, sel, &value, paramID);
    return ok ? SKL_unarchiveIfData(value) : nil;
}

static BOOL SKL_setCustomValue(id effect, unsigned paramID, id value) {
    effect = SKL_paramEffect(effect);
    SEL sel = NSSelectorFromString(@"setCustomParameterValue:toParm:");
    if (![effect respondsToSelector:sel]) return NO;
    __block BOOL ok = NO;
    id channel = SKL_channel(effect, paramID);
    SKL_operation(channel, ^{
        ok = ((BOOL (*)(id, SEL, id, unsigned))objc_msgSend)(effect, sel, value, paramID);
    });
    return ok;
}

static double SKL_channelDouble(id channel) {
    return SpliceKit_channelValue(channel);
}

static void SKL_setChannelDouble(id channel, double v) {
    SKL_operation(channel, ^{
        SpliceKit_setChannelValueAtTimeWithOptions(channel, v, SKL_indefinite(), 0);
    });
}

static NSArray<NSString *> *SKL_menuOptions(id channel) {
    NSMutableArray *out = [NSMutableArray array];
    SEL countSel = NSSelectorFromString(@"stringCount"), atSel = NSSelectorFromString(@"stringAtIndex:");
    if (![channel respondsToSelector:countSel] || ![channel respondsToSelector:atSel]) return out;
    NSUInteger count = ((NSUInteger (*)(id, SEL))objc_msgSend)(channel, countSel);
    for (NSUInteger i = 0; i < count; i++) {
        id s = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(channel, atSel, i);
        [out addObject:[s isKindOfClass:[NSString class]] ? s : @""];
    }
    return out;
}

static NSString *SKL_menuValue(id channel) {
    id s = SKL_send(channel, @"stringValue");
    return [s isKindOfClass:[NSString class]] ? s : @"";
}

// Option index for a menu, by its text (case-insensitive, a leading match accepted) or index.
static NSInteger SKL_menuIndex(id channel, id want) {
    NSArray<NSString *> *options = SKL_menuOptions(channel);
    if (SKL_isNumber(want)) {
        NSInteger i = [want integerValue];
        return (i >= 0 && i < (NSInteger)options.count) ? i : -1;
    }
    if (![want isKindOfClass:[NSString class]]) return -1;
    for (NSUInteger i = 0; i < options.count; i++) {
        if ([options[i] caseInsensitiveCompare:want] == NSOrderedSame) return (NSInteger)i;
    }
    for (NSUInteger i = 0; i < options.count; i++) {
        if ([[options[i] lowercaseString] hasPrefix:[want lowercaseString]]) return (NSInteger)i;
    }
    return -1;
}

static void SKL_setMenuIndex(id channel, NSInteger index) {
    SEL mapSel = NSSelectorFromString(@"intValueForIndex:");
    int value = [channel respondsToSelector:mapSel]
        ? ((int (*)(id, SEL, int))objc_msgSend)(channel, mapSel, (int)index) : (int)index;
    SKL_operation(channel, ^{
        ((void (*)(id, SEL, int, CMTime, unsigned int))objc_msgSend)(
            channel, NSSelectorFromString(@"setCurveIntValue:atTime:options:"), value, SKL_zero(), 0);
    });
}

#pragma mark - color.setWheels

static double SKL_wheelGet(id data, NSString *key) {
    SEL sel = NSSelectorFromString(key);
    if (![data respondsToSelector:sel]) return 0;
    return ((double (*)(id, SEL))objc_msgSend)(data, sel);
}

// A wheel in the tool's units: hue in degrees (the puck's direction), amount 0-1 (how far
// the puck is from the centre), saturation and brightness -1..1 with 0 unchanged, and the
// raw PAEColorWheelChannelData fields.
static NSDictionary *SKL_describeWheel(id data) {
    if (!data) return @{@"error": @"no value"};
    double radius = SKL_wheelGet(data, @"radius"), theta = SKL_wheelGet(data, @"theta");
    double sat = SKL_wheelGet(data, @"saturation"), light = SKL_wheelGet(data, @"light");
    double hue = fmod(theta * 180.0 / M_PI, 360.0);
    if (hue < 0) hue += 360.0;
    return @{
        @"hue": SKL_round(hue),
        @"amount": SKL_round(radius),
        @"saturation": SKL_round((sat - 0.5) * 2.0),
        @"brightness": SKL_round((light - 0.5) * 2.0),
        @"raw": @{@"radius": SKL_round(radius), @"theta": SKL_round(theta),
                  @"saturation": SKL_round(sat), @"light": SKL_round(light)},
    };
}

static NSArray<NSArray *> *SKL_wheelTable(void) {
    return @[@[@"master", @(kSKLWheelMaster)], @[@"shadows", @(kSKLWheelShadows)],
             @[@"midtones", @(kSKLWheelMidtones)], @[@"highlights", @(kSKLWheelHighlights)]];
}

static NSDictionary *SKL_describeWheelsEffect(id effect) {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    for (NSArray *row in SKL_wheelTable()) {
        out[row[0]] = SKL_describeWheel(SKL_customValue(effect, [row[1] unsignedIntValue]));
    }
    id temp = SKL_channel(effect, kSKLWheelTemperature);
    id tint = SKL_channel(effect, kSKLWheelTint);
    id hue = SKL_channel(effect, kSKLWheelHue);
    if (temp) out[@"temperature"] = SKL_round(SKL_channelDouble(temp));
    if (tint) out[@"tint"] = SKL_round(SKL_channelDouble(tint));
    if (hue) out[@"hue"] = SKL_round(SKL_channelDouble(hue) * 180.0 / M_PI);
    return out;
}

// Checks one wheel's request. Returns nil (and *error) when a value is out of range.
static NSDictionary *SKL_checkWheelRequest(NSString *name, id request, NSString **error) {
    if (!request || [request isKindOfClass:[NSNull class]]) return @{};
    if (![request isKindOfClass:[NSDictionary class]]) {
        *error = [NSString stringWithFormat:@"%@ must be an object like {\"hue\": 200, \"amount\": 0.2, "
                  "\"saturation\": 0.1, \"brightness\": -0.05}", name];
        return nil;
    }
    NSSet *known = [NSSet setWithArray:@[@"hue", @"amount", @"saturation", @"brightness"]];
    for (NSString *key in (NSDictionary *)request) {
        if (![known containsObject:key]) {
            *error = [NSString stringWithFormat:@"%@: unknown key '%@' (use hue, amount, saturation, brightness)", name, key];
            return nil;
        }
        if (!SKL_isNumber(request[key])) {
            *error = [NSString stringWithFormat:@"%@.%@ must be a number", name, key];
            return nil;
        }
    }
    double amount = SKL_number(request[@"amount"], 0);
    if (request[@"amount"] && (amount < 0 || amount > 1)) {
        *error = [NSString stringWithFormat:@"%@.amount must be 0-1 (how far the puck is from the centre)", name];
        return nil;
    }
    for (NSString *key in @[@"saturation", @"brightness"]) {
        double v = SKL_number(request[key], 0);
        if (request[key] && (v < -1 || v > 1)) {
            *error = [NSString stringWithFormat:@"%@.%@ must be -1..1 (0 leaves it unchanged)", name, key];
            return nil;
        }
    }
    return request;
}

NSDictionary *SpliceKit_handleColorSetWheels(NSDictionary *params) {
    // Check every value before anything changes.
    NSMutableDictionary *requests = [NSMutableDictionary dictionary];
    NSString *error = nil;
    for (NSArray *row in SKL_wheelTable()) {
        NSDictionary *r = SKL_checkWheelRequest(row[0], params[row[0]], &error);
        if (!r) return @{@"error": error};
        if (r.count) requests[row[0]] = r;
    }
    id saturation = params[@"saturation"];
    if (saturation && ![saturation isKindOfClass:[NSNull class]]) {
        if (!SKL_isNumber(saturation) || [saturation doubleValue] < -1 || [saturation doubleValue] > 1) {
            return @{@"error": @"saturation must be -1..1 (the Master wheel's saturation; 0 leaves it unchanged)"};
        }
        if (requests[@"master"][@"saturation"]) {
            return @{@"error": @"pass saturation or master.saturation, not both"};
        }
        NSMutableDictionary *m = [requests[@"master"] ?: @{} mutableCopy];
        m[@"saturation"] = saturation;
        requests[@"master"] = m;
    }
    NSMutableDictionary *sliders = [NSMutableDictionary dictionary];
    NSDictionary *ranges = @{@"temperature": @[@2500, @10000], @"tint": @[@-50, @50], @"hue": @[@0, @360]};
    for (NSString *key in ranges) {
        id v = params[key];
        if (!v || [v isKindOfClass:[NSNull class]]) continue;
        double lo = [ranges[key][0] doubleValue], hi = [ranges[key][1] doubleValue];
        if (!SKL_isNumber(v) || [v doubleValue] < lo || [v doubleValue] > hi) {
            return @{@"error": [NSString stringWithFormat:@"%@ must be a number %g..%g", key, lo, hi]};
        }
        sliders[key] = v;
    }
    BOOL dryRun = [params[@"dryRun"] boolValue];
    if (!requests.count && !sliders.count && !dryRun) {
        return @{@"error": @"nothing to set: pass master / shadows / midtones / highlights, temperature, tint, hue or saturation"};
    }

    Class dataClass = objc_getClass("PAEColorWheelChannelData");
    NSMutableDictionary *before = [NSMutableDictionary dictionary];

    SKLBody check = ^NSDictionary *(__unused id clip, id stack) {
        id effect = SKL_findEffect(stack, kSKLColorWheelsID);
        if (effect) {
            [before addEntriesFromDictionary:SKL_describeWheelsEffect(effect)];
            for (NSString *key in sliders) {
                unsigned pid = [key isEqualToString:@"temperature"] ? kSKLWheelTemperature
                    : [key isEqualToString:@"tint"] ? kSKLWheelTint : kSKLWheelHue;
                if (SKL_keyframeCount(SKL_channel(effect, pid)) > 0) {
                    return @{@"error": [NSString stringWithFormat:@"%@ is keyframed on this clip's Color Wheels; "
                                        "setting one value would erase its animation", key]};
                }
            }
            for (NSString *wheel in requests) {
                for (NSArray *row in SKL_wheelTable()) {
                    if (![row[0] isEqualToString:wheel]) continue;
                    if (SKL_keyframeCount(SKL_channel(effect, [row[1] unsignedIntValue])) > 0) {
                        return @{@"error": [NSString stringWithFormat:@"the %@ wheel is keyframed on this clip; "
                                            "setting one value would erase its animation", wheel]};
                    }
                }
            }
        }
        return @{@"status": @"dry_run", @"handle": params[@"handle"], @"effectPresent": @(effect != nil),
                 @"before": before.count ? before : [NSNull null], @"requested": @{@"wheels": requests, @"sliders": sliders}};
    };

    return SKL_runOnClip(params, @"Color Wheels", dryRun, check, ^NSDictionary *(__unused id clip, id stack) {
        if (!dataClass) return @{@"error": @"PAEColorWheelChannelData is not loaded in this Final Cut Pro"};
        BOOL added = NO;
        NSString *err = nil;
        id effect = SKL_ensureEffect(stack, kSKLColorWheelsID, &added, &err);
        if (!effect) return @{@"error": err};

        NSMutableArray *notSet = [NSMutableArray array];
        for (NSArray *row in SKL_wheelTable()) {
            NSDictionary *req = requests[row[0]];
            if (!req) continue;
            unsigned pid = [row[1] unsignedIntValue];
            id current = SKL_customValue(effect, pid);
            if (current && ![current isKindOfClass:dataClass]) {
                [notSet addObject:[NSString stringWithFormat:@"%@: parameter %u holds a %@, not wheel data",
                                   row[0], pid, NSStringFromClass([current class])]];
                continue;
            }
            double radius = current ? SKL_wheelGet(current, @"radius") : 0;
            double theta = current ? SKL_wheelGet(current, @"theta") : 0;
            double sat = current ? SKL_wheelGet(current, @"saturation") : 0.5;
            double light = current ? SKL_wheelGet(current, @"light") : 0.5;
            if (req[@"hue"]) theta = fmod([req[@"hue"] doubleValue], 360.0) * M_PI / 180.0;
            if (theta < 0) theta += 2 * M_PI;
            if (req[@"amount"]) radius = [req[@"amount"] doubleValue];
            if (req[@"saturation"]) sat = 0.5 + [req[@"saturation"] doubleValue] / 2.0;
            if (req[@"brightness"]) light = 0.5 + [req[@"brightness"] doubleValue] / 2.0;
            id value = ((id (*)(id, SEL, double, double, double, double))objc_msgSend)(
                (id)dataClass, NSSelectorFromString(@"channelDataWithRadius:theta:saturation:light:"),
                radius, theta, sat, light);
            if (!SKL_setCustomValue(effect, pid, value)) {
                [notSet addObject:[NSString stringWithFormat:@"%@: Final Cut Pro refused the value", row[0]]];
            }
        }
        for (NSString *key in sliders) {
            unsigned pid = [key isEqualToString:@"temperature"] ? kSKLWheelTemperature
                : [key isEqualToString:@"tint"] ? kSKLWheelTint : kSKLWheelHue;
            id channel = SKL_channel(effect, pid);
            if (!channel) { [notSet addObject:[NSString stringWithFormat:@"%@: no such parameter", key]]; continue; }
            double v = [sliders[key] doubleValue];
            if ([key isEqualToString:@"hue"]) v = v * M_PI / 180.0;
            SKL_setChannelDouble(channel, v);
        }
        NSMutableDictionary *out = [@{@"status": notSet.count ? @"partial" : @"ok",
                                      @"handle": params[@"handle"],
                                      @"effectAdded": @(added),
                                      @"undoName": @"Color Wheels",
                                      @"after": SKL_describeWheelsEffect(effect)} mutableCopy];
        if (before.count) out[@"before"] = before;
        if (notSet.count) out[@"notSet"] = notSet;
        return out;
    });
}

#pragma mark - color.setCurves

// Stands in for PAEColorCurveChannelData in a keyed archive: reads its keys from FCP's own
// encoding, and writes the same keys so that FCP's -initWithCoder: builds a real curve.
@interface SpliceKitCurveArchive : NSObject <NSCoding>
@property (nonatomic) double red, green, blue, defaultRed, defaultGreen, defaultBlue, offset;
@property (nonatomic) BOOL hasOffset;
@property (nonatomic, copy) NSArray *points;   // NSValue points, x and y 0-1
@end

@implementation SpliceKitCurveArchive
- (instancetype)initWithCoder:(NSCoder *)coder {
    if ((self = [super init])) {
        _red = [coder decodeDoubleForKey:@"red"];
        _green = [coder decodeDoubleForKey:@"green"];
        _blue = [coder decodeDoubleForKey:@"blue"];
        _defaultRed = [coder decodeDoubleForKey:@"defaultRed"];
        _defaultGreen = [coder decodeDoubleForKey:@"defaultGreen"];
        _defaultBlue = [coder decodeDoubleForKey:@"defaultBlue"];
        _hasOffset = [coder containsValueForKey:@"offset"];
        if (_hasOffset) _offset = [coder decodeDoubleForKey:@"offset"];
        id points = [coder decodeObjectForKey:@"points"];
        _points = [points isKindOfClass:[NSArray class]] ? points : @[];
    }
    return self;
}
- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeDouble:_red forKey:@"red"];
    [coder encodeDouble:_green forKey:@"green"];
    [coder encodeDouble:_blue forKey:@"blue"];
    [coder encodeDouble:_defaultRed forKey:@"defaultRed"];
    [coder encodeDouble:_defaultGreen forKey:@"defaultGreen"];
    [coder encodeDouble:_defaultBlue forKey:@"defaultBlue"];
    if (_hasOffset) [coder encodeDouble:_offset forKey:@"offset"];
    [coder encodeObject:_points ?: @[] forKey:@"points"];
}
@end

static NSArray<NSString *> *SKL_curveClassNames(void) {
    return @[@"PAEColorCurveChannelData", @"PAEOffsetColorCurveChannelData"];
}

static SpliceKitCurveArchive *SKL_readCurve(id value) {
    if (!value) return nil;
    NSError *err = nil;
    NSData *data = [NSKeyedArchiver archivedDataWithRootObject:value requiringSecureCoding:NO error:&err];
    if (!data) return nil;
    NSKeyedUnarchiver *u = [[NSKeyedUnarchiver alloc] initForReadingFromData:data error:&err];
    if (!u) return nil;
    u.requiresSecureCoding = NO;
    for (NSString *name in SKL_curveClassNames()) [u setClass:[SpliceKitCurveArchive class] forClassName:name];
    NSString *runtimeName = NSStringFromClass([value class]);
    if (runtimeName) [u setClass:[SpliceKitCurveArchive class] forClassName:runtimeName];
    id decoded = nil;
    @try { decoded = [u decodeObjectForKey:NSKeyedArchiveRootObjectKey]; } @catch (__unused NSException *e) {}
    [u finishDecoding];
    return [decoded isKindOfClass:[SpliceKitCurveArchive class]] ? decoded : nil;
}

static id SKL_buildCurve(SpliceKitCurveArchive *proxy, NSString *className) {
    NSKeyedArchiver *a = [[NSKeyedArchiver alloc] initRequiringSecureCoding:NO];
    [a setClassName:className forClass:[SpliceKitCurveArchive class]];
    [a encodeObject:proxy forKey:NSKeyedArchiveRootObjectKey];
    [a finishEncoding];
    NSError *err = nil;
    NSKeyedUnarchiver *u = [[NSKeyedUnarchiver alloc] initForReadingFromData:a.encodedData error:&err];
    if (!u) return nil;
    u.requiresSecureCoding = NO;
    id real = nil;
    @try { real = [u decodeObjectForKey:NSKeyedArchiveRootObjectKey]; } @catch (__unused NSException *e) {}
    [u finishDecoding];
    Class cls = NSClassFromString(className);
    return (cls && [real isKindOfClass:cls]) ? real : nil;
}

static NSArray *SKL_pointsJSON(NSArray *points) {
    NSMutableArray *out = [NSMutableArray array];
    for (id v in points) {
        if (![v isKindOfClass:[NSValue class]]) continue;
        NSPoint p = [v pointValue];
        [out addObject:@[SKL_round(p.x), SKL_round(p.y)]];
    }
    return out;
}

// Which curve a Color Curves parameter is, from its display colour: (1,1,1) luma,
// (1,0,0) red, (0,1,0) green, (0,0,1) blue.
static NSString *SKL_curveName(SpliceKitCurveArchive *c) {
    if (!c) return nil;
    BOOL r = c.red > 0.5, g = c.green > 0.5, b = c.blue > 0.5;
    if (r && g && b) return @"luma";
    if (r && !g && !b) return @"red";
    if (!r && g && !b) return @"green";
    if (!r && !g && b) return @"blue";
    return nil;
}

// The Color Curves effect's curves: {name: {paramID, value, archive}}.
static NSDictionary *SKL_curveParams(id effect) {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    NSDictionary *fallback = @{@1: @"red", @2: @"green", @3: @"blue", @4: @"luma"};
    for (unsigned pid = 1; pid <= 4; pid++) {
        id value = SKL_customValue(effect, pid);
        SpliceKitCurveArchive *archive = SKL_readCurve(value);
        if (!archive) continue;
        NSString *name = SKL_curveName(archive) ?: fallback[@(pid)];
        if (out[name]) name = fallback[@(pid)];
        out[name] = @{@"paramID": @(pid), @"value": value, @"archive": archive};
    }
    return out;
}

static NSDictionary *SKL_describeCurves(id effect) {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    NSDictionary *curves = SKL_curveParams(effect);
    for (NSString *name in curves) {
        out[name] = SKL_pointsJSON([(SpliceKitCurveArchive *)curves[name][@"archive"] points]);
    }
    return out;
}

// [[x, y], ...] with x and y 0-1 and x strictly increasing; (0,0) and (1,1) are added when
// no point sits at x = 0 or x = 1.
static NSArray *SKL_checkCurvePoints(NSString *name, id raw, NSString **error) {
    if (![raw isKindOfClass:[NSArray class]] || [(NSArray *)raw count] == 0) {
        *error = [NSString stringWithFormat:@"%@ must be a list of [x, y] points, e.g. [[0, 0], [0.25, 0.2], [0.75, 0.8], [1, 1]]", name];
        return nil;
    }
    NSMutableArray *pts = [NSMutableArray array];
    double lastX = -1;
    for (id p in (NSArray *)raw) {
        if (![p isKindOfClass:[NSArray class]] || [(NSArray *)p count] != 2 ||
            !SKL_isNumber(((NSArray *)p)[0]) || !SKL_isNumber(((NSArray *)p)[1])) {
            *error = [NSString stringWithFormat:@"%@: every point must be [x, y] with two numbers", name];
            return nil;
        }
        double x = [((NSArray *)p)[0] doubleValue], y = [((NSArray *)p)[1] doubleValue];
        if (x < 0 || x > 1 || y < 0 || y > 1) {
            *error = [NSString stringWithFormat:@"%@: x and y must be 0-1 (got [%g, %g])", name, x, y];
            return nil;
        }
        if (x <= lastX) {
            *error = [NSString stringWithFormat:@"%@: x must increase from point to point (%g after %g)", name, x, lastX];
            return nil;
        }
        lastX = x;
        [pts addObject:[NSValue valueWithPoint:NSMakePoint(x, y)]];
    }
    if ([pts.firstObject pointValue].x > 1e-9) [pts insertObject:[NSValue valueWithPoint:NSMakePoint(0, 0)] atIndex:0];
    if ([pts.lastObject pointValue].x < 1 - 1e-9) [pts addObject:[NSValue valueWithPoint:NSMakePoint(1, 1)]];
    return pts;
}

NSDictionary *SpliceKit_handleColorSetCurves(NSDictionary *params) {
    NSMutableDictionary *requests = [NSMutableDictionary dictionary];
    for (NSString *name in @[@"luma", @"red", @"green", @"blue"]) {
        id raw = params[name];
        if (!raw || [raw isKindOfClass:[NSNull class]]) continue;
        NSString *error = nil;
        NSArray *pts = SKL_checkCurvePoints(name, raw, &error);
        if (!pts) return @{@"error": error};
        requests[name] = pts;
    }
    BOOL dryRun = [params[@"dryRun"] boolValue];
    if (!requests.count && !dryRun) return @{@"error": @"nothing to set: pass luma, red, green or blue as [[x, y], ...]"};

    NSMutableDictionary *before = [NSMutableDictionary dictionary];
    SKLBody check = ^NSDictionary *(__unused id clip, id stack) {
        id effect = SKL_findEffect(stack, kSKLColorCurvesID);
        if (effect) {
            [before addEntriesFromDictionary:SKL_describeCurves(effect)];
            NSDictionary *curves = SKL_curveParams(effect);
            for (NSString *name in requests) {
                unsigned pid = [curves[name][@"paramID"] unsignedIntValue];
                if (pid && SKL_keyframeCount(SKL_channel(effect, pid)) > 0) {
                    return @{@"error": [NSString stringWithFormat:@"the %@ curve is keyframed on this clip; "
                                        "setting one value would erase its animation", name]};
                }
            }
        }
        NSMutableDictionary *req = [NSMutableDictionary dictionary];
        for (NSString *name in requests) req[name] = SKL_pointsJSON(requests[name]);
        return @{@"status": @"dry_run", @"handle": params[@"handle"], @"effectPresent": @(effect != nil),
                 @"before": before.count ? before : [NSNull null], @"requested": req};
    };

    return SKL_runOnClip(params, @"Color Curves", dryRun, check, ^NSDictionary *(__unused id clip, id stack) {
        BOOL added = NO;
        NSString *err = nil;
        id effect = SKL_ensureEffect(stack, kSKLColorCurvesID, &added, &err);
        if (!effect) return @{@"error": err};
        NSDictionary *curves = SKL_curveParams(effect);
        NSMutableArray *notSet = [NSMutableArray array];
        for (NSString *name in requests) {
            NSDictionary *curve = curves[name];
            if (!curve) {
                [notSet addObject:[NSString stringWithFormat:@"%@: the effect has no %@ curve this tool can read", name, name]];
                continue;
            }
            SpliceKitCurveArchive *proxy = curve[@"archive"];
            proxy.points = requests[name];
            NSString *className = NSStringFromClass([curve[@"value"] class]);
            id value = SKL_buildCurve(proxy, className);
            if (!value) {
                [notSet addObject:[NSString stringWithFormat:@"%@: could not build a %@", name, className]];
                continue;
            }
            if (!SKL_setCustomValue(effect, [curve[@"paramID"] unsignedIntValue], value)) {
                [notSet addObject:[NSString stringWithFormat:@"%@: Final Cut Pro refused the curve", name]];
            }
        }
        NSMutableDictionary *out = [@{@"status": notSet.count ? @"partial" : @"ok",
                                      @"handle": params[@"handle"],
                                      @"effectAdded": @(added),
                                      @"undoName": @"Color Curves",
                                      @"after": SKL_describeCurves(effect)} mutableCopy];
        if (before.count) out[@"before"] = before;
        if (notSet.count) out[@"notSet"] = notSet;
        return out;
    });
}

#pragma mark - color.applyLUT

typedef struct { uint32_t words[4]; } SKLHash128;

static NSURL *SKL_customLUTsDirectory(void) {
    NSArray *dirs = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
    if (!dirs.count) return nil;
    NSString *path = [[dirs.firstObject stringByAppendingPathComponent:@"ProApps"]
                      stringByAppendingPathComponent:@"Custom LUTs"];
    return [NSURL fileURLWithPath:path isDirectory:YES];
}

static NSString *SKL_md5String(SKLHash128 hash) {
    NSString *(*toString)(SKLHash128) = (NSString *(*)(SKLHash128))dlsym(RTLD_DEFAULT, "PCMD5HashToString");
    if (toString) {
        NSString *s = toString(hash);
        if ([s isKindOfClass:[NSString class]] && s.length) return s;
    }
    Class md5Class = objc_getClass("PAEMD5Value");
    SEL sel = NSSelectorFromString(@"MD5WithState:");
    if (md5Class && [md5Class respondsToSelector:sel]) {
        id v = ((id (*)(id, SEL, SKLHash128))objc_msgSend)((id)md5Class, sel, hash);
        id s = SKL_send(v, @"stringValue");
        if ([s isKindOfClass:[NSString class]]) return s;
    }
    return nil;
}

// The LUT repository's entry for the file at `fileURL` (inside the Custom LUTs folder):
// {name, md5}. Built from a private PAELUTRepositoryController over that folder.
static NSDictionary *SKL_lutRepositoryEntry(NSURL *directory, NSURL *fileURL, NSString **error) {
    Class ctlClass = objc_getClass("PAELUTRepositoryController");
    if (!ctlClass) {
        *error = @"PAELUTRepositoryController is not loaded: add any Custom LUT effect in Final Cut Pro once, then retry";
        return nil;
    }
    // One controller for the life of the process. Its PAERepository registers itself with
    // NSFileCoordinator (which keeps it alive) and points back at the controller through an
    // unretained delegate: a controller that is freed leaves that pointer dangling, and the
    // next change in the Custom LUTs folder crashes Final Cut Pro in
    // -[PAERepository presentedSubitemDidChangeAtURL:].
    static id controller = nil;
    static NSString *controllerPath = nil;
    NSString *directoryPath = directory.path.stringByStandardizingPath;
    if (!controller || ![controllerPath isEqualToString:directoryPath]) {
        typedef id (*SKLInitFn)(id __attribute__((ns_consumed)), SEL, id) __attribute__((ns_returns_retained));
        id created = ((SKLInitFn)objc_msgSend)([ctlClass alloc], NSSelectorFromString(@"initWithURL:"), directory);
        if (!created) { *error = @"Final Cut Pro could not open the Custom LUTs folder"; return nil; }
        if (controller) {
            static NSMutableArray *retired = nil;   // never freed, for the reason above
            if (!retired) retired = [NSMutableArray array];
            [retired addObject:controller];
        }
        controller = created;
        controllerPath = directoryPath;
    }
    if ([controller respondsToSelector:NSSelectorFromString(@"reload")]) {
        ((void (*)(id, SEL))objc_msgSend)(controller, NSSelectorFromString(@"reload"));
    }
    NSString *wanted = fileURL.URLByResolvingSymlinksInPath.path.stringByStandardizingPath;
    __block id match = nil;
    __block NSMutableArray *seen = [NSMutableArray array];
    void (^visit)(id) = ^(id item) {
        id url = SKL_send(item, @"contentsURL");
        NSString *path = [url isKindOfClass:[NSURL class]]
            ? [(NSURL *)url URLByResolvingSymlinksInPath].path.stringByStandardizingPath : nil;
        if (path) [seen addObject:path.lastPathComponent];
        if (!match && path && [path isEqualToString:wanted]) match = item;
    };
    SEL enumSel = NSSelectorFromString(@"enumerateItemsUsingBlock:");
    if (![controller respondsToSelector:enumSel]) { *error = @"The LUT repository cannot be listed"; return nil; }
    ((void (*)(id, SEL, id))objc_msgSend)(controller, enumSel, visit);
    if (!match) {
        *error = [NSString stringWithFormat:@"Final Cut Pro's LUT repository did not list %@ (it lists %lu LUTs). "
                  "Is it a LUT format Final Cut Pro reads (.cube, .mga, .m3d, .3dl, .look, .icc)?",
                  fileURL.lastPathComponent, (unsigned long)seen.count];
        return nil;
    }
    id reference = SKL_send(match, @"LUTReference");
    SEL md5Sel = NSSelectorFromString(@"md5");
    if (![reference respondsToSelector:md5Sel]) { *error = @"The LUT has no reference in the repository"; return nil; }
    SKLHash128 hash = ((SKLHash128 (*)(id, SEL))objc_msgSend)(reference, md5Sel);
    NSString *md5 = SKL_md5String(hash);
    id name = SKL_send(reference, @"name");
    if (!md5.length || ![name isKindOfClass:[NSString class]]) {
        *error = @"Could not read the LUT's hash and name from the repository";
        return nil;
    }
    return @{@"md5": md5, @"name": name};
}

// Puts the LUT in the Custom LUTs folder (where Final Cut Pro's "Choose Custom LUT..." copies
// it), unless it is there already. Returns the URL inside the folder.
// The LUT file extensions Final Cut Pro's Custom LUT effect reads.
static NSArray<NSString *> *SKL_lutExtensions(void) {
    return @[@"cube", @"mga", @"m3d", @"3dl", @"look", @"icc", @"icm"];
}

static NSURL *SKL_installLUTFile(NSString *path, NSURL *directory, BOOL dryRun, BOOL *copied, NSString **error) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *source = [NSURL fileURLWithPath:path.stringByExpandingTildeInPath].URLByResolvingSymlinksInPath;
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:source.path isDirectory:&isDir] || isDir) {
        *error = [NSString stringWithFormat:@"No LUT file at %@", path];
        return nil;
    }
    // Checked before anything is copied into the Custom LUTs folder.
    if (![SKL_lutExtensions() containsObject:source.pathExtension.lowercaseString]) {
        *error = [NSString stringWithFormat:@"%@ is not a LUT file Final Cut Pro reads: the Custom LUT effect takes .%@",
                  source.lastPathComponent, [SKL_lutExtensions() componentsJoinedByString:@", ."]];
        return nil;
    }
    NSString *dirPath = directory.URLByResolvingSymlinksInPath.path.stringByStandardizingPath;
    if ([source.path.stringByStandardizingPath hasPrefix:[dirPath stringByAppendingString:@"/"]]) return source;
    NSURL *dest = [directory URLByAppendingPathComponent:source.lastPathComponent];
    if ([fm fileExistsAtPath:dest.path]) {
        if ([fm contentsEqualAtPath:dest.path andPath:source.path]) return dest;
        *error = [NSString stringWithFormat:@"A different LUT named %@ is already in %@. Rename your file, or pass "
                  "the one in that folder.", source.lastPathComponent, dirPath];
        return nil;
    }
    if (dryRun) return dest;
    NSError *err = nil;
    if (![fm createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:nil error:&err] ||
        ![fm copyItemAtURL:source toURL:dest error:&err]) {
        *error = [NSString stringWithFormat:@"Could not copy the LUT into %@: %@", dirPath, err.localizedDescription];
        return nil;
    }
    if (copied) *copied = YES;
    return dest;
}

static NSDictionary *SKL_describeLUT(id effect) {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    id ref = SKL_customValue(effect, kSKLLUTReference);
    out[@"reference"] = [ref isKindOfClass:[NSString class]] ? ref : (ref ? [ref description] : [NSNull null]);
    if ([ref isKindOfClass:[NSString class]]) {
        NSRange colon = [(NSString *)ref rangeOfString:@":"];
        if (colon.location != NSNotFound) out[@"lut"] = [(NSString *)ref substringFromIndex:colon.location + 1];
    }
    id input = SKL_channel(effect, kSKLLUTInput), output = SKL_channel(effect, kSKLLUTOutput);
    if (input) out[@"inputSpace"] = SKL_menuValue(input);
    if (output) out[@"outputSpace"] = SKL_menuValue(output);
    return out;
}

NSDictionary *SpliceKit_handleColorApplyLUT(NSDictionary *params) {
    NSString *path = [params[@"path"] isKindOfClass:[NSString class]] ? params[@"path"] : @"";
    if (!path.length) return @{@"error": @"path is required: the LUT file (.cube, .mga, .m3d, .3dl ...)"};
    id inputSpace = params[@"inputSpace"], outputSpace = params[@"outputSpace"];
    if ([inputSpace isKindOfClass:[NSString class]] && ![(NSString *)inputSpace length]) inputSpace = nil;
    if ([outputSpace isKindOfClass:[NSString class]] && ![(NSString *)outputSpace length]) outputSpace = nil;
    if ([inputSpace isKindOfClass:[NSNull class]]) inputSpace = nil;
    if ([outputSpace isKindOfClass:[NSNull class]]) outputSpace = nil;
    BOOL dryRun = [params[@"dryRun"] boolValue];

    NSURL *directory = SKL_customLUTsDirectory();
    if (!directory) return @{@"error": @"No Application Support folder"};

    __block NSURL *installed = nil;
    __block BOOL copied = NO;
    __block NSDictionary *before = nil;
    SKLBody check = ^NSDictionary *(__unused id clip, id stack) {
        NSString *error = nil;
        // The file and the menus are checked before anything changes, the copy into the
        // Custom LUTs folder included. A clip without the effect yet has its menus checked
        // against a new Custom LUT effect that is never added to a clip.
        installed = SKL_installLUTFile(path, directory, YES, NULL, &error);
        if (!installed) return @{@"error": error};
        id effect = SKL_findEffect(stack, kSKLCustomLUTID);
        if (effect) before = SKL_describeLUT(effect);
        id menus = effect ?: SKL_detachedEffect(kSKLCustomLUTID);
        for (NSArray *pair in @[@[@"inputSpace", @(kSKLLUTInput)], @[@"outputSpace", @(kSKLLUTOutput)]]) {
            id want = [pair[0] isEqualToString:@"inputSpace"] ? inputSpace : outputSpace;
            if (!want) continue;
            id channel = SKL_channel(menus, [pair[1] unsignedIntValue]);
            if (channel && SKL_menuIndex(channel, want) < 0) {
                return @{@"error": [NSString stringWithFormat:@"%@ has no option '%@'. Options: %@", pair[0], want,
                                    [SKL_menuOptions(channel) componentsJoinedByString:@", "]]};
            }
        }
        NSMutableDictionary *out = [@{@"status": @"dry_run", @"handle": params[@"handle"],
                                      @"effectPresent": @(effect != nil),
                                      @"lutFile": installed.path,
                                      @"wouldCopyToCustomLUTs": @(![[NSFileManager defaultManager] fileExistsAtPath:installed.path])} mutableCopy];
        if (before) out[@"before"] = before;
        if (dryRun) return out;
        installed = SKL_installLUTFile(path, directory, NO, &copied, &error);
        return installed ? out : @{@"error": error};
    };

    return SKL_runOnClip(params, @"Custom LUT", dryRun, check, ^NSDictionary *(__unused id clip, id stack) {
        NSString *err = nil;
        NSDictionary *entry = SKL_lutRepositoryEntry(directory, installed, &err);
        if (!entry) {
            // Do not leave a file Final Cut Pro cannot read in its Custom LUTs folder.
            if (copied && [[NSFileManager defaultManager] removeItemAtURL:installed error:nil]) {
                err = [err stringByAppendingString:@" The copy put in the Custom LUTs folder was removed again."];
            }
            return @{@"error": err};
        }
        BOOL added = NO;
        id effect = SKL_ensureEffect(stack, kSKLCustomLUTID, &added, &err);
        if (!effect) return @{@"error": err};

        NSMutableArray *notSet = [NSMutableArray array];
        NSString *reference = [NSString stringWithFormat:@"%@:%@", entry[@"md5"], entry[@"name"]];
        if (!SKL_setCustomValue(effect, kSKLLUTReference, reference)) {
            [notSet addObject:@"LUT: Final Cut Pro refused the LUT reference"];
        }
        for (NSArray *pair in @[@[@"inputSpace", @(kSKLLUTInput)], @[@"outputSpace", @(kSKLLUTOutput)]]) {
            id want = [pair[0] isEqualToString:@"inputSpace"] ? inputSpace : outputSpace;
            if (!want) continue;
            id channel = SKL_channel(effect, [pair[1] unsignedIntValue]);
            NSInteger index = SKL_menuIndex(channel, want);
            if (index < 0) {
                [notSet addObject:[NSString stringWithFormat:@"%@: no option '%@'. Options: %@", pair[0], want,
                                   [SKL_menuOptions(channel) componentsJoinedByString:@", "]]];
                continue;
            }
            SKL_setMenuIndex(channel, index);
        }
        NSMutableDictionary *out = [@{@"status": notSet.count ? @"partial" : @"ok",
                                      @"handle": params[@"handle"],
                                      @"effectAdded": @(added),
                                      @"lutFile": installed.path,
                                      @"copiedToCustomLUTs": @(copied),
                                      @"md5": entry[@"md5"],
                                      @"undoName": @"Custom LUT",
                                      @"after": SKL_describeLUT(effect)} mutableCopy];
        id input = SKL_channel(effect, kSKLLUTInput), output = SKL_channel(effect, kSKLLUTOutput);
        if (input) out[@"inputOptions"] = SKL_menuOptions(input);
        if (output) out[@"outputOptions"] = SKL_menuOptions(output);
        if (before) out[@"before"] = before;
        if (notSet.count) out[@"notSet"] = notSet;
        return out;
    });
}

#pragma mark - clip.setSpatialConform

static NSArray<NSString *> *SKL_conformModes(void) {
    return @[@"fit", @"fill", @"none"];   // FFHeConformEffect._chType: 0 Fit, 1 Fill, 2 None
}

static NSString *SKL_conformName(id stack) {
    SEL sel = NSSelectorFromString(@"getSpatialConformType");
    if (![stack respondsToSelector:sel]) return @"unknown";
    int type = ((int (*)(id, SEL))objc_msgSend)(stack, sel);
    return (type >= 0 && type < 3) ? SKL_conformModes()[type] : [NSString stringWithFormat:@"%d", type];
}

NSDictionary *SpliceKit_handleClipSetSpatialConform(NSDictionary *params) {
    NSString *mode = [params[@"mode"] isKindOfClass:[NSString class]] ? [params[@"mode"] lowercaseString] : @"";
    NSUInteger index = [SKL_conformModes() indexOfObject:mode];
    if (index == NSNotFound) return @{@"error": @"mode must be fit, fill or none"};
    BOOL dryRun = [params[@"dryRun"] boolValue];
    __block NSString *before = nil;

    SKLBody check = ^NSDictionary *(__unused id clip, id stack) {
        before = SKL_conformName(stack);
        return @{@"status": @"dry_run", @"handle": params[@"handle"], @"before": before, @"requested": mode};
    };
    return SKL_runOnClip(params, @"Spatial Conform", dryRun, check, ^NSDictionary *(__unused id clip, id stack) {
        SEL getSel = NSSelectorFromString(@"intrinsicEffectWithID:createIfAbsent:");
        if (![stack respondsToSelector:getSel]) return @{@"error": @"This Final Cut Pro has no intrinsic Spatial Conform effect"};
        id conform = ((id (*)(id, SEL, id, BOOL))objc_msgSend)(stack, getSel, @"HEConform", YES);
        if (!SKL_isKind(conform, "FFHeConformEffect")) {
            return @{@"error": [NSString stringWithFormat:@"The clip's conform effect is a %@, not FFHeConformEffect",
                                conform ? NSStringFromClass([conform class]) : @"nil"]};
        }
        id channel = nil;
        @try { channel = [conform valueForKey:@"_chType"]; } @catch (__unused NSException *e) {}
        if (!channel) return @{@"error": @"FFHeConformEffect has no _chType channel in this Final Cut Pro"};
        // Match by option text when the menu has it ("Fit", "Fill", "None"), else by index.
        NSInteger option = SKL_menuIndex(channel, [mode capitalizedString]);
        if (option < 0) option = (NSInteger)index;
        SKL_setMenuIndex(channel, option);
        return @{@"status": @"ok", @"handle": params[@"handle"], @"before": before ?: @"unknown",
                 @"after": SKL_conformName(stack), @"undoName": @"Spatial Conform"};
    });
}

#pragma mark - project.getFormat / project.setFormat

static const struct { const char *name; int64_t value; int32_t timescale; } kSKLRates[] = {
    {"23.98", 1001, 24000}, {"24", 100, 2400}, {"25", 100, 2500}, {"29.97", 1001, 30000},
    {"30", 100, 3000}, {"47.95", 1001, 48000}, {"48", 100, 4800}, {"50", 100, 5000},
    {"59.94", 1001, 60000}, {"60", 100, 6000}, {"100", 100, 10000}, {"119.88", 1001, 120000},
    {"120", 100, 12000},
};

static NSString *SKL_rateName(CMTime frame) {
    if (frame.value <= 0 || frame.timescale <= 0) return @"";
    double fps = (double)frame.timescale / (double)frame.value;
    for (size_t i = 0; i < sizeof(kSKLRates) / sizeof(kSKLRates[0]); i++) {
        double r = (double)kSKLRates[i].timescale / (double)kSKLRates[i].value;
        if (fabs(r - fps) < 0.005) return @(kSKLRates[i].name);
    }
    return [NSString stringWithFormat:@"%.3f", fps];
}

// "23.98", 23.976, "29.97", 30 ... -> a frame duration; NO when it is not a rate FCP offers.
static BOOL SKL_parseRate(id raw, CMTime *out) {
    double want = 0;
    if (SKL_isNumber(raw)) want = [raw doubleValue];
    else if ([raw isKindOfClass:[NSString class]]) {
        NSString *s = [[(NSString *)raw lowercaseString] stringByReplacingOccurrencesOfString:@"fps" withString:@""];
        s = [s stringByReplacingOccurrencesOfString:@"p" withString:@""];
        want = [[s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]] doubleValue];
    }
    if (want <= 0) return NO;
    for (size_t i = 0; i < sizeof(kSKLRates) / sizeof(kSKLRates[0]); i++) {
        double r = (double)kSKLRates[i].timescale / (double)kSKLRates[i].value;
        if (fabs(r - want) < 0.02) {
            CMTime t = {kSKLRates[i].value, kSKLRates[i].timescale, kCMTimeFlags_Valid, 0};
            *out = t;
            return YES;
        }
    }
    return NO;
}

static NSString *SKL_rateList(void) {
    NSMutableArray *names = [NSMutableArray array];
    for (size_t i = 0; i < sizeof(kSKLRates) / sizeof(kSKLRates[0]); i++) [names addObject:@(kSKLRates[i].name)];
    return [names componentsJoinedByString:@", "];
}

static NSDictionary *SKL_describeFormat(id sequence) {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    id props = SKL_send(sequence, @"videoProps");
    id name = SKL_send(sequence, @"displayName");
    out[@"project"] = [name isKindOfClass:[NSString class]] ? name : @"";
    if (props) {
        SEL boundsSel = NSSelectorFromString(@"pixelSpaceFrameBounds");
        if ([props respondsToSelector:boundsSel]) {
            CGRect b = ((CGRect (*)(id, SEL))STRET_MSG)(props, boundsSel);
            out[@"width"] = @((long)llround(b.size.width));
            out[@"height"] = @((long)llround(b.size.height));
            out[@"orientation"] = b.size.width > b.size.height ? @"horizontal"
                : b.size.width < b.size.height ? @"vertical" : @"square";
        }
        SEL durSel = NSSelectorFromString(@"frameDuration");
        if ([props respondsToSelector:durSel]) {
            CMTime d = ((CMTime (*)(id, SEL))STRET_MSG)(props, durSel);
            out[@"frameRate"] = SKL_rateName(d);
            out[@"frameDuration"] = SpliceKit_serializeCMTime(d);
        }
        for (NSString *key in @[@"displayRate", @"displaySize", @"displayFormat", @"displayColorSpace", @"colorSpaceName"]) {
            id v = SKL_send(props, key);
            if ([v isKindOfClass:[NSString class]] && [v length]) out[key] = v;
        }
        for (NSString *key in @[@"fieldDominance", @"paspH", @"paspV"]) {
            SEL sel = NSSelectorFromString(key);
            if ([props respondsToSelector:sel]) out[key] = @(((int (*)(id, SEL))objc_msgSend)(props, sel));
        }
    }
    id renderFormat = SKL_send(sequence, @"renderFormatName");
    if ([renderFormat isKindOfClass:[NSString class]]) out[@"renderFormat"] = renderFormat;
    SEL rateSel = NSSelectorFromString(@"audioSampleRate");
    if ([sequence respondsToSelector:rateSel]) {
        // -[FFAnchoredSequence audioSampleRate] returns a double (Hz).
        double hz = ((double (*)(id, SEL))objc_msgSend)(sequence, rateSel);
        if (isfinite(hz) && hz > 0) out[@"audioSampleRate"] = @((long long)llround(hz));
    }
    id primary = SKL_send(sequence, @"primaryObject");
    SEL hasSel = NSSelectorFromString(@"hasContainedItems");
    BOOL hasContent = [primary respondsToSelector:hasSel] && ((BOOL (*)(id, SEL))objc_msgSend)(primary, hasSel);
    out[@"isEmpty"] = @(!hasContent);
    return out;
}

static id SKL_openSequence(NSString **error) {
    id sequence = SKL_send(SpliceKit_getActiveTimelineModule(), @"sequence");
    if (!sequence) *error = @"No project is open: open_project() first";
    return sequence;
}

NSDictionary *SpliceKit_handleProjectGetFormat(__unused NSDictionary *params) {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            NSString *error = nil;
            id sequence = SKL_openSequence(&error);
            if (!sequence) { result = @{@"error": error}; return; }
            NSMutableDictionary *out = [SKL_describeFormat(sequence) mutableCopy];
            out[@"status"] = @"ok";
            result = out;
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Reading the project format failed"};
}

typedef id (*SKLCopyPropsFn)(id, SEL, CGRect, CGColorSpaceRef, int, CMTime, int, int, int, int, int) __attribute__((ns_returns_retained));
typedef id (*SKLCopyRectFn)(id, SEL, CGRect) __attribute__((ns_returns_retained));
typedef id (*SKLCopyTimeFn)(id, SEL, CMTime) __attribute__((ns_returns_retained));

static int SKL_intProp(id props, NSString *key, int fallback) {
    SEL sel = NSSelectorFromString(key);
    return [props respondsToSelector:sel] ? ((int (*)(id, SEL))objc_msgSend)(props, sel) : fallback;
}

// New FFVideoProps: the old ones with another frame size (and frame duration).
static id SKL_newProps(id props, CGRect bounds, CMTime frame, BOOL changeRate) {
    SEL fullSel = NSSelectorFromString(@"copyPropsWithPixelSpaceFrameBounds:colorSpace:fieldDominance:frameDuration:paspH:paspV:cameraMode:logProcessingMode:heroEye:");
    if ([props respondsToSelector:fullSel]) {
        CGColorSpaceRef cs = NULL;
        SEL csSel = NSSelectorFromString(@"colorSpace");
        if ([props respondsToSelector:csSel]) cs = ((CGColorSpaceRef (*)(id, SEL))objc_msgSend)(props, csSel);
        CMTime duration = frame;
        if (!changeRate) {
            duration = ((CMTime (*)(id, SEL))STRET_MSG)(props, NSSelectorFromString(@"frameDuration"));
        }
        return ((SKLCopyPropsFn)objc_msgSend)(props, fullSel, bounds, cs,
            SKL_intProp(props, @"fieldDominance", 0), duration,
            SKL_intProp(props, @"paspH", 1), SKL_intProp(props, @"paspV", 1),
            SKL_intProp(props, @"cameraMode", 0), SKL_intProp(props, @"logProcessingMode", 0),
            SKL_intProp(props, @"heroEye", 0));
    }
    SEL rectSel = NSSelectorFromString(@"copyPropsWithAdjustedPixelSpaceBounds:");
    SEL durSel = NSSelectorFromString(@"copyPropsWithAdjustedSampleDur:");
    if (![props respondsToSelector:rectSel]) return nil;
    id next = ((SKLCopyRectFn)objc_msgSend)(props, rectSel, bounds);
    if (changeRate && next) {
        if (![next respondsToSelector:durSel]) return nil;
        next = ((SKLCopyTimeFn)objc_msgSend)(next, durSel, frame);
    }
    return next;
}

NSDictionary *SpliceKit_handleProjectSetFormat(NSDictionary *params) {
    id w = params[@"width"], h = params[@"height"];
    if (!SKL_isNumber(w) || !SKL_isNumber(h)) return @{@"error": @"width and height are required (pixels, e.g. 1080 and 1920 for vertical HD)"};
    double width = [w doubleValue], height = [h doubleValue];
    if (width != floor(width) || height != floor(height) || width < 16 || height < 16 || width > 16384 || height > 16384) {
        return @{@"error": @"width and height must be whole numbers of pixels, 16-16384"};
    }
    if (((long)width) % 2 || ((long)height) % 2) return @{@"error": @"width and height must be even numbers of pixels"};
    id rateRaw = params[@"frameRate"];
    BOOL wantRate = rateRaw && ![rateRaw isKindOfClass:[NSNull class]] &&
        !([rateRaw isKindOfClass:[NSString class]] && [(NSString *)rateRaw length] == 0);
    CMTime frame = {0, 0, 0, 0};
    if (wantRate && !SKL_parseRate(rateRaw, &frame)) {
        return @{@"error": [NSString stringWithFormat:@"The frame rate (frame_rate) '%@' is not one Final Cut Pro offers: %@", rateRaw, SKL_rateList()]};
    }
    BOOL dryRun = [params[@"dryRun"] boolValue];

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            NSString *error = nil;
            id sequence = SKL_openSequence(&error);
            if (!sequence) { result = @{@"error": error}; return; }
            id props = SKL_send(sequence, @"videoProps");
            if (!props) { result = @{@"error": @"The project has no video properties"}; return; }
            NSDictionary *before = SKL_describeFormat(sequence);
            CMTime oldFrame = ((CMTime (*)(id, SEL))STRET_MSG)(props, NSSelectorFromString(@"frameDuration"));
            BOOL changeRate = wantRate && SpliceKit_secondsFromTime(frame) > 0 &&
                fabs(SpliceKit_secondsFromTime(frame) - SpliceKit_secondsFromTime(oldFrame)) > 1e-7;
            if (changeRate && ![before[@"isEmpty"] boolValue]) {
                result = @{@"error": [NSString stringWithFormat:@"The project already has clips, so its frame rate (%@) "
                                      "cannot change: Final Cut Pro only allows that while a project is empty. Change "
                                      "the resolution alone, or make a new project at the rate you need.",
                                      before[@"frameRate"]],
                           @"before": before};
                return;
            }
            NSMutableDictionary *requested = [@{@"width": @((long)width), @"height": @((long)height)} mutableCopy];
            if (changeRate) requested[@"frameRate"] = SKL_rateName(frame);
            if (dryRun) {
                result = @{@"status": @"dry_run", @"before": before, @"requested": requested};
                return;
            }
            CGRect bounds = CGRectMake(0, 0, width, height);
            id newProps = SKL_newProps(props, bounds, frame, changeRate);
            if (!newProps) { result = @{@"error": @"This Final Cut Pro cannot build new video properties (FFVideoProps copy methods missing)"}; return; }
            SEL setSel = NSSelectorFromString(@"actionSetVideoProps:error:");
            if (![sequence respondsToSelector:setSel]) { result = @{@"error": @"This Final Cut Pro has no -actionSetVideoProps:error:"}; return; }
            NSError *err = nil;
            BOOL ok = ((BOOL (*)(id, SEL, id, NSError **))objc_msgSend)(sequence, setSel, newProps, &err);
            if (!ok) {
                result = @{@"error": [NSString stringWithFormat:@"Final Cut Pro refused the format%@",
                                      err ? [NSString stringWithFormat:@": %@", err.localizedDescription] : @""],
                           @"before": before};
                return;
            }
            // FCP names the undo step itself (Edit > Undo Set VideoProps).
            result = @{@"status": @"ok", @"before": before, @"after": SKL_describeFormat(sequence),
                       @"requested": requested, @"undoName": @"Set VideoProps"};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Changing the project format failed"};
}
