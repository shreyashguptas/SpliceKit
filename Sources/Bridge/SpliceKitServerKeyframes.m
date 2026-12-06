//
//  SpliceKitServerKeyframes.m
//  SpliceKit - Keyframes on a timeline clip by handle (keyframes.set / get / clear): the
//  transform, opacity, crop and volume parameters of the video and audio inspectors,
//  animated over time, in the units the inspector shows.
//
//  Where the parameters live (FCP 12.3 / 13):
//    clip.videoEffects (FFEffectStack; the stack FCP's Video inspector edits, for clips,
//                       collections and components alike)
//      xform3DEffect  FFHeXForm3DEffect, effect ID "HEXForm3D": positionChannel3D,
//                     scaleChannel3D, rotationChannel3D, anchorChannel3D, each a 3D
//                     channel with xChannel / yChannel / zChannel. Position and anchor are
//                     stored as a percentage of the frame; -getPixelPositionAtTime:... and
//                     -setPixelPositionAtTime:... convert to and from the pixels the
//                     inspector shows. Scale is a ratio (1.0 = 100%), rotation an angle
//                     channel in radians.
//      intrinsicCompositeEffect  opacityChannel, 0-1
//      cropEffect     FFHeCropEffect, effect ID "HECrop": left/right/top/bottomChannel
//    clip.audioEffectsForIdentifier:0 (localAudioEffects)
//      audioLevelChannel  linear gain (1.0 = 0 dB); FCP's own import converts dB with
//                         PC_UIDecibelsToAmplitude, i.e. 10^(dB/20)
//
//  Time. Effect keyframes are in the clip's own time, its clippedRange: a point t seconds
//  into the clip on the timeline is clippedRange.start + t (stabilize_subject writes its
//  keyframes the same way; a clip's local range is scaled by its speed, so this holds for
//  retimed clips too). Every keyframe is put on the project's frame grid, counted from the
//  clip's first frame.
//
//  Writing a keyframe is -setCurveDoubleValue:atTime:options: with options 1 inside the
//  channel's operationBegin / operationEnd, as FCP's FCPXML import and the mixer's
//  automation write do. Interpolation is the keyframe's segment speed (-setSegmentSpeed:
//  speed:), FCP's temporal easing: 1 linear, 17 ease, 16 ease in, 15 ease out (FCP's own
//  FCPXML import maps interp="linear|ease|easeIn|easeOut" to these, and the Ken Burns
//  ease menu to 17/16/15). "hold" is written as a second keyframe with the same value one
//  frame before the next keyframe, so it does not depend on an interpolation code.
//
//  Undo. Each call is one undo step: -[FFAnchoredObject actionBegin:animationHint:
//  deferUpdates:] / -actionEnd:save:error: (both forward to the sequence; the effect
//  stack's own pair forwards to the clip), the scope set_inspector_property uses.
//

#import "SpliceKit.h"
#import "SpliceKitServerHandlers.h"
#import "SpliceKitServerInternal.h"

#pragma mark - Small helpers

static id SKK_send(id target, NSString *selector) {
    SEL sel = NSSelectorFromString(selector);
    if (!target || ![target respondsToSelector:sel]) return nil;
    @try {
        return ((id (*)(id, SEL))objc_msgSend)(target, sel);
    } @catch (NSException *e) {
        return nil;
    }
}

static NSNumber *SKK_round(double v, double places) {
    double f = pow(10.0, places);
    return @(round(v * f) / f);
}

static int64_t SKK_gcd(int64_t a, int64_t b) {
    a = llabs(a); b = llabs(b);
    while (b) { int64_t t = a % b; a = b; b = t; }
    return a ? a : 1;
}

static CMTime SKK_makeTime(int64_t value, int32_t timescale) {
    CMTime t = {value, timescale, kCMTimeFlags_Valid, 0};
    return t;
}

// value in `timescale` units, exact when `timescale` is a multiple of t's.
static int64_t SKK_valueInTimescale(CMTime t, int32_t timescale) {
    if (t.timescale == timescale) return t.value;
    if (t.timescale > 0 && timescale % t.timescale == 0) return t.value * (timescale / t.timescale);
    return (int64_t)llround(SpliceKit_secondsFromTime(t) * timescale);
}

#pragma mark - Properties

typedef NS_ENUM(NSInteger, SKKGroup) {
    SKKGroupTransform,
    SKKGroupOpacity,
    SKKGroupCrop,
    SKKGroupVolume,
};

typedef struct {
    const char *name;       // canonical key
    SKKGroup group;
    const char *channel;    // channel accessor on the effect (3D channel or crop side)
    const char *axes;       // sub-channels of a 3D channel: "x", "y", "z", "xy"; NULL for one channel
    const char *unit;       // what values are in
} SKKProperty;

static const SKKProperty kSKKProperties[] = {
    {"positionX",  SKKGroupTransform, "positionChannel3D", "x",  "pixels"},
    {"positionY",  SKKGroupTransform, "positionChannel3D", "y",  "pixels"},
    {"scale",      SKKGroupTransform, "scaleChannel3D",    "xy", "percent"},
    {"scaleX",     SKKGroupTransform, "scaleChannel3D",    "x",  "percent"},
    {"scaleY",     SKKGroupTransform, "scaleChannel3D",    "y",  "percent"},
    {"rotation",   SKKGroupTransform, "rotationChannel3D", "z",  "degrees"},
    {"anchorX",    SKKGroupTransform, "anchorChannel3D",   "x",  "pixels"},
    {"anchorY",    SKKGroupTransform, "anchorChannel3D",   "y",  "pixels"},
    {"opacity",    SKKGroupOpacity,   "opacityChannel",    NULL, "percent"},
    {"cropLeft",   SKKGroupCrop,      "leftChannel",       NULL, "crop units (the inspector's pixels)"},
    {"cropRight",  SKKGroupCrop,      "rightChannel",      NULL, "crop units (the inspector's pixels)"},
    {"cropTop",    SKKGroupCrop,      "topChannel",        NULL, "crop units (the inspector's pixels)"},
    {"cropBottom", SKKGroupCrop,      "bottomChannel",     NULL, "crop units (the inspector's pixels)"},
    {"volume",     SKKGroupVolume,    "audioLevelChannel", NULL, "dB"},
};
static const size_t kSKKPropertyCount = sizeof(kSKKProperties) / sizeof(kSKKProperties[0]);

static NSString *SKK_propertyNamesList(void) {
    NSMutableArray *names = [NSMutableArray array];
    for (size_t i = 0; i < kSKKPropertyCount; i++) [names addObject:@(kSKKProperties[i].name)];
    return [names componentsJoinedByString:@", "];
}

// Accepts the key in any case, with or without separators: "positionX", "position_x",
// "Position X", "scale all", "crop left".
static const SKKProperty *SKK_propertyNamed(NSString *name) {
    if (![name isKindOfClass:[NSString class]]) return NULL;
    NSMutableString *key = [NSMutableString string];
    for (NSUInteger i = 0; i < name.length; i++) {
        unichar c = [name characterAtIndex:i];
        if ([[NSCharacterSet alphanumericCharacterSet] characterIsMember:c]) {
            [key appendFormat:@"%C", (unichar)tolower(c)];
        }
    }
    if ([key isEqualToString:@"scaleall"]) key = [@"scale" mutableCopy];
    if ([key isEqualToString:@"audiovolume"] || [key isEqualToString:@"level"]) key = [@"volume" mutableCopy];
    for (size_t i = 0; i < kSKKPropertyCount; i++) {
        if ([[@(kSKKProperties[i].name) lowercaseString] isEqualToString:key]) return &kSKKProperties[i];
    }
    return NULL;
}

static BOOL SKK_isPixelProperty(const SKKProperty *p) {
    return p->group == SKKGroupTransform &&
        (strcmp(p->channel, "positionChannel3D") == 0 || strcmp(p->channel, "anchorChannel3D") == 0);
}

#pragma mark - The clip

@interface SKKClip : NSObject
@property (nonatomic, strong) id clip;
@property (nonatomic, strong) id sequence;
@property (nonatomic, strong) id timeline;
@property (nonatomic, copy) NSString *handle;
@property (nonatomic, copy) NSString *name;
@property (nonatomic) double start;       // timeline seconds
@property (nonatomic) double end;
@property (nonatomic) CMTime localStart;  // clippedRange.start, the clip's own time
@property (nonatomic) CMTime frame;       // the project's frame duration
@end

@implementation SKKClip
@end

static double SKK_frameSeconds(SKKClip *c) {
    double f = SpliceKit_secondsFromTime(c.frame);
    return f > 0 ? f : 1.0 / 30.0;
}

// The clip by handle, with where it sits and its own time. Main thread.
static SKKClip *SKK_resolveClip(NSString *handle, NSString **outError) {
    if (![handle isKindOfClass:[NSString class]] || handle.length == 0) {
        if (outError) *outError = @"handle is required (a clip handle from get_timeline_clips)";
        return nil;
    }
    id timeline = SpliceKit_getActiveTimelineModule();
    if (!timeline) { if (outError) *outError = @"No active timeline module (open a project with open_project)"; return nil; }
    id sequence = SKK_send(timeline, @"sequence");
    if (!sequence) { if (outError) *outError = @"No sequence in timeline"; return nil; }
    id primary = SKK_send(sequence, @"primaryObject");
    if (!primary) { if (outError) *outError = @"Cannot access the primary storyline"; return nil; }

    CMTimeRange placement = {{0, 0, 0, 0}, {0, 0, 0, 0}};
    NSString *err = nil;
    id clip = SpliceKit_handleResolveTimelineClip(handle, primary, &placement, &err);
    if (!clip) { if (outError) *outError = err ?: @"clip not found"; return nil; }
    if (placement.start.timescale <= 0 || placement.duration.timescale <= 0) {
        if (outError) *outError = @"Could not read where this clip sits on the timeline";
        return nil;
    }
    NSString *cls = NSStringFromClass([clip class]) ?: @"";
    if ([cls containsString:@"Transition"]) {
        if (outError) *outError = @"this handle is a transition; keyframes go on clips";
        return nil;
    }

    SKKClip *c = [SKKClip new];
    c.clip = clip;
    c.sequence = sequence;
    c.timeline = timeline;
    c.handle = handle;
    c.name = SpliceKit_displayNameForItem(clip) ?: @"";
    c.start = SpliceKit_secondsFromTime(placement.start);
    c.end = c.start + SpliceKit_secondsFromTime(placement.duration);

    CMTimeRange local = {{0, 0, 0, 0}, {0, 0, 0, 0}};
    if (SpliceKit_tryReadCMTimeRangeSelector(clip, @"clippedRange", &local) && local.start.timescale > 0) {
        c.localStart = local.start;
    } else {
        c.localStart = SKK_makeTime(0, placement.start.timescale);
    }
    CMTime fd = SpliceKit_sequenceFrameDuration(sequence);
    if (fd.timescale <= 0 || fd.value <= 0) fd = SKK_makeTime(1, 30);
    c.frame = fd;
    return c;
}

// The frame (counted from the clip's first frame) nearest timeline second t.
static int64_t SKK_frameIndex(SKKClip *c, double t) {
    return (int64_t)llround((t - c.start) / SKK_frameSeconds(c));
}

// The clip's own time for frame n of the clip, exact on the frame grid.
static CMTime SKK_localTimeForFrame(SKKClip *c, int64_t n) {
    CMTime ls = c.localStart, fd = c.frame;
    int64_t a = ls.timescale > 0 ? ls.timescale : 1, b = fd.timescale > 0 ? fd.timescale : 1;
    int64_t lcm = a / SKK_gcd(a, b) * b;
    if (lcm <= 0 || lcm > INT32_MAX) {
        double secs = SpliceKit_secondsFromTime(ls) + (double)n * SKK_frameSeconds(c);
        return SpliceKit_timeFromSeconds(secs, fd.timescale > 0 ? fd.timescale : 600);
    }
    int32_t ts = (int32_t)lcm;
    return SKK_makeTime(SKK_valueInTimescale(ls, ts) + n * SKK_valueInTimescale(fd, ts), ts);
}

static double SKK_timelineSecondsForFrame(SKKClip *c, int64_t n) {
    return c.start + (double)n * SKK_frameSeconds(c);
}

static double SKK_timelineSecondsForLocal(SKKClip *c, CMTime local) {
    return c.start + (SpliceKit_secondsFromTime(local) - SpliceKit_secondsFromTime(c.localStart));
}

#pragma mark - Effect stacks and channels

static id SKK_videoStack(id clip) {
    id stack = SKK_send(clip, @"videoEffects");
    if (!stack) stack = SKK_send(clip, @"effectStack");
    return stack;
}

id SpliceKit_keyframeAudioStack(id clip) {
    if (!clip) return nil;
    @try {
        SEL aeSel = NSSelectorFromString(@"audioEffectsForIdentifier:");
        if ([clip respondsToSelector:aeSel]) {
            id stack = ((id (*)(id, SEL, unsigned long long))objc_msgSend)(clip, aeSel, 0ULL);
            if (stack) return stack;
        }
    } @catch (NSException *e) {}
    id stack = SKK_send(clip, @"localAudioEffects");
    return stack ?: SpliceKit_getClipEffectStack(clip);
}

id SpliceKit_keyframeVolumeChannel(id clip) {
    id stack = SpliceKit_keyframeAudioStack(clip);
    return SKK_send(stack, @"audioLevelChannel");
}

static id SKK_intrinsicEffect(id stack, NSString *getter, NSString *effectID, BOOL create) {
    id effect = SKK_send(stack, getter);
    if (effect || !create || !stack) return effect;
    @try {
        SEL withID = NSSelectorFromString(@"intrinsicEffectWithID:createIfAbsent:");
        if ([stack respondsToSelector:withID]) {
            effect = ((id (*)(id, SEL, id, BOOL))objc_msgSend)(stack, withID, effectID, YES);
        }
        if (!effect) {
            SEL addSel = NSSelectorFromString(@"addIntrinsicEffectForEffectID:");
            if ([stack respondsToSelector:addSel]) {
                effect = ((id (*)(id, SEL, id))objc_msgSend)(stack, addSel, effectID);
            }
        }
    } @catch (NSException *e) {}
    return effect ?: SKK_send(stack, getter);
}

static id SKK_transformEffect(id clip, id stack, BOOL create) {
    id effect = SKK_intrinsicEffect(stack, @"xform3DEffect", @"HEXForm3D", create);
    if (!effect && create) {
        // stabilize_subject's route: FCP's own get-or-create for any clip type.
        @try {
            Class cutaway = objc_getClass("FFCutawayEffects");
            SEL sel = NSSelectorFromString(@"transformEffectForObject:createIfAbsent:");
            if (cutaway && [cutaway respondsToSelector:sel]) {
                id e = ((id (*)(Class, SEL, id, BOOL))objc_msgSend)(cutaway, sel, clip, YES);
                if ([e respondsToSelector:NSSelectorFromString(@"positionChannel3D")]) effect = e;
            }
        } @catch (NSException *e) {}
    }
    return effect;
}

static id SKK_compositeEffect(id stack, BOOL create) {
    id effect = SKK_send(stack, @"intrinsicCompositeEffect");
    if (effect || !create) return effect;
    @try {
        SEL sel = NSSelectorFromString(@"intrinsicCompositeEffectCreateIfAbsent:");
        if ([stack respondsToSelector:sel]) effect = ((id (*)(id, SEL, BOOL))objc_msgSend)(stack, sel, YES);
    } @catch (NSException *e) {}
    return effect;
}

// What a property writes to: the stack (undo scope), the effect owning the channels
// (nil for volume), the compound 3D channel (transform only) and the leaf channels.
@interface SKKTarget : NSObject
@property (nonatomic) const SKKProperty *property;
@property (nonatomic, strong) id stack;
@property (nonatomic, strong) id effect;
@property (nonatomic, strong) id compound;
@property (nonatomic, strong) NSArray *channels;
@property (nonatomic, copy) NSArray<NSString *> *axes;
@end

@implementation SKKTarget
@end

static SKKTarget *SKK_targetFor(SKKClip *c, const SKKProperty *p, BOOL create, NSString **outError) {
    SKKTarget *t = [SKKTarget new];
    t.property = p;
    NSString *propName = @(p->name);
    if (p->group == SKKGroupVolume) {
        t.stack = SpliceKit_keyframeAudioStack(c.clip);
        id ch = SKK_send(t.stack, @"audioLevelChannel");
        if (!ch) {
            if (outError) *outError = [NSString stringWithFormat:@"%@ has no audio volume to keyframe (no audio, or a clip whose audio is in its components)",
                                       c.name.length ? c.name : c.handle];
            return nil;
        }
        t.channels = @[ch];
        t.axes = @[@"volume"];
        return t;
    }
    t.stack = SKK_videoStack(c.clip);
    if (!t.stack) {
        if (outError) *outError = [NSString stringWithFormat:@"%@ has no video effects (an audio-only clip has no %@)",
                                   c.name.length ? c.name : c.handle, propName];
        return nil;
    }
    if (p->group == SKKGroupOpacity) {
        t.effect = SKK_compositeEffect(t.stack, create);
        id ch = SKK_send(t.effect, @"opacityChannel");
        if (ch) { t.channels = @[ch]; t.axes = @[@"opacity"]; }
    } else if (p->group == SKKGroupCrop) {
        t.effect = SKK_intrinsicEffect(t.stack, @"cropEffect", @"HECrop", create);
        id ch = SKK_send(t.effect, @(p->channel));
        if (ch) { t.channels = @[ch]; t.axes = @[@(p->channel)]; }
    } else {
        t.effect = SKK_transformEffect(c.clip, t.stack, create);
        t.compound = SKK_send(t.effect, @(p->channel));
        NSMutableArray *chs = [NSMutableArray array];
        NSMutableArray *axes = [NSMutableArray array];
        for (const char *a = p->axes; a && *a; a++) {
            NSString *axis = [NSString stringWithFormat:@"%c", *a];
            id ch = SKK_send(t.compound, [axis stringByAppendingString:@"Channel"]);
            if (ch) { [chs addObject:ch]; [axes addObject:axis]; }
        }
        if (chs.count) { t.channels = chs; t.axes = axes; }
    }
    if (t.channels.count == 0) {
        if (!create) return t;   // nothing there yet: no keyframes to read or clear
        if (outError) *outError = [NSString stringWithFormat:@"Could not find or create the %@ parameter on this clip (effect: %@)",
                                   propName, t.effect ? NSStringFromClass([t.effect class]) : @"none"];
        return nil;
    }
    return t;
}

#pragma mark - Values

static BOOL SKK_isAngleChannel(id channel) {
    Class angle = objc_getClass("CHChannelAngle");
    return angle && [channel isKindOfClass:angle];
}

static BOOL SKK_readPixels(id effect, BOOL anchor, CMTime t, double *x, double *y, double *z) {
    SEL sel = NSSelectorFromString(anchor ? @"getPixelPivotAtTime:x:y:z:" : @"getPixelPositionAtTime:x:y:z:");
    if (![effect respondsToSelector:sel]) return NO;
    @try {
        ((void (*)(id, SEL, CMTime, double *, double *, double *))objc_msgSend)(effect, sel, t, x, y, z);
        return YES;
    } @catch (NSException *e) {
        return NO;
    }
}

// The inspector value of a property's channel at local time t (axis index into t.axes).
static double SKK_valueAt(SKKTarget *t, NSUInteger axisIndex, CMTime time, double *outRaw) {
    const SKKProperty *p = t.property;
    id ch = t.channels[axisIndex];
    double raw = SpliceKit_channelValueAtTime(ch, time);
    if (outRaw) *outRaw = raw;
    switch (p->group) {
        case SKKGroupVolume:
            return (raw <= 0.0000001) ? -96.0 : fmax(-96.0, 20.0 * log10(raw));
        case SKKGroupOpacity:
            return raw * 100.0;
        case SKKGroupCrop:
            return raw;
        case SKKGroupTransform:
            break;
    }
    if (SKK_isPixelProperty(p)) {
        double x = 0, y = 0, z = 0;
        BOOL anchor = strcmp(p->channel, "anchorChannel3D") == 0;
        if (SKK_readPixels(t.effect, anchor, time, &x, &y, &z)) {
            return [t.axes[axisIndex] isEqualToString:@"x"] ? x : y;
        }
        return raw;
    }
    if (strcmp(p->channel, "scaleChannel3D") == 0) return raw * 100.0;
    if (strcmp(p->channel, "rotationChannel3D") == 0) return SKK_isAngleChannel(ch) ? raw * 180.0 / M_PI : raw;
    return raw;
}

// Inspector value -> what a non-pixel channel stores.
static double SKK_rawFromValue(SKKTarget *t, NSUInteger axisIndex, double value) {
    const SKKProperty *p = t.property;
    switch (p->group) {
        case SKKGroupVolume:
            return (value <= -96.0) ? 0.0 : fmin(3.98, pow(10.0, value / 20.0));
        case SKKGroupOpacity:
            return value / 100.0;
        case SKKGroupCrop:
            return value;
        case SKKGroupTransform:
            break;
    }
    if (strcmp(p->channel, "scaleChannel3D") == 0) return value / 100.0;
    if (strcmp(p->channel, "rotationChannel3D") == 0) {
        return SKK_isAngleChannel(t.channels[axisIndex]) ? value * M_PI / 180.0 : value;
    }
    return value;
}

static NSString *SKK_valueRangeError(const SKKProperty *p, double v) {
    if (!isfinite(v)) return @"every value must be a finite number";
    if (p->group == SKKGroupOpacity && (v < 0.0 || v > 100.0)) {
        return [NSString stringWithFormat:@"opacity is a percentage, 0-100 (got %g)", v];
    }
    if (p->group == SKKGroupVolume && v > 12.0) {
        return [NSString stringWithFormat:@"volume is in dB and Final Cut Pro's maximum is +12 dB (got %g)", v];
    }
    return nil;
}

#pragma mark - Writing

static void SKK_operation(id channel, BOOL begin) {
    @try {
        SEL sel = NSSelectorFromString(begin ? @"operationBegin" : @"operationEnd");
        if ([channel respondsToSelector:sel]) ((void (*)(id, SEL))objc_msgSend)(channel, sel);
    } @catch (NSException *e) {}
}

// One keyframe of value (inspector units) at local time on every channel of the target.
static BOOL SKK_writeKeyframe(SKKTarget *t, CMTime time, double value) {
    const SKKProperty *p = t.property;
    if (SKK_isPixelProperty(p)) {
        BOOL anchor = strcmp(p->channel, "anchorChannel3D") == 0;
        SEL setSel = NSSelectorFromString(anchor ? @"setPixelPivotAtTime:curveX:curveY:curveZ:options:"
                                                 : @"setPixelPositionAtTime:curveX:curveY:curveZ:options:");
        double x = 0, y = 0, z = 0;
        if (![t.effect respondsToSelector:setSel] || !SKK_readPixels(t.effect, anchor, time, &x, &y, &z)) return NO;
        if ([t.axes.firstObject isEqualToString:@"x"]) x = value; else y = value;
        id op = t.compound ?: t.channels.firstObject;
        SKK_operation(op, YES);
        @try {
            ((void (*)(id, SEL, CMTime, double, double, double, unsigned int))objc_msgSend)(
                t.effect, setSel, time, x, y, z, 1);
        } @finally {
            SKK_operation(op, NO);
        }
        return YES;
    }
    BOOL ok = YES;
    for (NSUInteger i = 0; i < t.channels.count; i++) {
        id ch = t.channels[i];
        SKK_operation(ch, YES);
        @try {
            ok = SpliceKit_setChannelValueAtTimeWithOptions(ch, SKK_rawFromValue(t, i, value), time, 1) && ok;
        } @finally {
            SKK_operation(ch, NO);
        }
    }
    return ok;
}

// FCP's temporal easing codes (segment speed).
static unsigned int SKK_speedForInterpolation(NSString *interp) {
    if ([interp isEqualToString:@"smooth"]) return 17;
    if ([interp isEqualToString:@"ease_in"]) return 16;
    if ([interp isEqualToString:@"ease_out"]) return 15;
    return 1;   // linear (and hold, whose shape comes from its extra keyframe)
}

static NSString *SKK_interpolationForSpeed(long long speed) {
    switch (speed) {
        case 1: return @"linear";
        case 17: return @"smooth";
        case 16: return @"ease_in";
        case 15: return @"ease_out";
        default: return speed < 0 ? @"unknown" : [NSString stringWithFormat:@"speed %lld", speed];
    }
}

static void *SKK_keyAtTime(id channel, CMTime time) {
    SEL sel = NSSelectorFromString(@"keyframeAtTime:");
    if (![channel respondsToSelector:sel]) return NULL;
    @try {
        return ((void *(*)(id, SEL, CMTime))objc_msgSend)(channel, sel, time);
    } @catch (NSException *e) {
        return NULL;
    }
}

static BOOL SKK_setSpeed(id channel, CMTime time, unsigned int speed) {
    SEL sel = NSSelectorFromString(@"setSegmentSpeed:speed:");
    if (![channel respondsToSelector:sel]) return NO;
    void *key = SKK_keyAtTime(channel, time);
    if (!key) return NO;
    SKK_operation(channel, YES);
    @try {
        ((void (*)(id, SEL, void *, unsigned int))objc_msgSend)(channel, sel, key, speed);
    } @finally {
        SKK_operation(channel, NO);
    }
    return YES;
}

static long long SKK_speedAt(id channel, CMTime time) {
    SEL sel = NSSelectorFromString(@"segmentSpeed:");
    if (![channel respondsToSelector:sel]) return -1;
    void *key = SKK_keyAtTime(channel, time);
    if (!key) return -1;
    @try {
        return ((unsigned int (*)(id, SEL, void *))objc_msgSend)(channel, sel, key);
    } @catch (NSException *e) {
        return -1;
    }
}

#pragma mark - Reading keyframes

static NSInteger SKK_keyframeCount(id channel) {
    SEL sel = NSSelectorFromString(@"keyframeCount");
    if (![channel respondsToSelector:sel]) return 0;
    @try {
        return (NSInteger)((unsigned long long (*)(id, SEL))objc_msgSend)(channel, sel);
    } @catch (NSException *e) {
        return 0;
    }
}

// Every keyframe time on a channel, in its own (local) time, in order.
static NSArray<NSValue *> *SKK_keyframeTimes(id channel) {
    NSMutableArray *out = [NSMutableArray array];
    if (SKK_keyframeCount(channel) <= 0) return out;
    SEL firstSel = NSSelectorFromString(@"getFirstKeyframeTime:curveDoubleValue:");
    SEL afterSel = NSSelectorFromString(@"getKeyframeAfterTime:time:curveDoubleValue:");
    if (![channel respondsToSelector:firstSel] || ![channel respondsToSelector:afterSel]) return out;
    @try {
        CMTime t = {0, 0, 0, 0};
        double v = 0;
        if (!((BOOL (*)(id, SEL, CMTime *, double *))objc_msgSend)(channel, firstSel, &t, &v)) return out;
        [out addObject:[NSValue valueWithBytes:&t objCType:@encode(CMTime)]];
        for (int guard = 0; guard < 100000; guard++) {
            CMTime next = {0, 0, 0, 0};
            if (!((BOOL (*)(id, SEL, CMTime, CMTime *, double *))objc_msgSend)(channel, afterSel, t, &next, &v)) break;
            if (SpliceKit_secondsFromTime(next) <= SpliceKit_secondsFromTime(t)) break;
            [out addObject:[NSValue valueWithBytes:&next objCType:@encode(CMTime)]];
            t = next;
        }
    } @catch (NSException *e) {}
    return out;
}

// Remove every keyframe of a channel, bracketed by operationBegin / operationEnd on op
// (the channel, or the compound point channel) as Final Cut Pro's own keyframe removal
// is: without the bracket the removal is not recorded for undo and the render keeps
// drawing the old animation.
static BOOL SKK_removeAllKeyframesOn(id ch, id op) {
    if (SKK_keyframeCount(ch) <= 0) return YES;
    SKK_operation(op, YES);
    @try {
        SpliceKit_removeChannelKeyframes(ch);
    } @finally {
        SKK_operation(op, NO);
    }
    return SKK_keyframeCount(ch) <= 0;
}

static CMTime SKK_timeFromValue(NSValue *v) {
    CMTime t = {0, 0, 0, 0};
    [v getValue:&t];
    return t;
}

// The keyframes of one axis of a target, in timeline seconds and inspector units.
static NSArray<NSDictionary *> *SKK_describeKeyframes(SKKClip *c, SKKTarget *t, NSUInteger axisIndex) {
    NSMutableArray *out = [NSMutableArray array];
    id ch = t.channels[axisIndex];
    double half = SKK_frameSeconds(c) / 2.0;
    for (NSValue *v in SKK_keyframeTimes(ch)) {
        CMTime lt = SKK_timeFromValue(v);
        double raw = 0;
        double value = SKK_valueAt(t, axisIndex, lt, &raw);
        double secs = SKK_timelineSecondsForLocal(c, lt);
        NSMutableDictionary *k = [@{
            @"time": SKK_round(secs, 4),
            @"value": SKK_round(value, 4),
            @"raw": SKK_round(raw, 6),
            @"interpolation": SKK_interpolationForSpeed(SKK_speedAt(ch, lt)),
        } mutableCopy];
        if (secs < c.start - half || secs > c.end + half) k[@"outsideClip"] = @YES;
        [out addObject:k];
    }
    return out;
}

// property -> {unit, keyframes, value now} for each axis of a target ("scale" reports both).
static NSArray<NSDictionary *> *SKK_describeTarget(SKKClip *c, SKKTarget *t) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSUInteger i = 0; i < t.channels.count; i++) {
        NSString *name = @(t.property->name);
        if (t.channels.count > 1) name = [NSString stringWithFormat:@"%@%@", name, [t.axes[i] uppercaseString]];
        NSArray *keys = SKK_describeKeyframes(c, t, i);
        NSMutableDictionary *d = [@{@"property": name, @"unit": @(t.property->unit),
                                    @"keyframeCount": @(keys.count), @"keyframes": keys} mutableCopy];
        if (keys.count == 0) {
            double raw = 0;
            d[@"value"] = SKK_round(SKK_valueAt(t, i, SKK_localTimeForFrame(c, 0), &raw), 4);
        }
        [out addObject:d];
    }
    return out;
}

static NSDictionary *SKK_clipSummary(SKKClip *c) {
    return @{@"handle": c.handle ?: @"", @"name": c.name ?: @"", @"class": NSStringFromClass([c.clip class]) ?: @"",
             @"start": SKK_round(c.start, 4), @"end": SKK_round(c.end, 4),
             @"frameDuration": SKK_round(SKK_frameSeconds(c), 6)};
}

#pragma mark - Undo scope

BOOL SpliceKit_keyframeActionBegin(id clip, NSString *name) {
    SEL sel = NSSelectorFromString(@"actionBegin:animationHint:deferUpdates:");
    if (!clip || ![clip respondsToSelector:sel]) return NO;
    @try {
        ((void (*)(id, SEL, id, id, BOOL))objc_msgSend)(clip, sel, name, nil, YES);
        return YES;
    } @catch (NSException *e) {
        SpliceKit_log(@"[Keyframes] actionBegin \"%@\" threw: %@", name, e.reason);
        return NO;
    }
}

void SpliceKit_keyframeActionEnd(id clip, NSString *name) {
    SEL sel = NSSelectorFromString(@"actionEnd:save:error:");
    if (!clip || ![clip respondsToSelector:sel]) return;
    @try {
        NSError *err = nil;
        ((BOOL (*)(id, SEL, id, BOOL, NSError **))objc_msgSend)(clip, sel, name, YES, &err);
        if (err) SpliceKit_log(@"[Keyframes] actionEnd \"%@\": %@", name, err.localizedDescription);
    } @catch (NSException *e) {
        SpliceKit_log(@"[Keyframes] actionEnd \"%@\" threw: %@", name, e.reason);
    }
}

static void SKK_aboutToModify(id stack) {
    @try {
        SEL sel = NSSelectorFromString(@"aboutToModifyEffectStack");
        if ([stack respondsToSelector:sel]) ((void (*)(id, SEL))objc_msgSend)(stack, sel);
    } @catch (NSException *e) {}
}

#pragma mark - Shared with the audio handlers

// The clip by handle and where it plays on the timeline. Main thread.
id SpliceKit_keyframeResolveClip(NSString *handle, double *outStart, double *outEnd, double *outFrame, NSString **outError) {
    SKKClip *c = SKK_resolveClip(handle, outError);
    if (!c) return nil;
    if (outStart) *outStart = c.start;
    if (outEnd) *outEnd = c.end;
    if (outFrame) *outFrame = SKK_frameSeconds(c);
    return c.clip;
}

// Timeline seconds of every volume keyframe the clip has now (empty when none).
NSArray<NSNumber *> *SpliceKit_keyframeVolumeKeyframeTimes(NSString *handle, NSString **outError) {
    SKKClip *c = SKK_resolveClip(handle, outError);
    if (!c) return nil;
    SKKTarget *t = SKK_targetFor(c, SKK_propertyNamed(@"volume"), NO, NULL);
    NSMutableArray *out = [NSMutableArray array];
    if (!t || t.channels.count == 0) return out;
    for (NSValue *v in SKK_keyframeTimes(t.channels.firstObject)) {
        [out addObject:@(SKK_timelineSecondsForLocal(c, SKK_timeFromValue(v)))];
    }
    return out;
}

// Writes linear-gain volume keyframes (timeline seconds -> dB) on a clip's volume
// channel. Caller holds the undo scope; main thread. Returns how many were written.
NSUInteger SpliceKit_keyframeWriteVolumePoints(NSString *handle, NSArray<NSDictionary *> *points, NSString **outError) {
    SKKClip *c = SKK_resolveClip(handle, outError);
    if (!c) return 0;
    const SKKProperty *p = SKK_propertyNamed(@"volume");
    SKKTarget *t = SKK_targetFor(c, p, YES, outError);
    if (!t) return 0;
    SKK_aboutToModify(t.stack);
    NSUInteger n = 0;
    for (NSDictionary *pt in points) {
        int64_t frame = SKK_frameIndex(c, [pt[@"time"] doubleValue]);
        if (SKK_writeKeyframe(t, SKK_localTimeForFrame(c, frame), [pt[@"db"] doubleValue])) n++;
    }
    return n;
}

// The clip's volume in dB at each timeline second (its curve before any change).
NSArray<NSNumber *> *SpliceKit_keyframeVolumeAtTimes(NSString *handle, NSArray<NSNumber *> *times, NSString **outError) {
    SKKClip *c = SKK_resolveClip(handle, outError);
    if (!c) return nil;
    SKKTarget *t = SKK_targetFor(c, SKK_propertyNamed(@"volume"), NO, outError);
    if (!t || t.channels.count == 0) return nil;
    NSMutableArray *out = [NSMutableArray array];
    for (NSNumber *s in times) {
        double raw = 0;
        [out addObject:@(SKK_valueAt(t, 0, SKK_localTimeForFrame(c, SKK_frameIndex(c, s.doubleValue)), &raw))];
    }
    return out;
}

#pragma mark - keyframes.set

static NSArray *SKK_parseKeyframes(id raw, const SKKProperty *p, NSString **outError) {
    if (![raw isKindOfClass:[NSArray class]] || [(NSArray *)raw count] == 0) {
        *outError = @"keyframes must be a non-empty array of {time, value, interpolation?}";
        return nil;
    }
    NSSet *interps = [NSSet setWithArray:@[@"linear", @"smooth", @"hold", @"ease_in", @"ease_out"]];
    NSMutableArray *out = [NSMutableArray array];
    NSUInteger i = 0;
    for (id k in (NSArray *)raw) {
        if (![k isKindOfClass:[NSDictionary class]]) {
            *outError = [NSString stringWithFormat:@"keyframes[%lu] is not an object {time, value, interpolation?}", (unsigned long)i];
            return nil;
        }
        id time = k[@"time"], value = k[@"value"];
        if (![time isKindOfClass:[NSNumber class]] || ![value isKindOfClass:[NSNumber class]]) {
            *outError = [NSString stringWithFormat:@"keyframes[%lu] needs a numeric time (timeline seconds) and value", (unsigned long)i];
            return nil;
        }
        NSString *err = SKK_valueRangeError(p, [value doubleValue]);
        if (err) { *outError = [NSString stringWithFormat:@"keyframes[%lu]: %@", (unsigned long)i, err]; return nil; }
        NSString *interp = @"linear";
        id ri = k[@"interpolation"] ?: k[@"ease"] ?: k[@"interp"];
        if ([ri isKindOfClass:[NSString class]] && [(NSString *)ri length]) {
            interp = [[(NSString *)ri lowercaseString] stringByReplacingOccurrencesOfString:@"-" withString:@"_"];
            interp = [interp stringByReplacingOccurrencesOfString:@" " withString:@"_"];
            if ([interp isEqualToString:@"ease"] || [interp isEqualToString:@"bezier"] || [interp isEqualToString:@"ease_in_out"]) interp = @"smooth";
            if ([interp isEqualToString:@"easein"]) interp = @"ease_in";
            if ([interp isEqualToString:@"easeout"]) interp = @"ease_out";
            if ([interp isEqualToString:@"constant"] || [interp isEqualToString:@"step"]) interp = @"hold";
            if (![interps containsObject:interp]) {
                *outError = [NSString stringWithFormat:@"keyframes[%lu].interpolation '%@' is not one of linear, smooth, hold, ease_in, ease_out",
                             (unsigned long)i, ri];
                return nil;
            }
        }
        [out addObject:@{@"time": time, @"value": value, @"interpolation": interp}];
        i++;
    }
    return out;
}

NSDictionary *SpliceKit_handleKeyframesSet(NSDictionary *params) {
    const SKKProperty *p = SKK_propertyNamed(params[@"property"]);
    if (!p) {
        return @{@"error": [NSString stringWithFormat:@"Unknown property '%@'. Accepted: %@",
                            params[@"property"] ?: @"", SKK_propertyNamesList()]};
    }
    NSString *parseError = nil;
    NSArray *requested = SKK_parseKeyframes(params[@"keyframes"], p, &parseError);
    if (!requested) return @{@"error": parseError};
    BOOL replace = params[@"replace"] ? [params[@"replace"] boolValue] : YES;
    BOOL dryRun = [params[@"dryRun"] boolValue];
    NSString *undoName = [NSString stringWithFormat:@"Keyframe %@", @(p->name)];

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            NSString *err = nil;
            SKKClip *c = SKK_resolveClip(params[@"handle"], &err);
            if (!c) { result = @{@"error": err}; return; }

            // Plan: snap to the frame grid, refuse times outside the clip, last wins on a tie.
            double half = SKK_frameSeconds(c) / 2.0;
            NSMutableDictionary<NSNumber *, NSDictionary *> *byFrame = [NSMutableDictionary dictionary];
            NSUInteger merged = 0;
            for (NSDictionary *k in requested) {
                double t = [k[@"time"] doubleValue];
                if (t < c.start - half || t > c.end + half) {
                    result = @{@"error": [NSString stringWithFormat:
                        @"keyframe time %.3f s is outside the clip (%@ plays %.3f-%.3f s on the timeline); times are timeline seconds",
                        t, c.name.length ? c.name : c.handle, c.start, c.end]};
                    return;
                }
                NSNumber *frame = @(MAX(0, SKK_frameIndex(c, t)));
                if (byFrame[frame]) merged++;
                byFrame[frame] = k;
            }
            NSArray *frames = [[byFrame allKeys] sortedArrayUsingSelector:@selector(compare:)];
            NSMutableArray *plan = [NSMutableArray array];
            for (NSNumber *f in frames) {
                NSDictionary *k = byFrame[f];
                [plan addObject:@{@"frame": f, @"time": SKK_round(SKK_timelineSecondsForFrame(c, f.longLongValue), 4),
                                  @"requestedTime": k[@"time"], @"value": k[@"value"],
                                  @"interpolation": k[@"interpolation"]}];
            }

            NSMutableDictionary *out = [@{@"clip": SKK_clipSummary(c), @"property": @(p->name), @"unit": @(p->unit),
                                          @"replace": @(replace), @"planned": plan} mutableCopy];
            if (merged) out[@"note"] = [NSString stringWithFormat:@"%lu keyframe(s) fell on the same frame as another; the later one was kept", (unsigned long)merged];
            if (dryRun) { out[@"status"] = @"dry_run"; result = out; return; }

            BOOL opened = SpliceKit_keyframeActionBegin(c.clip, undoName);
            NSUInteger removed = 0, written = 0, holds = 0, eased = 0;
            NSMutableArray *failures = [NSMutableArray array];
            SKKTarget *t = nil;
            @try {
                t = SKK_targetFor(c, p, YES, &err);
                if (!t) { result = @{@"error": err}; return; }
                SKK_aboutToModify(t.stack);
                if (replace) {
                    for (id ch in t.channels) {
                        NSInteger n = SKK_keyframeCount(ch);
                        if (n <= 0) continue;
                        if (SKK_removeAllKeyframesOn(ch, t.compound ?: ch)) removed += (NSUInteger)n;
                    }
                }
                for (NSDictionary *k in plan) {
                    CMTime lt = SKK_localTimeForFrame(c, [k[@"frame"] longLongValue]);
                    if (SKK_writeKeyframe(t, lt, [k[@"value"] doubleValue])) written++;
                    else [failures addObject:k[@"time"]];
                }
                // Holds: the same value again one frame before the next keyframe.
                NSMutableArray *holdFrames = [NSMutableArray array];
                for (NSUInteger i = 0; i + 1 < plan.count; i++) {
                    if (![plan[i][@"interpolation"] isEqualToString:@"hold"]) continue;
                    int64_t next = [plan[i + 1][@"frame"] longLongValue];
                    if (next - [plan[i][@"frame"] longLongValue] < 2) continue;
                    if (SKK_writeKeyframe(t, SKK_localTimeForFrame(c, next - 1), [plan[i][@"value"] doubleValue])) {
                        holds++;
                        [holdFrames addObject:@(next - 1)];
                    }
                }
                // Easing on each written keyframe (the segment that leaves it). A position or
                // anchor keyframe is written on X, Y and Z together, so every axis of the
                // point gets the same easing (otherwise the untouched axes keep FCP's default).
                NSMutableArray *easeChannels = [NSMutableArray arrayWithArray:t.channels];
                if (SKK_isPixelProperty(p) && t.compound) {
                    for (NSString *axis in @[@"xChannel", @"yChannel", @"zChannel"]) {
                        id ch = SKK_send(t.compound, axis);
                        if (ch && ![easeChannels containsObject:ch]) [easeChannels addObject:ch];
                    }
                }
                for (NSDictionary *k in plan) {
                    unsigned int speed = SKK_speedForInterpolation(k[@"interpolation"]);
                    CMTime lt = SKK_localTimeForFrame(c, [k[@"frame"] longLongValue]);
                    BOOL any = NO;
                    for (id ch in easeChannels) any = SKK_setSpeed(ch, lt, speed) || any;
                    if (any && speed != 1) eased++;
                }
                // The extra keyframe of a hold is a straight one-frame step to the next value.
                for (NSNumber *frame in holdFrames) {
                    CMTime lt = SKK_localTimeForFrame(c, frame.longLongValue);
                    for (id ch in easeChannels) SKK_setSpeed(ch, lt, 1);
                }
            } @finally {
                if (opened) SpliceKit_keyframeActionEnd(c.clip, undoName);
            }

            out[@"status"] = written == plan.count ? @"ok" : (written ? @"partial" : @"failed");
            out[@"undoName"] = undoName;
            out[@"undoRegistered"] = @(opened);
            out[@"keyframesWritten"] = @(written);
            if (holds) out[@"holdKeyframesAdded"] = @(holds);
            if (eased) out[@"easedKeyframes"] = @(eased);
            out[@"keyframesRemoved"] = @(removed);
            if (failures.count) out[@"failedTimes"] = failures;
            out[@"effectClass"] = t.effect ? NSStringFromClass([t.effect class]) : (p->group == SKKGroupVolume ? @"audio effect stack" : @"none");
            out[@"readBack"] = SKK_describeTarget(c, t);
            result = out;
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception writing keyframes: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Setting keyframes failed (the main thread did not answer)"};
}

#pragma mark - keyframes.get

NSDictionary *SpliceKit_handleKeyframesGet(NSDictionary *params) {
    NSString *name = [params[@"property"] isKindOfClass:[NSString class]] ? params[@"property"] : @"";
    BOOL all = name.length == 0 || [name.lowercaseString isEqualToString:@"all"];
    const SKKProperty *only = all ? NULL : SKK_propertyNamed(name);
    if (!all && !only) {
        return @{@"error": [NSString stringWithFormat:@"Unknown property '%@'. Accepted: %@ (or leave it empty for every keyframed one)",
                            name, SKK_propertyNamesList()]};
    }
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            NSString *err = nil;
            SKKClip *c = SKK_resolveClip(params[@"handle"], &err);
            if (!c) { result = @{@"error": err}; return; }
            NSMutableArray *props = [NSMutableArray array];
            for (size_t i = 0; i < kSKKPropertyCount; i++) {
                const SKKProperty *p = &kSKKProperties[i];
                if (only && p != only) continue;
                if (all && strcmp(p->name, "scale") == 0) continue;   // scaleX and scaleY cover it
                SKKTarget *t = SKK_targetFor(c, p, NO, NULL);
                if (!t || t.channels.count == 0) {
                    if (only) [props addObject:@{@"property": @(p->name), @"unit": @(p->unit), @"keyframeCount": @0,
                                                 @"keyframes": @[], @"note": @"this clip has no such parameter yet (nothing keyframed)"}];
                    continue;
                }
                for (NSDictionary *d in SKK_describeTarget(c, t)) {
                    if (all && [d[@"keyframeCount"] integerValue] == 0) continue;
                    [props addObject:d];
                }
            }
            result = @{@"clip": SKK_clipSummary(c), @"properties": props};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception reading keyframes: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Reading keyframes failed (the main thread did not answer)"};
}

#pragma mark - keyframes.clear

NSDictionary *SpliceKit_handleKeyframesClear(NSDictionary *params) {
    NSString *name = [params[@"property"] isKindOfClass:[NSString class]] ? params[@"property"] : @"";
    BOOL all = [name.lowercaseString isEqualToString:@"all"];
    const SKKProperty *only = all ? NULL : SKK_propertyNamed(name);
    if (!all && !only) {
        NSString *what = name.length ? [NSString stringWithFormat:@"Unknown property '%@'", name] : @"property is required";
        return @{@"error": [NSString stringWithFormat:@"%@: one of %@, or \"all\"", what, SKK_propertyNamesList()]};
    }
    NSString *undoName = all ? @"Clear Keyframes" : [NSString stringWithFormat:@"Clear %@ Keyframes", @(only->name)];
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            NSString *err = nil;
            SKKClip *c = SKK_resolveClip(params[@"handle"], &err);
            if (!c) { result = @{@"error": err}; return; }
            NSMutableArray *targets = [NSMutableArray array];
            for (size_t i = 0; i < kSKKPropertyCount; i++) {
                const SKKProperty *p = &kSKKProperties[i];
                if (only && p != only) continue;
                if (all && strcmp(p->name, "scale") == 0) continue;
                SKKTarget *t = SKK_targetFor(c, p, NO, NULL);
                if (t && t.channels.count) [targets addObject:t];
            }
            // Position and anchor are written as a point (X, Y and Z together): their Z
            // keyframes go with them.
            NSMutableArray *zChannels = [NSMutableArray array];
            for (SKKTarget *t in targets) {
                if (!SKK_isPixelProperty(t.property)) continue;
                id z = SKK_send(t.compound, @"zChannel");
                if (z && ![zChannels containsObject:z] && SKK_keyframeCount(z) > 0) [zChannels addObject:z];
            }
            NSUInteger total = 0;
            for (SKKTarget *t in targets) for (id ch in t.channels) total += (NSUInteger)MAX(0, SKK_keyframeCount(ch));
            for (id z in zChannels) total += (NSUInteger)MAX(0, SKK_keyframeCount(z));
            NSMutableArray *cleared = [NSMutableArray array];
            BOOL opened = NO;
            if (total > 0) {
                opened = SpliceKit_keyframeActionBegin(c.clip, undoName);
                @try {
                    // Count every channel first: removing one axis of a point can take the
                    // other axes' keyframes with it, so each row reports what was there.
                    NSMutableArray *rows = [NSMutableArray array];   // {channel, name, op, count}
                    for (SKKTarget *t in targets) {
                        for (NSUInteger i = 0; i < t.channels.count; i++) {
                            NSString *pname = @(t.property->name);
                            if (t.channels.count > 1) pname = [pname stringByAppendingString:[t.axes[i] uppercaseString]];
                            NSInteger n = SKK_keyframeCount(t.channels[i]);
                            if (n <= 0) continue;
                            [rows addObject:@[t.channels[i], pname, t.compound ?: t.channels[i], @(n), t.stack ?: [NSNull null]]];
                        }
                    }
                    for (id z in zChannels) {
                        [rows addObject:@[z, @"z (position / anchor)", z, @(SKK_keyframeCount(z)), [NSNull null]]];
                    }
                    for (NSArray *row in rows) {
                        if (row[4] != [NSNull null]) SKK_aboutToModify(row[4]);
                    }
                    for (NSArray *row in rows) {
                        id ch = row[0];
                        NSInteger n = [row[3] integerValue];
                        BOOL ok = YES;
                        if (SKK_keyframeCount(ch) > 0) ok = SKK_removeAllKeyframesOn(ch, row[2]);
                        ok = ok && SKK_keyframeCount(ch) <= 0;
                        [cleared addObject:@{@"property": row[1], @"keyframesRemoved": @(ok ? n : 0), @"ok": @(ok)}];
                    }
                } @finally {
                    if (opened) SpliceKit_keyframeActionEnd(c.clip, undoName);
                }
            }
            NSMutableArray *after = [NSMutableArray array];
            for (SKKTarget *t in targets) [after addObjectsFromArray:SKK_describeTarget(c, t)];
            result = @{@"status": @"ok", @"clip": SKK_clipSummary(c), @"property": all ? @"all" : @(only->name),
                       @"cleared": cleared, @"keyframesRemoved": @(total),
                       @"undoName": total ? undoName : [NSNull null], @"undoRegistered": @(opened),
                       @"after": after,
                       @"note": total ? @"each parameter now holds one value (the value at its first keyframe or the playhead, as Final Cut Pro keeps it)"
                                      : @"nothing was keyframed; nothing changed"};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception clearing keyframes: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Clearing keyframes failed (the main thread did not answer)"};
}
