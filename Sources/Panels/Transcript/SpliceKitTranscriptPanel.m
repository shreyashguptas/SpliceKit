//
//  SpliceKitTranscriptPanel.m
//  Text-based video editing — think Premiere Pro's text panel but inside FCP.
//
//  This creates a floating panel that transcribes all clips on the timeline,
//  then lets you edit the video by editing the text. Delete a word and the
//  corresponding video segment gets blade'd and removed. Drag words to reorder
//  clips. Click a word to jump the playhead there.
//
//  Supports multiple transcription engines:
//  - Parakeet v3: NVIDIA's TDT 0.6B model via FluidAudio, 25 languages, runs on-device
//  - Parakeet v2: English-optimized variant
//  - Apple Speech: SFSpeechRecognizer, slower but handles some edge cases better
//  - FCP Native: FCP's built-in AASpeechAnalyzer
//
//  The panel also detects silences between words and shows them as [...] markers.
//  You can batch-delete all silences to tighten up the edit.
//

#import "SpliceKitTranscriptPanel.h"
#import "SpliceKitTranscriptDiagnostics.h"
#import "SpliceKit.h"
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import "SpliceKitTranscriptPanel+Private.h"
#import "SpliceKitTranscriptPlacement.h"
#import "SpliceKitWindows.h"
#import "SpliceKitDockedPanels.h"
#import "SpliceKitServerInternal.h"

// FCP doesn't link against Speech.framework, so we load it at runtime.
// This avoids a hard dependency — if the framework isn't available (unlikely
// on macOS, but still), we just fall back to other engines.
Class SFSpeechRecognizerClass = nil;
Class SFSpeechURLRecognitionRequestClass = nil;

void SpliceKitTranscript_loadSpeechFramework(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSBundle *speechBundle = [NSBundle bundleWithPath:
            @"/System/Library/Frameworks/Speech.framework"];
        if ([speechBundle load]) {
            SFSpeechRecognizerClass = objc_getClass("SFSpeechRecognizer");
            SFSpeechURLRecognitionRequestClass = objc_getClass("SFSpeechURLRecognitionRequest");
            SpliceKit_log(@"[Transcript] Speech.framework loaded: recognizer=%@, request=%@",
                          SFSpeechRecognizerClass, SFSpeechURLRecognitionRequestClass);
        } else {
            SpliceKit_log(@"[Transcript] ERROR: Failed to load Speech.framework");
        }
    });
}

// macOS 26+ check for speaker diarization support
BOOL SpliceKitTranscript_isSpeakerDiarizationAvailable(void) {
    NSOperatingSystemVersion v = [[NSProcessInfo processInfo] operatingSystemVersion];
    // macOS 26 (Darwin 25.x) added SFSpeechRecognitionRequest.addsSpeakerAttribution
    return v.majorVersion >= 26;
}

#pragma mark - Timecode Formatting

NSString *SpliceKitTranscript_timecodeFromSeconds(double seconds, double fps) {
    if (fps <= 0) fps = 24;
    if (seconds < 0) seconds = 0;
    int totalFrames = (int)(seconds * fps + 0.5);
    int fpsInt = (int)(fps + 0.5);
    if (fpsInt <= 0) fpsInt = 24;
    int frames = totalFrames % fpsInt;
    int totalSecs = totalFrames / fpsInt;
    int secs = totalSecs % 60;
    int mins = (totalSecs / 60) % 60;
    int hours = totalSecs / 3600;
    return [NSString stringWithFormat:@"%02d:%02d:%02d:%02d", hours, mins, secs, frames];
}

#pragma mark - SpliceKitTranscriptWord

@implementation SpliceKitTranscriptWord

- (instancetype)init {
    self = [super init];
    if (self) {
        _speaker = @"Unknown";
    }
    return self;
}

- (double)endTime {
    return _startTime + _duration;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"Word[%lu]: \"%@\" %.2f-%.2f (conf:%.0f%% speaker:%@)",
            (unsigned long)_wordIndex, _text, _startTime, self.endTime, _confidence * 100, _speaker];
}

@end

#pragma mark - SpliceKitTranscriptSilence

@implementation SpliceKitTranscriptSilence

- (NSString *)description {
    return [NSString stringWithFormat:@"Silence: %.2f-%.2f (%.2fs) after word %lu",
            _startTime, _endTime, _duration, (unsigned long)_afterWordIndex];
}

@end

static NSDictionary *SpliceKitTranscript_wordToDictionary(SpliceKitTranscriptWord *word) {
    if (!word) return @{};
    return @{
        @"index": @(word.wordIndex),
        @"text": word.text ?: @"",
        @"startTime": @(word.startTime),
        @"duration": @(word.duration),
        @"endTime": @(word.endTime),
        @"confidence": @(word.confidence),
        @"speaker": word.speaker ?: @"Unknown",
        @"clipHandle": word.clipHandle ?: @"",
        @"clipTimelineStart": @(word.clipTimelineStart),
        @"sourceMediaOffset": @(word.sourceMediaOffset),
        @"sourceMediaTime": @(word.sourceMediaTime),
        @"sourceMediaPath": word.sourceMediaPath ?: @"",
    };
}

static SpliceKitTranscriptWord *SpliceKitTranscript_wordFromDictionary(NSDictionary *dict) {
    if (![dict isKindOfClass:[NSDictionary class]]) return nil;
    SpliceKitTranscriptWord *word = [[SpliceKitTranscriptWord alloc] init];
    word.text = dict[@"text"] ?: @"";
    word.startTime = [dict[@"startTime"] doubleValue];
    word.duration = [dict[@"duration"] doubleValue];
    word.endTime = [dict[@"endTime"] doubleValue];
    if (word.endTime <= word.startTime) word.endTime = word.startTime + word.duration;
    word.confidence = [dict[@"confidence"] doubleValue];
    word.wordIndex = [dict[@"index"] unsignedIntegerValue];
    NSString *spk = dict[@"speaker"] ?: @"Unknown";
    if (spk.length <= 3 && [spk hasPrefix:@"S"]) {
        spk = [NSString stringWithFormat:@"Speaker %@", [spk substringFromIndex:1]];
    }
    word.speaker = spk;
    word.clipHandle = dict[@"clipHandle"];
    word.clipTimelineStart = [dict[@"clipTimelineStart"] doubleValue];
    word.sourceMediaOffset = [dict[@"sourceMediaOffset"] doubleValue];
    word.sourceMediaTime = [dict[@"sourceMediaTime"] doubleValue];
    word.sourceMediaPath = dict[@"sourceMediaPath"];
    return word;
}

static NSDictionary *SpliceKitTranscript_silenceToDictionary(SpliceKitTranscriptSilence *silence) {
    if (!silence) return @{};
    return @{
        @"startTime": @(silence.startTime),
        @"endTime": @(silence.endTime),
        @"duration": @(silence.duration),
        @"afterWordIndex": @(silence.afterWordIndex),
    };
}

static SpliceKitTranscriptSilence *SpliceKitTranscript_silenceFromDictionary(NSDictionary *dict) {
    if (![dict isKindOfClass:[NSDictionary class]]) return nil;
    SpliceKitTranscriptSilence *silence = [[SpliceKitTranscriptSilence alloc] init];
    silence.startTime = [dict[@"startTime"] doubleValue];
    silence.endTime = [dict[@"endTime"] doubleValue];
    silence.duration = [dict[@"duration"] doubleValue];
    silence.afterWordIndex = [dict[@"afterWordIndex"] unsignedIntegerValue];
    return silence;
}

#pragma mark - Forward Declarations

NSPasteboardType const SpliceKitTranscriptWordDragType = @"com.splicekit.transcript.words";

// We attach custom attributes to spans of text in the NSTextView so we can
// figure out what the user clicked on or selected. Each word, silence marker,
// and speaker label gets tagged with its index into our data model.
NSString *const FCPAttrItemType = @"FCPItemType";
NSString *const FCPAttrWordIndex = @"FCPWordIndex";
NSString *const FCPAttrSilenceIndex = @"FCPSilenceIndex";
NSString *const FCPAttrSpeakerName = @"FCPSpeakerName";
NSString *const FCPAttrSegmentStartIndex = @"FCPSegmentStartIndex";
NSString *const FCPAttrSegmentEndIndex = @"FCPSegmentEndIndex";

#pragma mark - SpliceKitTranscriptPanel Private
//
// Same CMTime struct trick as in SpliceKitServerInternal.h — we define our own copy
// so we can read struct return values from objc_msgSend without linking CoreMedia.
//

@implementation SpliceKitTranscriptPanel

NSString * const SpliceKitTranscriptVisibilityDidChangeNotification =
    @"SpliceKitTranscriptVisibilityDidChangeNotification";

#pragma mark - Singleton

+ (instancetype)sharedPanel {
    static SpliceKitTranscriptPanel *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[SpliceKitTranscriptPanel alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _status = SpliceKitTranscriptStatusIdle;
        _mutableWords = [NSMutableArray array];
        _sourceWords = [NSMutableArray array];
        _mutableSilences = [NSMutableArray array];
        _pendingTranscriptions = [NSMutableArray array];
        _searchResultRanges = [NSMutableArray array];
        _currentSearchIndex = -1;
        _currentFilter = @"all";
        _silenceThreshold = 0.3; // 300ms default
        _frameRate = 24.0;
        // Whisper large-v3 by default: the most accurate engine. It falls back to Parakeet
        // v3 (fast, labels speakers) when the Whisper helper is not installed. The engine
        // picked in the dropdown is remembered across launches (see -saveEngineChoice).
        _engine = SpliceKitTranscriptEngineWhisper;
        _whisperModel = @"large-v3"; // large-v3 = highest quality, large-v3-turbo = faster
        _parakeetModelVersion = @"v3"; // v3 = multilingual, v2 = English-optimized
        // Word edges refined from the audio after every run (tests/test_word_aligner.py:
        // a 0.15 s median edge error comes down to the 20 ms guard).
        _alignment = @"refine";
        _sourceSpeechWithoutWords = [NSMutableArray array];
        [self loadSavedEngineChoice];
        _lastPlayheadHighlightRange = NSMakeRange(NSNotFound, 0);

        [[NSNotificationCenter defaultCenter]
            addObserverForName:NSApplicationWillTerminateNotification
            object:nil queue:nil usingBlock:^(NSNotification *note) {
                [self stopPlayheadTimer];
                [self.panel orderOut:nil];
            }];
    }
    return self;
}

#pragma mark - Panel Visibility

// The Transcript Editor's place in FCP's main window (SpliceKitDockedPanels.h).
static NSString * const kTranscriptDockID = @"SpliceKitTranscriptEditor";

- (void)preparePanel {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{
            [self preparePanel];
        });
        return;
    }

    [self setupPanelIfNeeded];
    [self restorePersistedStateForCurrentSequenceIfNeeded];
}

// Moves the editor into FCP's main window. NO, with the editor back in its own window,
// when the main window has nowhere to dock it.
- (BOOL)showDocked {
    if (self.panel.contentView == self.editorView) {
        self.panel.contentView = [[NSView alloc] initWithFrame:self.editorView.frame];
    }
    if (SpliceKit_dockShowView(kTranscriptDockID, @"Transcript Editor", self.editorView, NSMakeSize(360, 300))) {
        [self.panel orderOut:nil];
        return YES;
    }
    self.panel.contentView = self.editorView;
    return NO;
}

- (void)showPanel {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{
            [self showPanel];
        });
        return;
    }

    [self preparePanel];
    if (![self showDocked]) SpliceKit_presentToolWindow(self.panel);
    if (self.status == SpliceKitTranscriptStatusReady && self.mutableWords.count > 0) {
        [self startPlayheadTimer];
    }
    [self postVisibilityChange:YES];
}

- (void)hidePanel {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{
            [self hidePanel];
        });
        return;
    }

    SpliceKit_dockHide(kTranscriptDockID);
    [self.panel orderOut:nil];
    [self postVisibilityChange:NO];
}

- (BOOL)isVisible {
    return SpliceKit_dockIsShown(kTranscriptDockID) || self.panel.isVisible;
}

- (void)refreshEngineControls {
    SpliceKit_executeOnMainThread(^{
        [self selectEnginePopupForCurrentEngine];
        if (self.speakerDetectionCheckbox) [self updateSpeakerCheckboxState];
    });
}

static NSString * const kTranscriptEngineDefaultsKey = @"SpliceKitTranscriptEngine";
static NSString * const kTranscriptWhisperModelDefaultsKey = @"SpliceKitTranscriptWhisperModel";
static NSString * const kTranscriptParakeetModelDefaultsKey = @"SpliceKitTranscriptParakeetModel";

- (void)loadSavedEngineChoice {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSString *engine = [defaults stringForKey:kTranscriptEngineDefaultsKey];
    if ([engine isEqualToString:@"fcpNative"]) self.engine = SpliceKitTranscriptEngineFCPNative;
    else if ([engine isEqualToString:@"appleSpeech"]) self.engine = SpliceKitTranscriptEngineAppleSpeech;
    else if ([engine isEqualToString:@"parakeet"]) self.engine = SpliceKitTranscriptEngineParakeet;
    else if ([engine isEqualToString:@"whisper"]) self.engine = SpliceKitTranscriptEngineWhisper;
    NSString *whisper = [defaults stringForKey:kTranscriptWhisperModelDefaultsKey];
    if ([whisper isEqualToString:@"large-v3"] || [whisper isEqualToString:@"large-v3-turbo"]) self.whisperModel = whisper;
    NSString *parakeet = [defaults stringForKey:kTranscriptParakeetModelDefaultsKey];
    if ([parakeet isEqualToString:@"v2"] || [parakeet isEqualToString:@"v3"]) self.parakeetModelVersion = parakeet;
}

// Called when the user picks an engine in the dropdown. An engine set over MCP
// (transcript.setEngine) is not saved, so automation never changes the user's choice.
- (void)saveEngineChoice {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setObject:[self engineIdentifier] forKey:kTranscriptEngineDefaultsKey];
    [defaults setObject:self.whisperModel ?: @"large-v3" forKey:kTranscriptWhisperModelDefaultsKey];
    [defaults setObject:self.parakeetModelVersion ?: @"v3" forKey:kTranscriptParakeetModelDefaultsKey];
}

- (NSString *)engineIdentifier {
    switch (self.engine) {
        case SpliceKitTranscriptEngineFCPNative:   return @"fcpNative";
        case SpliceKitTranscriptEngineAppleSpeech: return @"appleSpeech";
        case SpliceKitTranscriptEngineParakeet:    return @"parakeet";
        case SpliceKitTranscriptEngineWhisper:     return @"whisper";
    }
    return @"parakeet";
}

// The toolbar button's lit state follows this, so it also goes dark when the
// window is closed with its close button or minimized, not only via the toggle.
- (void)postVisibilityChange:(BOOL)visible {
    [[NSNotificationCenter defaultCenter] postNotificationName:SpliceKitTranscriptVisibilityDidChangeNotification
                                                        object:self
                                                      userInfo:@{@"visible": @(visible)}];
}

- (void)windowWillClose:(NSNotification *)notification {
    // Don't stop timer — user may reopen and expect sync
    [self postVisibilityChange:NO];
}

- (void)windowDidMiniaturize:(NSNotification *)notification {
    [self postVisibilityChange:NO];
}

- (void)windowDidDeminiaturize:(NSNotification *)notification {
    [self postVisibilityChange:YES];
}

- (void)focusSearchField {
    if (!SpliceKit_dockIsShown(kTranscriptDockID)) [self.panel makeKeyAndOrderFront:nil];
    [self.searchField.window makeFirstResponder:self.searchField];
}

- (id)currentSequence {
    __block id sequence = nil;
    SpliceKit_executeOnMainThread(^{
        id timeline = SpliceKit_getActiveTimelineModule();
        if ([timeline respondsToSelector:@selector(sequence)]) {
            sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
        }
    });
    return sequence;
}

- (void)ensurePersistedStateLoaded {
    if (self.status == SpliceKitTranscriptStatusTranscribing) return;
    // A file transcript (transcript.open with fileURL) belongs to no sequence.
    // Checking it against the open timeline treated it as stale and wiped it:
    // with no project open every getState emptied the words the run had just
    // produced, so file mode reported idle with 0 words and no error.
    if (self.sourceFilePath.length > 0) return;

    // Check if the current sequence matches what we have in memory.
    // If the sequence changed (project switch), we need to restore/clear even if words exist.
    id sequence = [self currentSequence];

    // No sequence (empty timeline or no project) — clear stale data
    if (!sequence && self.mutableWords.count > 0) {
        @synchronized (self.mutableWords) {
            [self.mutableWords removeAllObjects];
            [self.sourceWords removeAllObjects];
        }
        [self.mutableSilences removeAllObjects];
        self.fullText = nil;
        self.status = SpliceKitTranscriptStatusIdle;
        [self forgetAlignment];
        self.lastRestoredSequenceKey = nil;
        if (self.panel) {
            [self rebuildTextView];
            self.deleteSilencesButton.enabled = NO;
            [self updateStatusUI:@"No project open. Open a project and tap Transcribe."];
        }
        return;
    }

    if (sequence) {
        // The open project's own key, not the one a saved file recorded: a project
        // with nothing saved yet must still read as a different project.
        NSString *currentKey = SpliceKit_sequenceIdentity(sequence)[@"cacheKey"];

        // If we have words in memory, check they belong to the current sequence.
        // After restart lastRestoredSequenceKey is nil — always validate in that case.
        if (self.mutableWords.count > 0) {
            BOOL keyMismatch = NO;
            if (self.lastRestoredSequenceKey.length == 0) {
                // After restart: we have words but don't know which sequence they're from.
                // Trigger a restore which will load the correct data for this sequence.
                keyMismatch = YES;
            } else if (currentKey.length > 0 && ![self.lastRestoredSequenceKey isEqualToString:currentKey]) {
                keyMismatch = YES;
            }
            if (keyMismatch) {
                [self restorePersistedStateForCurrentSequenceIfNeeded];
                return;
            }
            return; // Words are loaded and match current sequence
        }
    }

    // No words in memory — try to restore from persistence
    [self restorePersistedStateForCurrentSequenceIfNeeded];
}

- (void)leaveFileMode {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{ [self leaveFileMode]; });
        return;
    }
    if (self.sourceFilePath.length == 0) return;
    self.sourceFilePath = nil;
    @synchronized (self.mutableWords) {
        [self.mutableWords removeAllObjects];
        [self.sourceWords removeAllObjects];
    }
    [self.mutableSilences removeAllObjects];
    self.fullText = nil;
    [self forgetAlignment];
    self.lastRestoredSequenceKey = nil;
    if (self.status != SpliceKitTranscriptStatusTranscribing) {
        self.status = SpliceKitTranscriptStatusIdle;
        self.errorMessage = nil;
    }
    if (self.panel) [self rebuildTextView];
}

- (NSDictionary *)transcriptPersistenceSection {
    NSMutableArray *wordDicts = [NSMutableArray array];
    @synchronized (self.mutableWords) {
        for (SpliceKitTranscriptWord *word in self.mutableWords) {
            [wordDicts addObject:SpliceKitTranscript_wordToDictionary(word)];
        }
    }

    NSMutableArray *sourceWordDicts = [NSMutableArray array];
    @synchronized (self.mutableWords) {
        for (SpliceKitTranscriptWord *word in self.sourceWords) {
            [sourceWordDicts addObject:SpliceKitTranscript_wordToDictionary(word)];
        }
    }

    NSMutableArray *silenceDicts = [NSMutableArray array];
    for (SpliceKitTranscriptSilence *silence in self.mutableSilences) {
        [silenceDicts addObject:SpliceKitTranscript_silenceToDictionary(silence)];
    }

    NSMutableDictionary *section = [@{
        @"status": @"ready",
        @"formatVersion": @2,
        @"frameRate": @(self.frameRate),
        @"silenceThreshold": @(self.silenceThreshold),
        @"speakerDetectionEnabled": @(self.speakerDetectionEnabled),
        @"words": wordDicts,
        // Every transcribed word with its place in its media file; "words" is where they
        // played on the timeline when this was saved. Older files have only "words".
        @"sourceWords": sourceWordDicts,
        @"silences": silenceDicts,
    } mutableCopy];

    section[@"engine"] = [self engineIdentifier];
    if (self.engine == SpliceKitTranscriptEngineParakeet) {
        section[@"parakeetModel"] = self.parakeetModelVersion ?: @"v3";
    } else if (self.engine == SpliceKitTranscriptEngineWhisper) {
        section[@"whisperModel"] = self.whisperModel ?: @"large-v3";
    }
    // How the words were made (word-edge refinement, verbatim) and the voiced spans with
    // no words, in source time.
    if (self.alignmentReport) section[@"alignment"] = self.alignmentReport;
    section[@"speechWithoutWords"] = [self speechWithoutWordsSourceDictionaries];
    if (self.fullText.length > 0) {
        section[@"text"] = self.fullText;
    }
    return section;
}

- (void)persistTranscriptStateForCurrentSequence {
    if (self.suppressPersistenceWrites || self.mutableWords.count == 0) return;
    // A file transcript is not this sequence's; saving it there would restore it
    // as the timeline's transcript the next time the project is opened.
    if (self.sourceFilePath.length > 0) return;

    id sequence = [self currentSequence];
    if (!sequence) return;

    NSMutableDictionary *state = [[SpliceKit_loadSequenceState(sequence) mutableCopy] ?: [NSMutableDictionary dictionary] mutableCopy];
    state[@"transcript"] = [self transcriptPersistenceSection];

    NSError *error = nil;
    if (!SpliceKit_saveSequenceState(sequence, state, &error) && error) {
        SpliceKit_log(@"[Transcript] Failed to persist transcript state: %@", error.localizedDescription);
    }
}

- (void)restorePersistedStateForCurrentSequenceIfNeeded {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{
            [self restorePersistedStateForCurrentSequenceIfNeeded];
        });
        return;
    }

    if (self.sourceFilePath.length > 0) return;  // file mode: see ensurePersistedStateLoaded

    id sequence = [self currentSequence];
    if (!sequence) return;

    NSDictionary *state = SpliceKit_loadSequenceState(sequence);
    NSDictionary *transcript = [state[@"transcript"] isKindOfClass:[NSDictionary class]] ? state[@"transcript"] : nil;
    NSArray *wordDicts = [transcript[@"words"] isKindOfClass:[NSArray class]] ? transcript[@"words"] : nil;
    NSString *engineName = [transcript[@"engine"] isKindOfClass:[NSString class]] ? transcript[@"engine"] : nil;
    NSInteger formatVersion = [transcript[@"formatVersion"] respondsToSelector:@selector(integerValue)]
        ? [transcript[@"formatVersion"] integerValue] : 0;

    // Check if the sequence changed — if so, clear stale transcript from previous project
    NSString *sequenceKey = SpliceKit_sequenceIdentity(sequence)[@"cacheKey"];
    if (sequenceKey.length > 0 &&
        self.lastRestoredSequenceKey.length > 0 &&
        ![self.lastRestoredSequenceKey isEqualToString:sequenceKey]) {
        // Sequence changed — clear old transcript data
        @synchronized (self.mutableWords) {
            [self.mutableWords removeAllObjects];
            [self.sourceWords removeAllObjects];
        }
        [self.mutableSilences removeAllObjects];
        self.fullText = nil;
        self.status = SpliceKitTranscriptStatusIdle;
        [self forgetAlignment];
        self.lastRestoredSequenceKey = sequenceKey;
        if (self.panel) {
            [self rebuildTextView];
            self.deleteSilencesButton.enabled = NO;
            [self updateStatusUI:@"Project changed. Tap Refresh to transcribe."];
        }
    }

    if (!transcript || wordDicts.count == 0) return;

    // Older FCP Native transcripts stored source-relative word times, which causes
    // playback highlighting to jump between clips after restoring cached state.
    if ([engineName isEqualToString:@"fcpNative"] && formatVersion < 2) {
        NSMutableDictionary *mutableState = [state mutableCopy] ?: [NSMutableDictionary dictionary];
        [mutableState removeObjectForKey:@"transcript"];
        SpliceKit_saveSequenceState(sequence, mutableState, nil);

        @synchronized (self.mutableWords) {
            [self.mutableWords removeAllObjects];
            [self.sourceWords removeAllObjects];
        }
        [self.mutableSilences removeAllObjects];
        self.fullText = nil;
        self.status = SpliceKitTranscriptStatusIdle;
        self.errorMessage = nil;
        [self forgetAlignment];
        self.lastRestoredSequenceKey = sequenceKey;

        if (self.panel) {
            [self rebuildTextView];
            self.deleteSilencesButton.enabled = NO;
            [self updateStatusUI:@"Transcript needs refresh after update. Tap Refresh to rebuild."];
        }
        return;
    }

    if (sequenceKey.length > 0 &&
        [self.lastRestoredSequenceKey isEqualToString:sequenceKey] &&
        self.mutableWords.count > 0) {
        return;
    }

    self.suppressPersistenceWrites = YES;
    @synchronized (self.mutableWords) {
        [self.mutableWords removeAllObjects];
        [self.sourceWords removeAllObjects];
        for (NSDictionary *wordDict in wordDicts) {
            SpliceKitTranscriptWord *word = SpliceKitTranscript_wordFromDictionary(wordDict);
            if (word) [self.mutableWords addObject:word];
        }
        [self.mutableWords sortUsingComparator:^NSComparisonResult(SpliceKitTranscriptWord *a, SpliceKitTranscriptWord *b) {
            if (a.startTime < b.startTime) return NSOrderedAscending;
            if (a.startTime > b.startTime) return NSOrderedDescending;
            return NSOrderedSame;
        }];
        for (NSUInteger i = 0; i < self.mutableWords.count; i++) {
            self.mutableWords[i].wordIndex = i;
        }
        NSArray *sourceDicts = [transcript[@"sourceWords"] isKindOfClass:[NSArray class]] ? transcript[@"sourceWords"] : nil;
        for (NSDictionary *wordDict in sourceDicts) {
            SpliceKitTranscriptWord *word = SpliceKitTranscript_wordFromDictionary(wordDict);
            if (word) [self.sourceWords addObject:word];
        }
        // A file saved before sourceWords: its words are the transcribed words (the ones it
        // had already cut are gone).
        if (self.sourceWords.count == 0) [self adoptWordsAsSourceWords];
    }

    [self.mutableSilences removeAllObjects];
    NSArray *silenceDicts = [transcript[@"silences"] isKindOfClass:[NSArray class]] ? transcript[@"silences"] : nil;
    for (NSDictionary *silenceDict in silenceDicts) {
        SpliceKitTranscriptSilence *silence = SpliceKitTranscript_silenceFromDictionary(silenceDict);
        if (silence) [self.mutableSilences addObject:silence];
    }
    if (self.mutableSilences.count == 0) {
        [self detectSilences];
    }

    // The saved transcript's engine is a record of what made it, not a choice: restoring
    // it used to switch the panel to that engine, so every project transcribed before
    // stayed on its old engine whatever the dropdown default or the user's pick was.
    if (transcript[@"frameRate"]) {
        self.frameRate = [transcript[@"frameRate"] doubleValue];
        self.frameRateKnown = YES;
    }
    if (transcript[@"silenceThreshold"]) self.silenceThreshold = [transcript[@"silenceThreshold"] doubleValue];
    self.speakerDetectionEnabled = [transcript[@"speakerDetectionEnabled"] boolValue];
    self.fullText = [transcript[@"text"] isKindOfClass:[NSString class]] ? transcript[@"text"] : nil;
    self.alignmentReport = [transcript[@"alignment"] isKindOfClass:[NSDictionary class]] ? transcript[@"alignment"] : nil;
    [self restoreSpeechWithoutWordsFromDictionaries:transcript[@"speechWithoutWords"]];
    self.status = SpliceKitTranscriptStatusReady;
    self.errorMessage = nil;
    self.lastRestoredSequenceKey = sequenceKey;

    // The saved times are where the words played when the file was written. The timeline
    // may have been edited since (an undo, an edit made with the transcript closed, a clip
    // removed), so the words are placed on the timeline as it is now.
    self.placedTimelineSignature = nil;
    [self placeWordsFromTimeline];

    if (self.panel) {
        [self updateSpeakerCheckboxState];
        [self selectEnginePopupForCurrentEngine];
        self.speakerDetectionCheckbox.state = self.speakerDetectionEnabled ? NSControlStateValueOn : NSControlStateValueOff;
        [self rebuildTextView];
        self.deleteSilencesButton.enabled = (self.mutableSilences.count > 0);
        [self updateStatusUI:[NSString stringWithFormat:@"%lu words, %lu pauses (restored)",
            (unsigned long)self.mutableWords.count, (unsigned long)self.mutableSilences.count]];
    }

    self.suppressPersistenceWrites = NO;
}

- (void)clearTranscript {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{ [self clearTranscript]; });
        return;
    }

    @synchronized (self.mutableWords) {
        [self.mutableWords removeAllObjects];
        [self.sourceWords removeAllObjects];
    }
    [self.mutableSilences removeAllObjects];
    self.fullText = nil;
    self.status = SpliceKitTranscriptStatusIdle;
    self.errorMessage = nil;
    [self forgetAlignment];
    self.lastRestoredSequenceKey = nil;

    // Remove persisted transcript for current sequence
    id sequence = [self currentSequence];
    if (sequence) {
        NSMutableDictionary *state = [[SpliceKit_loadSequenceState(sequence) mutableCopy] ?: [NSMutableDictionary dictionary] mutableCopy];
        [state removeObjectForKey:@"transcript"];
        NSError *error = nil;
        SpliceKit_saveSequenceState(sequence, state, &error);
    }

    if (self.panel) {
        [self rebuildTextView];
        self.deleteSilencesButton.enabled = NO;
        [self updateStatusUI:@"Transcript cleared."];
    }

    SpliceKit_log(@"[Transcript] Transcript cleared");
}

#pragma mark - Search

- (void)controlTextDidChange:(NSNotification *)notification {
    if (notification.object == self.searchField) {
        self.currentSearchQuery = self.searchField.stringValue;
        // Reset filter to All when typing in search
        if (self.currentSearchQuery.length > 0 && ![self.currentFilter isEqualToString:@"all"]) {
            self.currentFilter = @"all";
            [self.filterPopup selectItemWithTitle:@"All"];
        }
        [self performSearchHighlighting];
    }
}

- (void)performSearchHighlighting {
    [self.searchResultRanges removeAllObjects];
    self.currentSearchIndex = -1;

    NSTextStorage *storage = self.textView.textStorage;
    NSRange fullRange = NSMakeRange(0, storage.length);
    if (fullRange.length == 0) {
        [self updateSearchResultsUI];
        return;
    }

    // Clear previous search highlighting
    self.suppressTextViewCallbacks = YES;
    [storage removeAttribute:NSBackgroundColorAttributeName range:fullRange];

    NSString *query = self.currentSearchQuery;
    BOOL filterPauses = [self.currentFilter isEqualToString:@"pauses"];
    BOOL filterLowConf = [self.currentFilter isEqualToString:@"lowConfidence"];

    if (filterPauses) {
        // Highlight all silence markers
        for (SpliceKitTranscriptSilence *silence in self.mutableSilences) {
            if (silence.textRange.location + silence.textRange.length <= storage.length) {
                [self.searchResultRanges addObject:[NSValue valueWithRange:silence.textRange]];
                [storage addAttribute:NSBackgroundColorAttributeName
                                value:[NSColor colorWithCalibratedRed:0.9 green:0.7 blue:0.2 alpha:0.5]
                                range:silence.textRange];
            }
        }
    } else if (filterLowConf) {
        // Highlight low confidence words
        @synchronized (self.mutableWords) {
            for (SpliceKitTranscriptWord *word in self.mutableWords) {
                if (word.confidence < 0.5 && word.textRange.location + word.textRange.length <= storage.length) {
                    [self.searchResultRanges addObject:[NSValue valueWithRange:word.textRange]];
                    [storage addAttribute:NSBackgroundColorAttributeName
                                    value:[NSColor colorWithCalibratedRed:0.9 green:0.5 blue:0.2 alpha:0.4]
                                    range:word.textRange];
                }
            }
        }
    } else if (query.length > 0) {
        // Text search
        NSString *text = [storage string];
        NSRange searchRange = NSMakeRange(0, text.length);
        NSStringCompareOptions options = NSCaseInsensitiveSearch;

        while (searchRange.location < text.length) {
            NSRange foundRange = [text rangeOfString:query options:options range:searchRange];
            if (foundRange.location == NSNotFound) break;

            [self.searchResultRanges addObject:[NSValue valueWithRange:foundRange]];
            [storage addAttribute:NSBackgroundColorAttributeName
                            value:[NSColor colorWithCalibratedRed:0.9 green:0.7 blue:0.2 alpha:0.4]
                            range:foundRange];

            searchRange.location = NSMaxRange(foundRange);
            searchRange.length = text.length - searchRange.location;
        }
    }

    self.suppressTextViewCallbacks = NO;

    if (self.searchResultRanges.count > 0) {
        self.currentSearchIndex = 0;
        [self scrollToCurrentSearchResult];
    }

    [self updateSearchResultsUI];
}

- (void)scrollToCurrentSearchResult {
    if (self.currentSearchIndex < 0 || self.currentSearchIndex >= (NSInteger)self.searchResultRanges.count) return;

    NSRange range = self.searchResultRanges[self.currentSearchIndex].rangeValue;

    // Highlight current result more prominently
    NSTextStorage *storage = self.textView.textStorage;
    self.suppressTextViewCallbacks = YES;

    // Reset all to standard highlight color
    for (NSValue *rv in self.searchResultRanges) {
        NSRange r = rv.rangeValue;
        if (r.location + r.length <= storage.length) {
            [storage addAttribute:NSBackgroundColorAttributeName
                            value:[NSColor colorWithCalibratedRed:0.9 green:0.7 blue:0.2 alpha:0.4]
                            range:r];
        }
    }

    // Highlight current with brighter color
    if (range.location + range.length <= storage.length) {
        [storage addAttribute:NSBackgroundColorAttributeName
                        value:[NSColor colorWithCalibratedRed:1.0 green:0.8 blue:0.2 alpha:0.7]
                        range:range];
    }

    self.suppressTextViewCallbacks = NO;

    // Scroll to visible
    [self.textView scrollRangeToVisible:range];

    [self updateSearchResultsUI];
}

- (void)updateSearchResultsUI {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSUInteger total = self.searchResultRanges.count;
        if (total > 0) {
            self.resultCountLabel.stringValue = [NSString stringWithFormat:@"%ld/%lu",
                (long)(self.currentSearchIndex + 1), (unsigned long)total];
            self.prevResultButton.enabled = YES;
            self.nextResultButton.enabled = YES;
            self.deleteResultsButton.enabled = YES;
        } else {
            self.resultCountLabel.stringValue = @"";
            self.prevResultButton.enabled = NO;
            self.nextResultButton.enabled = NO;
            self.deleteResultsButton.enabled = (self.currentSearchQuery.length > 0 ||
                                                ![self.currentFilter isEqualToString:@"all"]);
        }
    });
}

- (NSDictionary *)searchTranscript:(NSString *)query {
    [self ensurePersistedStateLoaded];
    [self refreshWordPositionsIfTimelineChanged];

    if (!query || query.length == 0) {
        return @{@"error": @"Query cannot be empty"};
    }

    NSMutableArray *results = [NSMutableArray array];

    // Check for special keywords
    if ([[query lowercaseString] isEqualToString:@"pauses"] ||
        [[query lowercaseString] isEqualToString:@"silences"]) {
        for (SpliceKitTranscriptSilence *silence in self.mutableSilences) {
            [results addObject:@{
                @"type": @"silence",
                @"startTime": @(silence.startTime),
                @"endTime": @(silence.endTime),
                @"duration": @(silence.duration),
                @"afterWordIndex": @(silence.afterWordIndex)
            }];
        }
        return @{@"query": query, @"resultCount": @(results.count), @"results": results};
    }

    // Text search through words
    @synchronized (self.mutableWords) {
        for (SpliceKitTranscriptWord *word in self.mutableWords) {
            if ([word.text rangeOfString:query options:NSCaseInsensitiveSearch].location != NSNotFound) {
                [results addObject:@{
                    @"type": @"word",
                    @"index": @(word.wordIndex),
                    @"text": word.text,
                    @"startTime": @(word.startTime),
                    @"endTime": @(word.endTime),
                    @"confidence": @(word.confidence),
                    @"speaker": word.speaker ?: @"Unknown"
                }];
            }
        }
    }

    // Also update the UI search
    dispatch_async(dispatch_get_main_queue(), ^{
        self.searchField.stringValue = query;
        self.currentSearchQuery = query;
        [self performSearchHighlighting];
    });

    return @{@"query": query, @"resultCount": @(results.count), @"results": results};
}

#pragma mark - Transcribe Timeline
//
// Main entry point for transcription. Walks the primary storyline plus any
// anchored (connected) clips, extracts the source media URL, and feeds it to
// the selected engine. All clips are processed in a single batch so the model
// only loads once.
//

- (void)transcribeTimeline {
    SpliceKit_log(@"[Transcript] Starting timeline transcription%@",
        self.primaryStorylineOnly ? @" (primary storyline only)" : @"");

    // Back to timeline mode: this run's words belong to the open sequence.
    [self beginRun];
    self.sourceFilePath = nil;
    self.skippedSources = nil;
    self.completedTranscriptions = 0;
    self.totalTranscriptions = 0;
    self.progressFraction = 0;
    self.progressMessage = @"Analyzing timeline";
    self.transcriptionStartDate = [NSDate date];
    self.status = SpliceKitTranscriptStatusTranscribing;
    self.errorMessage = nil;

    dispatch_async(dispatch_get_main_queue(), ^{
        self.status = SpliceKitTranscriptStatusTranscribing;
        self.errorMessage = nil;
        [self updateStatusUI:@"Analyzing timeline..."];
        self.spinner.hidden = NO;
        [self.spinner startAnimation:nil];
        self.progressBar.hidden = NO;
        self.progressBar.indeterminate = YES;
        [self.progressBar startAnimation:nil];
        self.refreshButton.enabled = NO;
        self.deleteSilencesButton.enabled = NO;
    });

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (self.engine != SpliceKitTranscriptEngineAppleSpeech) {
            // Only Apple Speech needs the speech recognition authorization
            [self performTimelineTranscription];
        } else {
            [self requestSpeechAuthorizationWithCompletion:^(BOOL authorized) {
                if (!authorized) {
                    // The authorization helper already set a specific error for a
                    // denial or restriction. Only the "framework never loaded" case
                    // reaches here without one, so don't overwrite the better message.
                    if (!objc_getClass("SFSpeechRecognizer")) {
                        [self setErrorState:@"Apple Speech framework not available. "
                                            "Use Parakeet or FCP Native engine instead."];
                    }
                    return;
                }
                [self performTimelineTranscription];
            }];
        }
    });
}

#pragma mark - Silence Detection

- (void)detectSilences {
    [self.mutableSilences removeAllObjects];

    @synchronized (self.mutableWords) {
        if (self.mutableWords.count < 2) return;

        // Compute median word duration to detect silence absorption.
        // Some engines (especially Parakeet) extend a word's endTime through trailing
        // silence instead of leaving a gap, making pauses invisible to gap-only detection.
        NSMutableArray<NSNumber *> *durations = [NSMutableArray arrayWithCapacity:self.mutableWords.count];
        for (SpliceKitTranscriptWord *word in self.mutableWords) {
            [durations addObject:@(word.duration)];
        }
        [durations sortUsingSelector:@selector(compare:)];
        double medianDuration = [durations[durations.count / 2] doubleValue];
        // Use 75th percentile as a more robust estimate of "normal" word length
        double p75Duration = [durations[(NSUInteger)(durations.count * 0.75)] doubleValue];

        // Words longer than 2x the 75th percentile are suspicious — likely contain
        // absorbed silence. Previous threshold of MAX(3x median, 1.0) was too aggressive
        // and missed pauses absorbed into 0.5-0.9s words.
        double suspectThreshold = MAX(p75Duration * 2.0, self.silenceThreshold * 2.0);

        // Phase 1: Also compute start-to-start intervals to detect silence in engines
        // that produce contiguous timestamps (endTime[i] == startTime[i+1]) with no gaps.
        // A large start-to-start interval relative to typical speech rate implies a pause.
        NSMutableArray<NSNumber *> *intervals = [NSMutableArray arrayWithCapacity:self.mutableWords.count - 1];
        for (NSUInteger i = 0; i < self.mutableWords.count - 1; i++) {
            double interval = self.mutableWords[i + 1].startTime - self.mutableWords[i].startTime;
            if (interval > 0) [intervals addObject:@(interval)];
        }
        [intervals sortUsingSelector:@selector(compare:)];
        double medianInterval = intervals.count > 0 ? [intervals[intervals.count / 2] doubleValue] : 0;

        for (NSUInteger i = 0; i < self.mutableWords.count - 1; i++) {
            SpliceKitTranscriptWord *current = self.mutableWords[i];
            SpliceKitTranscriptWord *next = self.mutableWords[i + 1];
            BOOL silenceAdded = NO;

            // Standard inter-word gap detection
            double gap = next.startTime - current.endTime;
            if (gap >= self.silenceThreshold) {
                SpliceKitTranscriptSilence *silence = [[SpliceKitTranscriptSilence alloc] init];
                silence.startTime = current.endTime;
                silence.endTime = next.startTime;
                silence.duration = gap;
                silence.afterWordIndex = i;
                [self.mutableSilences addObject:silence];
                silenceAdded = YES;
            }

            // Intra-word silence detection: if a word is suspiciously long, the tail
            // portion beyond a typical word duration is likely absorbed silence.
            if (!silenceAdded && current.duration >= suspectThreshold) {
                double estimatedSpeechEnd = current.startTime + medianDuration;
                double intraGap = current.endTime - estimatedSpeechEnd;
                if (intraGap >= self.silenceThreshold) {
                    SpliceKitTranscriptSilence *silence = [[SpliceKitTranscriptSilence alloc] init];
                    silence.startTime = estimatedSpeechEnd;
                    silence.endTime = current.endTime;
                    silence.duration = intraGap;
                    silence.afterWordIndex = i;
                    [self.mutableSilences addObject:silence];
                    silenceAdded = YES;
                }
            }

            // Phase 2: Start-to-start interval detection for contiguous-timestamp engines.
            // If gap was 0 (no inter-word gap) and no intra-word silence was found,
            // check if the interval between word starts is abnormally long.
            if (!silenceAdded && medianInterval > 0) {
                double interval = next.startTime - current.startTime;
                // An interval > 2.5x median with duration >= threshold indicates a pause
                // absorbed into contiguous timing
                if (interval > medianInterval * 2.5 && interval - medianDuration >= self.silenceThreshold) {
                    double silenceStart = current.startTime + medianDuration;
                    double silenceDuration = next.startTime - silenceStart;
                    if (silenceDuration >= self.silenceThreshold) {
                        SpliceKitTranscriptSilence *silence = [[SpliceKitTranscriptSilence alloc] init];
                        silence.startTime = silenceStart;
                        silence.endTime = next.startTime;
                        silence.duration = silenceDuration;
                        silence.afterWordIndex = i;
                        [self.mutableSilences addObject:silence];
                    }
                }
            }
        }

        // Check last word too
        SpliceKitTranscriptWord *lastWord = self.mutableWords.lastObject;
        if (lastWord.duration >= suspectThreshold) {
            double estimatedSpeechEnd = lastWord.startTime + medianDuration;
            double intraGap = lastWord.endTime - estimatedSpeechEnd;
            if (intraGap >= self.silenceThreshold) {
                SpliceKitTranscriptSilence *silence = [[SpliceKitTranscriptSilence alloc] init];
                silence.startTime = estimatedSpeechEnd;
                silence.endTime = lastWord.endTime;
                silence.duration = intraGap;
                silence.afterWordIndex = self.mutableWords.count - 1;
                [self.mutableSilences addObject:silence];
            }
        }

        // Sort by start time since intra-word silences may interleave with gap silences
        [self.mutableSilences sortUsingComparator:^NSComparisonResult(SpliceKitTranscriptSilence *a, SpliceKitTranscriptSilence *b) {
            return [@(a.startTime) compare:@(b.startTime)];
        }];
    }

    SpliceKit_log(@"[Transcript] Detected %lu silences (threshold: %.2fs, suspectThreshold: %.2fs)",
                  (unsigned long)self.mutableSilences.count, self.silenceThreshold,
                  self.silenceThreshold * 2.0);
}

- (void)redetectSilencesAndRefreshUI {
    [self detectSilences];
    dispatch_async(dispatch_get_main_queue(), ^{
        [self rebuildTextView];
        self.deleteSilencesButton.enabled = (self.mutableSilences.count > 0);
        [self updateStatusUI:[NSString stringWithFormat:@"%lu words, %lu pauses",
            (unsigned long)self.mutableWords.count, (unsigned long)self.mutableSilences.count]];
    });
}

#pragma mark - Speaker Assignment

- (void)assignSpeakers {
    // If speaker diarization provided real labels, keep them.
    // Fill gaps: short runs of "Unknown" between the same speaker inherit that speaker.
    // This is standard diarization cleanup — the diarizer often drops confidence on
    // 1-2 word fragments at sentence boundaries, creating noise in the display.
    // Users can always manually override via setSpeaker:forWordsFrom:count:.
    @synchronized (self.mutableWords) {
        NSUInteger count = self.mutableWords.count;
        if (count == 0) return;

        // Pass 1: fill empty/nil speakers with "Unknown"
        for (SpliceKitTranscriptWord *word in self.mutableWords) {
            if (!word.speaker || word.speaker.length == 0) {
                word.speaker = @"Unknown";
            }
        }

        // Pass 2: propagate known speakers to neighboring "Unknown" runs.
        // For each run of Unknown words, if the speakers before and after the run
        // are the same, assign that speaker to the entire run. If only one side
        // has a known speaker, use that. This merges fragments like:
        //   Speaker 1 | Unknown | Speaker 1  →  Speaker 1 | Speaker 1 | Speaker 1
        NSUInteger i = 0;
        while (i < count) {
            if ([self.mutableWords[i].speaker isEqualToString:@"Unknown"]) {
                // Find the end of this Unknown run
                NSUInteger runStart = i;
                while (i < count && [self.mutableWords[i].speaker isEqualToString:@"Unknown"]) {
                    i++;
                }
                NSUInteger runEnd = i; // exclusive
                NSUInteger runLen = runEnd - runStart;

                // Get speakers before and after the run
                NSString *before = (runStart > 0) ? self.mutableWords[runStart - 1].speaker : nil;
                NSString *after = (runEnd < count) ? self.mutableWords[runEnd].speaker : nil;
                BOOL beforeKnown = before && ![before isEqualToString:@"Unknown"];
                BOOL afterKnown = after && ![after isEqualToString:@"Unknown"];

                NSString *assign = nil;
                if (beforeKnown && afterKnown && [before isEqualToString:after]) {
                    // Same speaker on both sides — merge
                    assign = before;
                } else if (runLen <= 3) {
                    // Short run (1-3 words) — assign from whichever side is known
                    if (beforeKnown) assign = before;
                    else if (afterKnown) assign = after;
                }

                if (assign) {
                    for (NSUInteger j = runStart; j < runEnd; j++) {
                        self.mutableWords[j].speaker = assign;
                    }
                }
            } else {
                i++;
            }
        }
    }
}

- (void)setSpeaker:(NSString *)speaker forWordsFrom:(NSUInteger)startIndex count:(NSUInteger)count {
    [self ensurePersistedStateLoaded];

    @synchronized (self.mutableWords) {
        NSUInteger end = MIN(startIndex + count, self.mutableWords.count);
        for (NSUInteger i = startIndex; i < end; i++) {
            self.mutableWords[i].speaker = speaker;
            self.mutableWords[i].sourceWord.speaker = speaker;   // kept when the words are placed again
        }
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [self rebuildTextView];
    });
}

// Start a new run: stop a helper still working on the previous one (it may be
// stuck, e.g. waiting on a privacy prompt) and return this run's number.
- (NSUInteger)beginRun {
    NSUInteger generation = self.runGeneration + 1;
    self.runGeneration = generation;
    [self forgetAlignment];
    NSTask *previous = self.activeHelperTask;
    self.activeHelperTask = nil;
    @try {
        if (previous.isRunning) {
            SpliceKit_log(@"[Transcript] Stopping the previous transcriber (pid %d): a new run started",
                previous.processIdentifier);
            [previous terminate];
        }
    } @catch (__unused NSException *e) {
    }
    return generation;
}

// Why a media file cannot be transcribed, or nil when it can: missing, a folder,
// unreadable, or without an audio track (a screen recording). Both file mode and
// the timeline batch ask this first, so the reason reaches the caller instead of
// the helper failing on it.
+ (NSString *)audioProblemForFileAtPath:(NSString *)path {
    if (path.length == 0) return @"no file path";
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:path isDirectory:&isDir]) {
        // A dangling symlink (media on an unmounted volume) also lands here.
        NSString *dest = [fm destinationOfSymbolicLinkAtPath:path error:nil];
        if (dest.length) return [NSString stringWithFormat:@"file not found (link to %@, which is not reachable)", dest];
        return @"file not found";
    }
    if (isDir) return @"is a folder, not a media file";
    if (![fm isReadableFileAtPath:path]) return @"file is not readable (permissions)";
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
    @try {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        NSArray *audioTracks = [asset tracksWithMediaType:AVMediaTypeAudio];
        NSArray *allTracks = asset.tracks;
#pragma clang diagnostic pop
        // No tracks at all means AVFoundation could not parse it; let the helper
        // try (it has its own decoder) rather than refusing a file it may read.
        if (allTracks.count > 0 && audioTracks.count == 0) return @"no audio track";
    } @catch (__unused NSException *e) {
    }
    return nil;
}

- (void)transcribeFromURL:(NSURL *)audioURL
       timelineStart:(double)timelineStart
       trimStart:(double)trimStart
       trimDuration:(double)trimDuration {

    SpliceKit_log(@"[Transcript] Transcribing file: %@", audioURL.path);

    // File mode from here on: the persistence checks must not replace these words
    // with (or wipe them for) whatever timeline is open. Set synchronously so a
    // getState racing the main-queue block below already sees it.
    NSUInteger generation = [self beginRun];
    self.sourceFilePath = audioURL.path;
    self.skippedSources = nil;
    self.completedTranscriptions = 0;
    self.totalTranscriptions = 1;
    self.progressFraction = 0;
    self.progressMessage = @"Starting";
    self.transcriptionStartDate = [NSDate date];
    self.status = SpliceKitTranscriptStatusTranscribing;
    self.errorMessage = nil;
    @synchronized (self.mutableWords) {
        [self.mutableWords removeAllObjects];
        [self.sourceWords removeAllObjects];
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        [self.mutableSilences removeAllObjects];
        self.fullText = nil;
        [self rebuildTextView];
        self.status = SpliceKitTranscriptStatusTranscribing;
        self.errorMessage = nil;
        [self updateStatusUI:@"Transcribing audio file..."];
        self.spinner.hidden = NO;
        [self.spinner startAnimation:nil];
        self.progressBar.hidden = NO;
        self.progressBar.indeterminate = YES;
        [self.progressBar startAnimation:nil];
        self.refreshButton.enabled = NO;
        self.deleteSilencesButton.enabled = NO;
    });

    // Honour the selected engine. This path used to go straight to Apple Speech
    // whatever the dropdown said, so transcribing a file with Parakeet selected
    // silently ran a different engine — and failed outright on a Mac where
    // speech recognition was never authorised, which is every freshly installed
    // one. Parakeet needs no permission, so route it there when it is selected.
    if (self.engine == SpliceKitTranscriptEngineParakeet || self.engine == SpliceKitTranscriptEngineWhisper) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSString *problem = [SpliceKitTranscriptPanel audioProblemForFileAtPath:audioURL.path];
            if (problem) {
                [self setErrorState:[NSString stringWithFormat:@"Cannot transcribe %@: %@",
                    audioURL.path, problem]];
                return;
            }
            [self transcribeFileWithParakeet:audioURL timelineStart:timelineStart generation:generation];
        });
        return;
    }

    [self requestSpeechAuthorizationWithCompletion:^(BOOL authorized) {
        if (!authorized) {
            // Keep the specific reason the helper recorded; opening System Settings
            // is still the right next step, but it must not replace the message.
            [self openSpeechRecognitionSettings];
            if (!self.errorMessage) {
                [self setErrorState:@"Speech recognition not authorized. Opening System Settings..."];
            }
            return;
        }

        [self.mutableWords removeAllObjects];
        [self.sourceWords removeAllObjects];
        [self.mutableSilences removeAllObjects];

        [self transcribeAudioFile:audioURL
                    timelineStart:timelineStart
                        trimStart:trimStart
                     trimDuration:(trimDuration == HUGE_VAL ? 7200.0 : trimDuration)
                       clipHandle:nil
                       completion:^(NSArray<SpliceKitTranscriptWord *> *words, NSError *error) {
            if (!error) {
                @synchronized (self.mutableWords) {
                    [self.mutableWords addObjectsFromArray:words];
                    for (NSUInteger i = 0; i < self.mutableWords.count; i++) {
                        self.mutableWords[i].wordIndex = i;
                    }
                }
            }
            // Refine the word edges from the audio (unless alignment is "none"; nothing to
            // refine after an error), then finish on the main queue.
            [self refineWordEdgesForClips:nil then:^{
                if (error) {
                    [self setErrorState:[NSString stringWithFormat:@"Transcription error: %@",
                        error.localizedDescription]];
                } else {
                    [self detectSilences];
                    [self assignSpeakers];

                    self.status = SpliceKitTranscriptStatusReady;
                    // What this run transcribed, placed where the timeline plays it (and the
                    // timeline it was placed on, which edits check before cutting).
                    [self adoptWordsAsSourceWords];
                    [self placeWordsFromTimeline];
                    [self rebuildTextView];
                    [self startPlayheadTimer];
                    self.deleteSilencesButton.enabled = (self.mutableSilences.count > 0);

                    NSUInteger silenceCount = self.mutableSilences.count;
                    [self updateStatusUI:[NSString stringWithFormat:@"%lu words, %lu pauses",
                        (unsigned long)self.mutableWords.count, (unsigned long)silenceCount]];
                    [[NSNotificationCenter defaultCenter] postNotificationName:@"SpliceKitTranscriptDidComplete" object:self];
                }

                self.spinner.hidden = YES;
                [self.spinner stopAnimation:nil];
                self.progressBar.hidden = YES;
                self.refreshButton.enabled = YES;
            }];
        }];
    }];
}

#pragma mark - Timeline Editing Operations
//
// Low-level timeline manipulation. These methods blade, select, and delete segments
// by driving FCP's own editing commands through the responder chain. The sleeps
// between operations give FCP's undo system and layout engine time to catch up —
// without them, rapid-fire edits can desync the timeline state.
//

/// Blade at start, blade at end, select the segment in between, ripple delete it.
- (NSDictionary *)deleteTimelineRange:(double)deleteStart end:(double)deleteEnd {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) {
                result = @{@"error": @"No active timeline"};
                return;
            }

            NSString *problem = [self problemCuttingFrom:deleteStart to:deleteEnd timeline:timeline];
            if (problem) {
                result = @{@"error": problem};
                return;
            }
            [self clearSelectionAndRangeOfTimeline:timeline];

            // Blade at start
            [self setPlayheadToTime:deleteStart];
            [NSThread sleepForTimeInterval:0.02];

            SEL bladeSel = NSSelectorFromString(@"blade:");
            if ([timeline respondsToSelector:bladeSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(timeline, bladeSel, nil);
            }
            [NSThread sleepForTimeInterval:0.02];

            // Blade at end
            [self setPlayheadToTime:deleteEnd];
            [NSThread sleepForTimeInterval:0.02];

            if ([timeline respondsToSelector:bladeSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(timeline, bladeSel, nil);
            }
            [NSThread sleepForTimeInterval:0.02];

            // Select the storyline piece between the two blades
            double midPoint = (deleteStart + deleteEnd) / 2.0;
            [self setPlayheadToTime:midPoint];
            [NSThread sleepForTimeInterval:0.02];
            NSString *notSelected = [self selectPrimaryStorylinePieceFrom:deleteStart to:deleteEnd timeline:timeline];
            if (notSelected) {
                result = @{@"error": notSelected};
                return;
            }
            [NSThread sleepForTimeInterval:0.02];

            // Ripple delete it in FCP's override-connections mode (holding ` while pressing
            // Delete): clips connected to the removed piece, such as B-roll that starts over
            // a deleted word, stay on the timeline instead of going with it.
            SEL overrideOnSel = NSSelectorFromString(@"overrideConnectionsModeOn");
            SEL setOverrideSel = NSSelectorFromString(@"setOverrideConnections:");
            BOOL canOverride = [timeline respondsToSelector:overrideOnSel]
                && [timeline respondsToSelector:setOverrideSel];
            BOOL overrideWasOn = canOverride
                && ((BOOL (*)(id, SEL))objc_msgSend)(timeline, overrideOnSel);
            if (canOverride) ((void (*)(id, SEL, BOOL))objc_msgSend)(timeline, setOverrideSel, YES);
            @try {
                SEL deleteSel = NSSelectorFromString(@"delete:");
                if ([timeline respondsToSelector:deleteSel]) {
                    ((void (*)(id, SEL, id))objc_msgSend)(timeline, deleteSel, nil);
                }
            } @finally {
                if (canOverride) ((void (*)(id, SEL, BOOL))objc_msgSend)(timeline, setOverrideSel, overrideWasOn);
            }

            result = @{@"status": @"ok",
                       @"timeRange": @{@"start": @(deleteStart), @"end": @(deleteEnd)},
                       @"duration": @(deleteEnd - deleteStart)};

        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result;
}

// One frame of the open sequence, in seconds.
- (double)frameSecondsOfTimeline:(id)timeline {
    id sequence = [timeline respondsToSelector:@selector(sequence)]
        ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence)) : nil;
    double frame = sequence ? SpliceKit_secondsFromTime(SpliceKit_sequenceFrameDuration(sequence)) : 0;
    return frame > 0 ? frame : 1.0 / 24.0;
}

// Why start..end cannot be cut out as its own piece, or nil. Under one frame, both blades
// land on the same frame, no piece is made between them, and the piece after that edit
// (up to the next cut) would be the one deleted or moved.
- (NSString *)problemCuttingFrom:(double)start to:(double)end timeline:(id)timeline {
    double frame = [self frameSecondsOfTimeline:timeline];
    if (end - start < frame) {
        return [NSString stringWithFormat:@"%.3fs - %.3fs is shorter than one frame (%.3fs), so it cannot "
                                          @"be cut out on its own; include a neighbouring word", start, end, frame];
    }
    return nil;
}

// Blade cuts the selected clips when there are any (a B-roll clip the user clicked), and
// Delete removes an In/Out range rather than the selected piece when one is set. With
// neither, blade cuts the primary storyline and Delete removes the selected piece.
- (void)clearSelectionAndRangeOfTimeline:(id)timeline {
    SpliceKit_handleSelectionApply(timeline, @[], NULL);
    SEL clearRangeSel = NSSelectorFromString(@"clearRange:");
    if ([timeline respondsToSelector:clearRangeSel]) {
        ((void (*)(id, SEL, id))objc_msgSend)(timeline, clearRangeSel, nil);
    }
}

// Selects the primary storyline pieces that the two blades at start and end cut out (one,
// or several when the range spans an edit between clips), or says why not. FCP's Select
// Clip at Playhead takes a connected clip above the storyline when there is one, so a word
// or pause under B-roll deleted (or moved) the B-roll and left the words where they were.
// The pieces must run exactly from start to end (within a frame): when a blade did not
// cut (at a transition, say), the piece there is larger, and deleting it would take more
// than the words.
- (NSString *)selectPrimaryStorylinePieceFrom:(double)start to:(double)end timeline:(id)timeline {
    id sequence = [timeline respondsToSelector:@selector(sequence)]
        ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence)) : nil;
    id primary = [sequence respondsToSelector:@selector(primaryObject)]
        ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject)) : nil;
    NSArray *items = [primary respondsToSelector:@selector(containedItems)]
        ? ((id (*)(id, SEL))objc_msgSend)(primary, @selector(containedItems)) : nil;
    double tolerance = [self frameSecondsOfTimeline:timeline] + 0.001;
    Class transitionClass = objc_getClass("FFAnchoredTransition");

    NSMutableArray *pieces = [NSMutableArray array];
    double coveredTo = start;
    BOOL started = NO;
    for (id item in items) {
        if (transitionClass && [item isKindOfClass:transitionClass]) continue;
        double itemStart = 0, duration = 0;
        if (![self effectiveRangeForTimelineObject:item primaryObject:primary start:&itemStart duration:&duration]) continue;
        double itemEnd = itemStart + duration;
        if (itemEnd <= start + tolerance) continue;   // before the range
        if (itemStart >= end - tolerance) break;      // after it
        // Overlaps the range: it has to lie inside it and continue where the last one ended.
        if (fabs(itemStart - coveredTo) > tolerance || itemEnd > end + tolerance) {
            SpliceKit_log(@"[Transcript] Piece %.3f-%.3fs does not fit the cut %.3f-%.3fs",
                          itemStart, itemEnd, start, end);
            return [NSString stringWithFormat:@"The timeline could not be cut at %.2fs - %.2fs (a piece there "
                                              @"runs %.2fs - %.2fs), so nothing was deleted or moved",
                                              start, end, itemStart, itemEnd];
        }
        [pieces addObject:item];
        coveredTo = itemEnd;
        started = YES;
    }
    if (!started || fabs(coveredTo - end) > tolerance) {
        SpliceKit_log(@"[Transcript] No primary storyline pieces cover %.3f-%.3fs", start, end);
        return [NSString stringWithFormat:@"No primary storyline clip covers %.2fs - %.2fs", start, end];
    }
    return SpliceKit_handleSelectionApply(timeline, pieces, NULL)
        ? nil : @"Could not select the piece of the primary storyline to edit";
}

/// Deletes a contiguous range of words from both the timeline and our data model.
/// After the timeline edit, we remove the words from the array, re-index, and
/// resync timestamps from FCP's actual clip positions (since blade changes durations).
// Edits refused while a transcription runs. A run clears the word list partway through
// and fills it again at the end, and until then getState still lists the previous run's
// words. A move made in that window found no words ("Index out of range"); one made just
// before the clear cut the timeline by words that were about to be replaced.
- (NSDictionary *)refusalWhileTranscribing {
    if (self.status != SpliceKitTranscriptStatusTranscribing) return nil;
    return @{@"error": @"A transcription is running, so the transcript's words are about to be replaced. "
                       @"Wait until get_transcript shows Status: ready, then try again.",
             @"transcribing": @YES};
}

- (NSDictionary *)performEditAsOneUndoStep:(NSString *)name edit:(NSDictionary *(^)(void))edit {
    NSDictionary *busy = [self refusalWhileTranscribing];
    if (busy) return busy;

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        id timeline = nil;
        id sequence = nil;
        BOOL openedUndoGroup = NO;
        @try {
            timeline = SpliceKit_getActiveTimelineModule();
            if (timeline) {
                sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
                openedUndoGroup = SpliceKit_internalBeginEditGroupIfNeeded(sequence, name);
            }
            @try {
                result = edit();
            } @finally {
                if (openedUndoGroup) {
                    SpliceKit_internalEndEditGroupIfOpened(sequence, timeline, name, YES);
                }
            }
            if (result && !result[@"error"] && openedUndoGroup) {
                NSMutableDictionary *out = [result mutableCopy];
                out[@"undoStep"] = name;
                result = out;
            }
            // Closing the group can still change the timeline the words were placed on.
            if (openedUndoGroup) [self refreshWordPositionsIfTimelineChanged];
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Operation failed"};
}

// What an edit says about the words it took out of the transcript: the transcript is what
// the timeline plays after the cut, so a cut that also took most of a neighbouring word
// takes that word too, and says so.
static void SpliceKitTranscript_noteRemovedWords(NSMutableDictionary *result, NSUInteger asked,
                                                 NSUInteger before, NSUInteger after) {
    NSUInteger removed = before > after ? before - after : 0;
    result[@"wordsRemovedFromTranscript"] = @(removed);
    if (removed != asked) {
        result[@"note"] = [NSString stringWithFormat:
            @"The transcript now has %lu words fewer, not %lu: it lists the words as the timeline plays "
            @"them after the cut.", (unsigned long)removed, (unsigned long)asked];
    }
}

- (NSDictionary *)deleteWordsFromIndex:(NSUInteger)startIndex count:(NSUInteger)count {
    NSDictionary *refusal = [self refusalWhileTranscribing];
    if (refusal) return refusal;
    return [self deleteWordsFromIndex:startIndex count:count padMs:0 snap:nil];
}

// The quietest point known near `edge`, within ±window: the middle of the pause between
// the two words the edge separates (the point furthest from both), or of a detected
// silence there, kept inside the window. `edge` itself when neither reaches the window.
- (double)quietestPointNear:(double)edge window:(double)window
                    gapFrom:(double)gapStart to:(double)gapEnd {
    double best = edge;
    double bestDistance = INFINITY;
    NSMutableArray<NSArray<NSNumber *> *> *ranges = [NSMutableArray array];
    if (gapEnd > gapStart) [ranges addObject:@[@(gapStart), @(gapEnd)]];
    for (SpliceKitTranscriptSilence *silence in [self.mutableSilences copy]) {
        if (silence.endTime <= edge - window || silence.startTime >= edge + window) continue;
        [ranges addObject:@[@(silence.startTime), @(silence.endTime)]];
    }
    for (NSArray<NSNumber *> *range in ranges) {
        double lo = MAX(range[0].doubleValue, edge - window);
        double hi = MIN(range[1].doubleValue, edge + window);
        if (hi < lo) continue;
        double middle = (range[0].doubleValue + range[1].doubleValue) / 2.0;
        double point = MIN(MAX(middle, lo), hi);
        double distance = fabs(point - middle);   // 0 when the middle itself is in reach
        if (distance < bestDistance) { bestDistance = distance; best = point; }
    }
    return best;
}

- (NSDictionary *)deleteWordsFromIndex:(NSUInteger)startIndex count:(NSUInteger)count
                                 padMs:(double)padMs snap:(NSString *)snap {
    NSDictionary *refusal = [self refusalWhileTranscribing];
    if (refusal) return refusal;
    if (!(padMs >= 0) || padMs > 2000) {
        return @{@"error": @"padMs must be between 0 and 2000"};
    }
    BOOL snapToSilence = [snap isEqualToString:@"silence"];
    if (snap.length > 0 && !snapToSilence && ![snap isEqualToString:@"none"]) {
        return @{@"error": [NSString stringWithFormat:@"snap must be \"silence\" or \"none\", not \"%@\"", snap]};
    }
    [self ensurePersistedStateLoaded];
    refusal = [self refusalIfTimelineChanged];
    if (refusal) return refusal;

    @synchronized (self.mutableWords) {
        if (startIndex >= self.mutableWords.count) {
            return @{@"error": @"startIndex out of range"};
        }
        if (startIndex + count > self.mutableWords.count) {
            count = self.mutableWords.count - startIndex;
        }
    }

    SpliceKitTranscriptWord *firstWord = self.mutableWords[startIndex];
    SpliceKitTranscriptWord *lastWord = self.mutableWords[startIndex + count - 1];
    double deleteStart = firstWord.startTime;
    double deleteEnd = lastWord.endTime;

    // The words kept on either side: the neighbours in the list from the same media file
    // (a connected clip's words can sit between them in time order).
    SpliceKitTranscriptWord *before = nil, *after = nil;
    @synchronized (self.mutableWords) {
        for (NSInteger i = (NSInteger)startIndex - 1; i >= 0; i--) {
            SpliceKitTranscriptWord *w = self.mutableWords[(NSUInteger)i];
            if ((w.sourceMediaPath ?: @"").length == 0 || [w.sourceMediaPath isEqualToString:firstWord.sourceMediaPath ?: @""]) {
                before = w;
                break;
            }
        }
        for (NSUInteger i = startIndex + count; i < self.mutableWords.count; i++) {
            SpliceKitTranscriptWord *w = self.mutableWords[i];
            if ((w.sourceMediaPath ?: @"").length == 0 || [w.sourceMediaPath isEqualToString:lastWord.sourceMediaPath ?: @""]) {
                after = w;
                break;
            }
        }
    }
    double pad = padMs / 1000.0;
    if (snapToSilence) {
        double window = pad > 0 ? pad : 0.15;
        deleteStart = [self quietestPointNear:deleteStart window:window
                                      gapFrom:before ? before.endTime : deleteStart
                                           to:deleteStart];
        deleteEnd = [self quietestPointNear:deleteEnd window:window
                                    gapFrom:deleteEnd
                                         to:after ? after.startTime : deleteEnd];
        // Never into the kept words.
        if (before) deleteStart = MAX(deleteStart, MIN(before.endTime, firstWord.startTime));
        if (after) deleteEnd = MIN(deleteEnd, MAX(after.startTime, lastWord.endTime));
    }
    if (pad > 0) {
        if (before) deleteStart = MAX(deleteStart, before.endTime + pad);
        if (after) deleteEnd = MIN(deleteEnd, after.startTime - pad);
        if (deleteEnd <= deleteStart) {
            return @{@"error": [NSString stringWithFormat:
                @"pad_ms %.0f leaves nothing to cut: the words kept on either side end at %.3fs and start at "
                @"%.3fs, so with that margin the cut would run %.3fs - %.3fs. Use a smaller pad_ms.",
                padMs, before ? before.endTime : firstWord.startTime, after ? after.startTime : lastWord.endTime,
                deleteStart, deleteEnd]};
        }
    }
    double deletedDuration = deleteEnd - deleteStart;

    SpliceKit_log(@"[Transcript] Deleting words %lu-%lu: %.2fs - %.2fs (%.2fs)",
                  (unsigned long)startIndex, (unsigned long)(startIndex + count - 1),
                  deleteStart, deleteEnd, deletedDuration);

    NSDictionary *result = [self deleteTimelineRange:deleteStart end:deleteEnd];

    if (result[@"error"]) return result;

    // The words are placed again from the timeline, so the ones cut out leave the transcript
    // because the timeline no longer plays them.
    NSUInteger wordCountBefore = self.mutableWords.count;
    if (![self resyncTimestampsFromTimeline]) {
        @synchronized (self.mutableWords) {
            [self.mutableWords removeObjectsInRange:NSMakeRange(startIndex, count)];
            for (NSUInteger i = startIndex; i < self.mutableWords.count; i++) {
                self.mutableWords[i].wordIndex = i;
            }
        }
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        [self rebuildTextView];
        self.deleteSilencesButton.enabled = (self.mutableSilences.count > 0);
        [self updateStatusUI:[NSString stringWithFormat:@"%lu words, %lu pauses",
            (unsigned long)self.mutableWords.count, (unsigned long)self.mutableSilences.count]];
    });

    NSMutableDictionary *fullResult = [result mutableCopy];
    fullResult[@"deletedWords"] = @(count);
    SpliceKitTranscript_noteRemovedWords(fullResult, count, wordCountBefore, self.mutableWords.count);
    if (pad > 0 || snapToSilence) {
        fullResult[@"cut"] = @{
            @"start": @(round(deleteStart * 1000.0) / 1000.0),
            @"end": @(round(deleteEnd * 1000.0) / 1000.0),
            @"wordsStart": @(round(firstWord.startTime * 1000.0) / 1000.0),
            @"wordsEnd": @(round(lastWord.endTime * 1000.0) / 1000.0),
            @"padMs": @(padMs),
            @"snap": snapToSilence ? @"silence" : @"none",
        };
    }
    return fullResult;
}

/// Deletes the words at these indexes: each run of neighbouring words is one cut, latest
/// first so the earlier ones never move, and the timeline is read back once at the end
/// (a read after every word made deleting 50 search results take about 20 seconds).
- (NSDictionary *)deleteWordsAtIndexes:(NSIndexSet *)indexes {
    NSDictionary *refusal = [self refusalWhileTranscribing];
    if (refusal) return refusal;
    [self ensurePersistedStateLoaded];
    refusal = [self refusalIfTimelineChanged];
    if (refusal) return refusal;

    NSMutableArray<NSValue *> *runs = [NSMutableArray array];
    @synchronized (self.mutableWords) {
        NSIndexSet *valid = [indexes indexesPassingTest:^BOOL(NSUInteger idx, BOOL *stop) {
            return idx < self.mutableWords.count;
        }];
        [valid enumerateRangesWithOptions:NSEnumerationReverse usingBlock:^(NSRange range, BOOL *stop) {
            [runs addObject:[NSValue valueWithRange:range]];
        }];
    }
    if (runs.count == 0) return @{@"error": @"No words to delete"};

    NSMutableIndexSet *deleted = [NSMutableIndexSet indexSet];
    NSString *lastError = nil;
    for (NSValue *value in runs) {
        NSRange run = value.rangeValue;
        double start = self.mutableWords[run.location].startTime;
        double end = self.mutableWords[NSMaxRange(run) - 1].endTime;
        NSDictionary *result = [self deleteTimelineRange:start end:end];
        if (result[@"error"]) {
            lastError = result[@"error"];
            SpliceKit_log(@"[Transcript] Could not delete words %lu-%lu: %@", (unsigned long)run.location,
                          (unsigned long)(NSMaxRange(run) - 1), lastError);
        } else {
            [deleted addIndexesInRange:run];
        }
    }

    NSUInteger before = self.mutableWords.count;
    if (deleted.count > 0 && ![self resyncTimestampsFromTimeline]) {
        @synchronized (self.mutableWords) {
            [self.mutableWords removeObjectsAtIndexes:deleted];
            for (NSUInteger i = 0; i < self.mutableWords.count; i++) {
                self.mutableWords[i].wordIndex = i;
            }
        }
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [self rebuildTextView];
        self.deleteSilencesButton.enabled = (self.mutableSilences.count > 0);
    });

    NSMutableDictionary *response = [NSMutableDictionary dictionary];
    response[@"status"] = lastError ? (deleted.count ? @"partial" : @"failed") : @"ok";
    response[@"deletedWords"] = @(deleted.count);
    if (deleted.count > 0) SpliceKitTranscript_noteRemovedWords(response, deleted.count, before, self.mutableWords.count);
    if (lastError) response[@"lastError"] = lastError;
    if (!deleted.count && lastError) response[@"error"] = lastError;
    return response;
}

#pragma mark - Delete Silences (Batch)
// Removes silence gaps from the timeline. Works from end to start so each
// removal's time shift doesn't affect the positions of not-yet-deleted silences.
// After all timeline edits, we walk forward through the word array and shift
// timestamps by the cumulative duration of removed silences before each word.

- (NSDictionary *)deleteAllSilences {
    return [self deleteSilencesLongerThan:0];
}

- (NSDictionary *)deleteSilencesLongerThan:(double)minDuration {
    NSDictionary *refusal = [self refusalWhileTranscribing];
    if (refusal) return refusal;
    [self ensurePersistedStateLoaded];

    // Collect silences to delete (filter by minimum duration)
    NSMutableArray<SpliceKitTranscriptSilence *> *toDelete = [NSMutableArray array];
    for (SpliceKitTranscriptSilence *silence in self.mutableSilences) {
        if (silence.duration >= minDuration) {
            [toDelete addObject:silence];
        }
    }

    if (toDelete.count == 0) {
        return @{@"status": @"ok", @"deletedCount": @0, @"message": @"No silences to delete"};
    }

    SpliceKit_log(@"[Transcript] Batch deleting %lu silences (min duration: %.2fs)",
                  (unsigned long)toDelete.count, minDuration);
    return [self deleteSilences:toDelete];
}

// Removes these silences from the timeline, then re-reads every word's position from it.
// Also what the Delete key does with only pauses selected.
- (NSDictionary *)deleteSilences:(NSArray<SpliceKitTranscriptSilence *> *)silences {
    NSDictionary *refusal = [self refusalIfTimelineChanged];
    if (refusal) return refusal;
    NSMutableArray<SpliceKitTranscriptSilence *> *toDelete = [silences mutableCopy];

    dispatch_async(dispatch_get_main_queue(), ^{
        [self updateStatusUI:[NSString stringWithFormat:@"Deleting %lu pauses...", (unsigned long)toDelete.count]];
        self.spinner.hidden = NO;
        [self.spinner startAnimation:nil];
        self.deleteSilencesButton.enabled = NO;
    });

    // Sort by startTime descending (delete from end first to avoid position shifts)
    [toDelete sortUsingComparator:^NSComparisonResult(SpliceKitTranscriptSilence *a, SpliceKitTranscriptSilence *b) {
        return (a.startTime > b.startTime) ? NSOrderedAscending : NSOrderedDescending;
    }];

    __block NSUInteger deletedCount = 0;
    __block NSString *lastError = nil;
    __block double totalTimeRemoved = 0;

    // Use the safe blade+select+delete approach via the responder chain.
    // Sleeps are reduced from 50ms to 20ms since these are direct ObjC calls
    // that execute synchronously — the sleep is just for FCP's internal state to settle.
    for (SpliceKitTranscriptSilence *silence in toDelete) {
        // Latest first, so the ones already removed come after this one and it has not
        // moved. (Shifting it back by the time removed so far cut every pause after the
        // first at the wrong place, into the speech before it.)
        NSDictionary *result = [self deleteTimelineRange:silence.startTime end:silence.endTime];
        if (result[@"error"]) {
            lastError = result[@"error"];
            SpliceKit_log(@"[Transcript] Error deleting silence at %.2fs: %@", silence.startTime, lastError);
        } else {
            deletedCount++;
            totalTimeRemoved += silence.duration;
        }

        if (deletedCount % 5 == 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self updateStatusUI:[NSString stringWithFormat:@"Deleting pauses... %lu/%lu",
                    (unsigned long)deletedCount, (unsigned long)toDelete.count]];
            });
        }
    }

    // Re-read the actual clip layout after the ripple deletes instead of trying
    // to infer every timestamp shift locally. This keeps clipTimelineStart and
    // sourceMediaOffset consistent with the real timeline state.
    [self resyncTimestampsFromTimeline];
    dispatch_async(dispatch_get_main_queue(), ^{
        [self rebuildTextView];
        self.spinner.hidden = YES;
        [self.spinner stopAnimation:nil];
        self.deleteSilencesButton.enabled = (self.mutableSilences.count > 0);
        [self updateStatusUI:[NSString stringWithFormat:@"%lu words, %lu pauses — removed %lu silences",
            (unsigned long)self.mutableWords.count, (unsigned long)self.mutableSilences.count,
            (unsigned long)deletedCount]];
    });

    NSMutableDictionary *response = [NSMutableDictionary dictionary];
    response[@"status"] = lastError ? @"partial" : @"ok";
    response[@"deletedCount"] = @(deletedCount);
    response[@"totalSilences"] = @(toDelete.count);
    response[@"timeRemoved"] = @(totalTimeRemoved);
    if (lastError) response[@"lastError"] = lastError;

    return response;
}

#pragma mark - Move Words (Drag to Reorder)

/// Moves a range of words to a new position in the timeline. The operation is:
/// blade at source boundaries, cut the segment, seek to destination, paste.
/// The destination time is adjusted if it's after the source (since cutting
/// the source shifts everything after it earlier by the source duration).
- (NSDictionary *)moveWordsFromIndex:(NSUInteger)startIndex count:(NSUInteger)count toIndex:(NSUInteger)destIndex {
    NSDictionary *refusal = [self refusalWhileTranscribing];
    if (refusal) return refusal;
    [self ensurePersistedStateLoaded];
    refusal = [self refusalIfTimelineChanged];
    if (refusal) return refusal;

    @synchronized (self.mutableWords) {
        if (startIndex >= self.mutableWords.count || destIndex > self.mutableWords.count) {
            return @{@"error": @"Index out of range"};
        }
        if (startIndex + count > self.mutableWords.count) {
            count = self.mutableWords.count - startIndex;
        }
        if (destIndex > startIndex && destIndex < startIndex + count) {
            return @{@"error": @"Cannot move to within source range"};
        }
    }

    SpliceKitTranscriptWord *firstWord = self.mutableWords[startIndex];
    SpliceKitTranscriptWord *lastWord = self.mutableWords[startIndex + count - 1];
    double sourceStart = firstWord.startTime;
    double sourceEnd = lastWord.endTime;
    double sourceDuration = sourceEnd - sourceStart;

    double destTime;
    if (destIndex == 0) {
        destTime = 0;
    } else if (destIndex >= self.mutableWords.count) {
        SpliceKitTranscriptWord *lastW = self.mutableWords.lastObject;
        destTime = lastW.endTime;
    } else {
        destTime = self.mutableWords[destIndex].startTime;
    }

    SpliceKit_log(@"[Transcript] Moving words %lu-%lu (%.2fs-%.2fs) to index %lu (time %.2fs)",
                  (unsigned long)startIndex, (unsigned long)(startIndex + count - 1),
                  sourceStart, sourceEnd, (unsigned long)destIndex, destTime);

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) {
                result = @{@"error": @"No active timeline"};
                return;
            }

            NSString *problem = [self problemCuttingFrom:sourceStart to:sourceEnd timeline:timeline];
            if (problem) {
                result = @{@"error": problem};
                return;
            }
            [self clearSelectionAndRangeOfTimeline:timeline];

            // Step 1: Blade at source start
            [self setPlayheadToTime:sourceStart];
            [NSThread sleepForTimeInterval:0.05];
            SEL bladeSel = NSSelectorFromString(@"blade:");
            ((void (*)(id, SEL, id))objc_msgSend)(timeline, bladeSel, nil);
            [NSThread sleepForTimeInterval:0.05];

            // Step 2: Blade at source end
            [self setPlayheadToTime:sourceEnd];
            [NSThread sleepForTimeInterval:0.05];
            ((void (*)(id, SEL, id))objc_msgSend)(timeline, bladeSel, nil);
            [NSThread sleepForTimeInterval:0.05];

            // Step 3: Select the source segment
            double midPoint = (sourceStart + sourceEnd) / 2.0;
            [self setPlayheadToTime:midPoint];
            [NSThread sleepForTimeInterval:0.05];

            NSString *notSelected = [self selectPrimaryStorylinePieceFrom:sourceStart to:sourceEnd timeline:timeline];
            if (notSelected) {
                result = @{@"error": notSelected};
                return;
            }
            [NSThread sleepForTimeInterval:0.05];

            // Step 4: Cut
            SEL cutSel = NSSelectorFromString(@"cut:");
            ((void (*)(id, SEL, id))objc_msgSend)(timeline, cutSel, nil);
            [NSThread sleepForTimeInterval:0.1];

            // Step 5: Move playhead to destination (adjust for position shift)
            double adjustedDestTime = destTime;
            if (destTime > sourceStart) {
                adjustedDestTime -= sourceDuration;
            }
            [self setPlayheadToTime:adjustedDestTime];
            [NSThread sleepForTimeInterval:0.05];

            // Step 6: Paste
            SEL pasteSel = NSSelectorFromString(@"paste:");
            ((void (*)(id, SEL, id))objc_msgSend)(timeline, pasteSel, nil);

            result = @{@"status": @"ok",
                       @"movedWords": @(count),
                       @"from": @{@"start": @(sourceStart), @"end": @(sourceEnd)},
                       @"to": @(destTime)};

        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });

    if (result[@"error"]) return result;

    // The words are placed again from the timeline, which now plays them in the new order.
    // Only when that cannot be read, reorder them here.
    NSUInteger before = self.mutableWords.count;
    if (![self resyncTimestampsFromTimeline]) @synchronized (self.mutableWords) {
        NSArray *movedWords = [self.mutableWords subarrayWithRange:NSMakeRange(startIndex, count)];
        [self.mutableWords removeObjectsInRange:NSMakeRange(startIndex, count)];

        NSUInteger adjustedDest = destIndex;
        if (destIndex > startIndex) {
            adjustedDest -= count;
        }
        adjustedDest = MIN(adjustedDest, self.mutableWords.count);

        NSIndexSet *insertIndices = [NSIndexSet indexSetWithIndexesInRange:
            NSMakeRange(adjustedDest, count)];
        [self.mutableWords insertObjects:movedWords atIndexes:insertIndices];

        // Re-index
        for (NSUInteger i = 0; i < self.mutableWords.count; i++) {
            self.mutableWords[i].wordIndex = i;
        }
    }
    if (self.mutableWords.count != before) {
        NSMutableDictionary *out = [result mutableCopy];
        out[@"note"] = [NSString stringWithFormat:@"The transcript has %lu words after the move, %lu before: "
                                                  @"it lists the words as the timeline plays them now.",
                                                  (unsigned long)self.mutableWords.count, (unsigned long)before];
        result = out;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        [self rebuildTextView];
        self.deleteSilencesButton.enabled = (self.mutableSilences.count > 0);
        [self updateStatusUI:[NSString stringWithFormat:@"Moved %lu words — %lu words, %lu pauses",
            (unsigned long)count, (unsigned long)self.mutableWords.count,
            (unsigned long)self.mutableSilences.count]];
    });

    return result;
}

#pragma mark - Placing Words on the Timeline
//
// mutableWords is never patched word by word after an edit. Every word the last run
// transcribed (sourceWords, each with its place in its media file) is placed again on the
// clips the timeline plays now: after every transcript edit, and whenever the timeline
// changed some other way (an undo, an edit made in Final Cut Pro, a saved transcript loaded
// against a timeline edited since). The old resync matched each word to the first clip whose
// source range held its start and left a word it could not match at its old time. Words went
// unmatched ("matched 49 words, 16 unmatched"): a sliver of a deleted word was kept, the start
// of the next word fell a few milliseconds before its piece after a cut rounded to a frame,
// and the words of a clip removed outside the transcript stayed. The next edit then cut at
// those old times, past the end of the timeline, and dropped the words anyway.
// SpliceKitTranscript_placeWords (SpliceKitTranscriptPlacement.m) has the rules.

static SpliceKitTranscriptWord *SpliceKitTranscript_copyWord(SpliceKitTranscriptWord *word) {
    SpliceKitTranscriptWord *copy = [[SpliceKitTranscriptWord alloc] init];
    copy.text = word.text;
    copy.startTime = word.startTime;
    copy.duration = word.duration;
    copy.confidence = word.confidence;
    copy.speaker = word.speaker;
    copy.clipHandle = word.clipHandle;
    copy.clipTimelineStart = word.clipTimelineStart;
    copy.sourceMediaOffset = word.sourceMediaOffset;
    copy.sourceMediaTime = word.sourceMediaTime;
    copy.sourceMediaPath = word.sourceMediaPath;
    return copy;
}

// The words of the run that just finished become the transcribed words: one for each place
// in each media file, so a clip on the timeline twice gives its words once here and they
// are placed twice.
- (void)adoptWordsAsSourceWords {
    @synchronized (self.mutableWords) {
        NSMutableArray<SpliceKitTranscriptWord *> *sources = [NSMutableArray array];
        NSMutableDictionary<NSString *, SpliceKitTranscriptWord *> *byPlace = [NSMutableDictionary dictionary];
        for (SpliceKitTranscriptWord *word in self.mutableWords) {
            NSString *key = [NSString stringWithFormat:@"%@|%.3f|%@", word.sourceMediaPath ?: @"",
                             word.sourceMediaTime, word.text ?: @""];
            SpliceKitTranscriptWord *source = byPlace[key];
            if (!source) {
                source = SpliceKitTranscript_copyWord(word);
                byPlace[key] = source;
                [sources addObject:source];
            }
            word.sourceWord = source;
        }
        self.sourceWords = sources;
    }
}

- (void)appendSignatureOf:(id)item primaryObject:(id)primary to:(NSMutableString *)signature {
    double start = 0, duration = 0;
    [self effectiveRangeForTimelineObject:item primaryObject:primary start:&start duration:&duration];
    CMTimeRange clipped;
    double trim = [self readTimeRange:@"clippedRange" of:item into:&clipped]
        ? SpliceKit_secondsFromTime(clipped.start) : -1;
    [signature appendFormat:@"%p:%.4f+%.4f@%.4f;", item, start, duration, trim];
}

// What the words' places depend on: every primary storyline and connected clip, where it
// sits and what part of its media it plays. Main thread. nil without an open timeline.
- (NSString *)timelineSignatureOfTimeline:(id)timeline {
    id sequence = [timeline respondsToSelector:@selector(sequence)]
        ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence)) : nil;
    if (!sequence) return nil;
    id primary = [sequence respondsToSelector:@selector(primaryObject)]
        ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject)) : nil;
    NSArray *items = [primary respondsToSelector:@selector(containedItems)]
        ? ((id (*)(id, SEL))objc_msgSend)(primary, @selector(containedItems)) : nil;
    NSMutableString *signature = [NSMutableString stringWithFormat:@"%p|%d|%lu|", sequence,
                                  self.primaryStorylineOnly, (unsigned long)[items count]];
    if (![items isKindOfClass:[NSArray class]]) return signature;
    for (id item in items) {
        [self appendSignatureOf:item primaryObject:primary to:signature];
        for (id anchored in [self anchoredItemsForTimelineItem:item]) {
            [signature appendString:@"^"];
            [self appendSignatureOf:anchored primaryObject:primary to:signature];
        }
    }
    return signature;
}

- (NSString *)currentTimelineSignature {
    __block NSString *signature = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            signature = [self timelineSignatureOfTimeline:SpliceKit_getActiveTimelineModule()];
        } @catch (NSException *e) {
            SpliceKit_log(@"[Transcript] Reading the timeline failed: %@", e.reason);
        }
    });
    return signature;
}

// Places every transcribed word where the timeline plays it now (see above). NO, and the
// words left as they were, without an open timeline or while a run is going.
- (BOOL)placeWordsFromTimeline {
    if (self.sourceFilePath.length > 0) return NO;   // a file transcript is on no timeline
    if (self.status == SpliceKitTranscriptStatusTranscribing) return NO;

    __block NSArray *clipInfos = nil;
    __block NSString *signature = nil;
    __block double frame = 0;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            id sequence = [timeline respondsToSelector:@selector(sequence)]
                ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence)) : nil;
            if (!sequence) return;
            id primaryObj = [sequence respondsToSelector:@selector(primaryObject)]
                ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject)) : nil;
            clipInfos = [self collectClipInfosForSequence:sequence primaryObject:primaryObj errorMessage:nil] ?: @[];
            signature = [self timelineSignatureOfTimeline:timeline];
            frame = [self frameSecondsOfTimeline:timeline];
        } @catch (NSException *e) {
            SpliceKit_log(@"[Transcript] Placing words: reading the timeline failed: %@", e.reason);
            clipInfos = nil;
        }
    });
    if (!clipInfos || !signature) {
        SpliceKit_log(@"[Transcript] Placing words: no open timeline, words left as they were");
        return NO;
    }

    // The clips a run transcribes: with a media file, not turned down to -60 dB or lower.
    NSMutableArray<NSDictionary *> *clips = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *clipRows = [NSMutableArray array];
    for (NSDictionary *info in clipInfos) {
        NSURL *mediaURL = info[@"mediaURL"];
        if (!mediaURL.path.length) continue;
        if (info[@"volumeDB"] && [info[@"volumeDB"] doubleValue] <= -60.0) continue;
        [clips addObject:@{
            @"path": mediaURL.path,
            @"trimStart": info[@"trimStart"] ?: @0,
            @"duration": info[@"duration"] ?: @0,
            @"timelineStart": info[@"timelineStart"] ?: @0,
            @"rateFactor": info[@"rateFactor"] ?: @1,
        }];
        [clipRows addObject:info];
    }

    NSUInteger sourceCount = 0, placedCount = 0, offTimeline = 0;
    @synchronized (self.mutableWords) {
        if (self.sourceWords.count == 0 && self.mutableWords.count > 0) [self adoptWordsAsSourceWords];
        NSArray<SpliceKitTranscriptWord *> *sources = [self.sourceWords copy];
        sourceCount = sources.count;
        NSMutableArray<NSDictionary *> *wordRows = [NSMutableArray arrayWithCapacity:sources.count];
        for (SpliceKitTranscriptWord *source in sources) {
            [wordRows addObject:@{
                @"path": source.sourceMediaPath ?: @"",
                @"sourceMediaTime": @(source.sourceMediaTime),
                @"duration": @(source.duration),
            }];
        }

        NSArray<NSDictionary *> *placements = SpliceKitTranscript_placeWords(wordRows, clips, frame);
        NSMutableArray<SpliceKitTranscriptWord *> *placed = [NSMutableArray arrayWithCapacity:placements.count];
        NSMutableIndexSet *onTimeline = [NSMutableIndexSet indexSet];
        for (NSDictionary *placement in placements) {
            NSUInteger w = [placement[@"word"] unsignedIntegerValue];
            NSDictionary *info = clipRows[[placement[@"clip"] unsignedIntegerValue]];
            SpliceKitTranscriptWord *source = sources[w];
            SpliceKitTranscriptWord *word = SpliceKitTranscript_copyWord(source);
            word.startTime = [placement[@"startTime"] doubleValue];
            word.duration = [placement[@"duration"] doubleValue];
            word.clipHandle = info[@"handle"];
            word.clipTimelineStart = [info[@"timelineStart"] doubleValue];
            word.sourceMediaOffset = [info[@"trimStart"] doubleValue];
            word.sourceWord = source;
            word.wordIndex = placed.count;
            [placed addObject:word];
            [onTimeline addIndex:w];
        }
        [self.mutableWords setArray:placed];
        placedCount = placed.count;
        offTimeline = sourceCount - onTimeline.count;
        self.wordsNotOnTimeline = offTimeline;
    }
    self.placedTimelineSignature = signature;
    [self placeSpeechWithoutWordsOnClips:clips frame:frame];

    SpliceKit_log(@"[Transcript] Placed %lu words on %lu clips; %lu of the %lu transcribed words are on "
                  @"no clip now (cut, or their clip removed)",
                  (unsigned long)placedCount, (unsigned long)clips.count,
                  (unsigned long)offTimeline, (unsigned long)sourceCount);
    [self detectSilences];
    return YES;
}

// After an edit through the transcript: let Final Cut Pro settle, then place every word.
- (BOOL)resyncTimestampsFromTimeline {
    [NSThread sleepForTimeInterval:0.3];
    return [self placeWordsFromTimeline];
}

- (void)refreshTranscriptViewAfterPlacing {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self rebuildTextView];
        self.deleteSilencesButton.enabled = (self.mutableSilences.count > 0);
    });
}

// Readers (getState, search, the Transcript Editor) call this: when the timeline is not the
// one the words were placed on, place them again first.
- (void)refreshWordPositionsIfTimelineChanged {
    if (self.sourceFilePath.length > 0) return;
    if (self.status != SpliceKitTranscriptStatusReady) return;
    if (self.mutableWords.count == 0 && self.sourceWords.count == 0) return;
    NSString *now = [self currentTimelineSignature];
    if (!now || [now isEqualToString:self.placedTimelineSignature]) return;
    SpliceKit_log(@"[Transcript] The timeline changed since the words were placed; placing them again");
    if ([self placeWordsFromTimeline]) [self refreshTranscriptViewAfterPlacing];
}

// Edits call this before cutting. Word numbers and times are only good for the timeline they
// were read from: after an undo or an edit in Final Cut Pro the same numbers name other words
// at other times. The words are placed again and the edit refused, so nothing is cut at a
// position the transcript no longer knows.
- (NSDictionary *)refusalIfTimelineChanged {
    if (self.sourceFilePath.length > 0) return nil;
    NSString *now = [self currentTimelineSignature];
    if (!now) return nil;   // no open timeline: the edit itself says so
    if ([now isEqualToString:self.placedTimelineSignature]) return nil;
    BOOL placed = [self placeWordsFromTimeline];
    [self refreshTranscriptViewAfterPlacing];
    SpliceKit_log(@"[Transcript] Edit refused: the timeline changed since the words were placed");
    return @{@"error": [NSString stringWithFormat:
                        @"The timeline changed since the transcript's word positions were read (an undo, or an "
                        @"edit in Final Cut Pro), so nothing was cut. %@ Read the transcript again "
                        @"(get_transcript) and repeat the edit with the new word numbers.",
                        placed ? [NSString stringWithFormat:@"The words were placed again from the timeline "
                                                            @"(%lu words now).", (unsigned long)self.mutableWords.count]
                               : @"The words could not be placed again."],
             @"timelineChanged": @YES};
}

- (void)updatePlayheadHighlight:(double)timeInSeconds {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.suppressTextViewCallbacks) return;
        if (self.searchResultRanges.count > 0) return;

        NSTextStorage *storage = self.textView.textStorage;
        NSUInteger storageLen = storage.length;
        if (storageLen == 0) return;

        // Find which word the playhead is on
        NSRange newRange = NSMakeRange(NSNotFound, 0);
        @synchronized (self.mutableWords) {
            for (SpliceKitTranscriptWord *word in self.mutableWords) {
                if (timeInSeconds >= word.startTime && timeInSeconds < word.endTime) {
                    if (word.textRange.location + word.textRange.length <= storageLen) {
                        newRange = word.textRange;
                    }
                    break;
                }
            }
        }

        // Skip update if same word is already highlighted
        if (NSEqualRanges(newRange, self.lastPlayheadHighlightRange)) return;

        self.suppressTextViewCallbacks = YES;

        // Clear only the previous highlight (not the whole document)
        if (self.lastPlayheadHighlightRange.location != NSNotFound &&
            self.lastPlayheadHighlightRange.location + self.lastPlayheadHighlightRange.length <= storageLen) {
            [storage removeAttribute:NSBackgroundColorAttributeName
                               range:self.lastPlayheadHighlightRange];
        }

        // Apply new highlight
        if (newRange.location != NSNotFound) {
            [storage addAttribute:NSBackgroundColorAttributeName
                            value:[NSColor colorWithCalibratedRed:0.2 green:0.5 blue:1.0 alpha:0.3]
                            range:newRange];
        }

        self.lastPlayheadHighlightRange = newRange;
        self.suppressTextViewCallbacks = NO;
    });
}

#pragma mark - FCP Integration Helpers
// The timeline is SpliceKit_getActiveTimelineModule() (the focused one when the Dual
// Timeline is open), the same one every bridge command edits.

/// Moves the playhead to an exact time (in seconds) by constructing a CMTime and
/// calling setPlayheadTime: on the timeline module. The timescale is read from
/// the sequence's frame duration so we snap to exact frame boundaries.
- (void)setPlayheadToTime:(double)seconds {
    id timeline = SpliceKit_getActiveTimelineModule();
    if (!timeline) return;

    int32_t timescale = 600;
    if ([timeline respondsToSelector:@selector(sequenceFrameDuration)]) {
        CMTime fd = ((CMTime (*)(id, SEL))STRET_MSG)(
            timeline, @selector(sequenceFrameDuration));
        if (fd.timescale > 0) timescale = fd.timescale;
    }

    CMTime cmTime = {
        .value = (int64_t)(seconds * timescale),
        .timescale = timescale,
        .flags = 1,
        .epoch = 0
    };

    SEL setPlayheadSel = NSSelectorFromString(@"setPlayheadTime:");
    if ([timeline respondsToSelector:setPlayheadSel]) {
        ((void (*)(id, SEL, CMTime))objc_msgSend)(timeline, setPlayheadSel, cmTime);
    }
}

#pragma mark - State
// Thread-safe accessors and the getState method used by the MCP API to
// return the full transcript state (words, silences, timecodes, progress).

- (NSArray<SpliceKitTranscriptWord *> *)words {
    @synchronized (self.mutableWords) {
        return [self.mutableWords copy];
    }
}

- (NSArray<SpliceKitTranscriptSilence *> *)silences {
    return [self.mutableSilences copy];
}

- (NSDictionary *)getState {
    return [self getStateWithOptions:nil];
}

static BOOL SpliceKitTranscript_optBool(NSDictionary *opts, NSString *key, BOOL fallback) {
    id v = opts[key];
    if ([v respondsToSelector:@selector(boolValue)]) return [v boolValue];
    return fallback;
}

static double SpliceKitTranscript_optDouble(NSDictionary *opts, NSString *key, double fallback) {
    id v = opts[key];
    if ([v isKindOfClass:[NSNumber class]] || [v isKindOfClass:[NSString class]]) {
        NSString *str = [v description];
        if (str.length) return [v doubleValue];
    }
    return fallback;
}

// Options (all optional; with none the answer is the full state, as before):
//   includeWords / includeSilences / includeText / includeGapBuckets / includeSkipped (bool, default YES)
//   wordsOnly     — words and the counts only: no text, silences or gap histogram
//   fields        — word keys to return, e.g. ["text","startTime","endTime"]
//   startSeconds / endSeconds — only words (and silences) overlapping this timeline window
//   offset / limit — page through the (windowed) word list; nextOffset says where to go on
// A 40-minute transcript is ~1.8 M characters in full; a page of words with three
// fields is a few KB, which is what an MCP client can take in one answer.
- (NSDictionary *)getStateWithOptions:(NSDictionary *)opts {
    [self ensurePersistedStateLoaded];
    [self refreshWordPositionsIfTimelineChanged];
    if (![opts isKindOfClass:[NSDictionary class]]) opts = @{};

    BOOL wordsOnly = SpliceKitTranscript_optBool(opts, @"wordsOnly", NO);
    BOOL includeWords = SpliceKitTranscript_optBool(opts, @"includeWords", YES);
    BOOL includeSilences = SpliceKitTranscript_optBool(opts, @"includeSilences", !wordsOnly);
    BOOL includeText = SpliceKitTranscript_optBool(opts, @"includeText", !wordsOnly);
    BOOL includeGapBuckets = SpliceKitTranscript_optBool(opts, @"includeGapBuckets", !wordsOnly);
    BOOL includeSkipped = SpliceKitTranscript_optBool(opts, @"includeSkipped", YES);
    double windowStart = SpliceKitTranscript_optDouble(opts, @"startSeconds", -INFINITY);
    double windowEnd = SpliceKitTranscript_optDouble(opts, @"endSeconds", INFINITY);
    BOOL windowed = isfinite(windowStart) || isfinite(windowEnd);
    NSInteger offset = MAX(0, (NSInteger)SpliceKitTranscript_optDouble(opts, @"offset", 0));
    double limitValue = SpliceKitTranscript_optDouble(opts, @"limit", -1);
    NSInteger limit = limitValue > 0 ? (NSInteger)limitValue : -1;
    NSSet *fields = nil;
    if ([opts[@"fields"] isKindOfClass:[NSArray class]] && [opts[@"fields"] count] > 0) {
        fields = [NSSet setWithArray:opts[@"fields"]];
    } else if ([opts[@"fields"] isKindOfClass:[NSString class]] && [opts[@"fields"] length] > 0) {
        NSMutableArray *parts = [NSMutableArray array];
        for (NSString *part in [opts[@"fields"] componentsSeparatedByString:@","]) {
            NSString *trimmed = [part stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            if (trimmed.length) [parts addObject:trimmed];
        }
        if (parts.count) fields = [NSSet setWithArray:parts];
    }

    NSMutableDictionary *state = [NSMutableDictionary dictionary];

    switch (self.status) {
        case SpliceKitTranscriptStatusIdle:        state[@"status"] = @"idle"; break;
        case SpliceKitTranscriptStatusTranscribing: state[@"status"] = @"transcribing"; break;
        case SpliceKitTranscriptStatusReady:       state[@"status"] = @"ready"; break;
        case SpliceKitTranscriptStatusError:       state[@"status"] = @"error"; break;
    }

    state[@"visible"] = @(self.isVisible);
    state[@"wordCount"] = @(self.mutableWords.count);
    state[@"silenceCount"] = @(self.mutableSilences.count);
    state[@"silenceThreshold"] = @(self.silenceThreshold);
    // Transcribed words on no clip of the timeline now (cut, or their clip removed). They
    // come back if their media does (an undo).
    if (self.sourceFilePath.length == 0 && self.sourceWords.count > 0) {
        state[@"wordsNotOnTimeline"] = @(self.wordsNotOnTimeline);
    }
    // The 24 fps default is not a reading: say so until a timeline run (or a
    // restored transcript) has told us the sequence's rate.
    if (self.frameRateKnown) {
        state[@"frameRate"] = @(self.frameRate);
    } else {
        state[@"frameRate"] = [NSNull null];
        state[@"frameRateNote"] = [NSString stringWithFormat:
            @"unknown (no timeline transcribed yet); timecodes use %.0f fps", self.frameRate];
    }
    if (self.sourceFilePath.length > 0) {
        state[@"source"] = @{@"mode": @"file", @"path": self.sourceFilePath};
    } else {
        NSMutableDictionary *source = [@{@"mode": @"timeline"} mutableCopy];
        if (self.primaryStorylineOnly) source[@"primaryStorylineOnly"] = @YES;
        state[@"source"] = source;
    }
    state[@"engine"] = [self engineIdentifier];
    if (self.engine == SpliceKitTranscriptEngineParakeet) {
        state[@"parakeetModel"] = self.parakeetModelVersion ?: @"v3";
    } else if (self.engine == SpliceKitTranscriptEngineWhisper) {
        state[@"whisperModel"] = self.whisperModel ?: @"large-v3";
    }
    if (self.cliEngineNotice.length > 0) state[@"engineNotice"] = self.cliEngineNotice;
    // Word-edge refinement and verbatim for the words listed, and the voiced spans with no
    // words (each with its warning), in the window.
    [self addAlignmentStateTo:state windowStart:windowStart windowEnd:windowEnd];
    state[@"speakerDetectionAvailable"] = @(SpliceKitTranscript_isSpeakerDiarizationAvailable());
    state[@"speakerDetectionEnabled"] = @(self.speakerDetectionEnabled);

    if (self.errorMessage) {
        state[@"errorMessage"] = self.errorMessage;
    }

    if (includeText && self.fullText) {
        state[@"text"] = self.fullText;
    }

    if (self.status == SpliceKitTranscriptStatusTranscribing) {
        NSMutableDictionary *progress = [@{
            @"completed": @(self.completedTranscriptions),
            @"total": @(self.totalTranscriptions),
            @"fraction": @(self.progressFraction),
        } mutableCopy];
        if (self.progressMessage.length) progress[@"message"] = self.progressMessage;
        if (self.transcriptionStartDate) {
            progress[@"elapsedSeconds"] = @(round(-[self.transcriptionStartDate timeIntervalSinceNow] * 10) / 10);
        }
        state[@"progress"] = progress;
    }

    NSArray *skipped = self.skippedSources;
    if (includeSkipped && skipped.count > 0) {
        state[@"skippedClips"] = skipped;
    }

    if (includeWords && self.mutableWords.count > 0) {
        NSMutableArray *wordList = [NSMutableArray array];
        NSInteger matched = 0;
        @synchronized (self.mutableWords) {
            for (SpliceKitTranscriptWord *word in self.mutableWords) {
                if (windowed && (word.endTime <= windowStart || word.startTime >= windowEnd)) continue;
                NSInteger position = matched++;
                if (position < offset) continue;
                if (limit >= 0 && (NSInteger)wordList.count >= limit) continue;
                // Times to the millisecond (a frame is 17-42 ms): the helper's float32
                // times printed as 5.199999809265137 made up much of the payload.
                NSDictionary *full = @{
                    @"index": @(word.wordIndex),
                    @"text": word.text ?: @"",
                    @"startTime": @(round(word.startTime * 1000.0) / 1000.0),
                    @"endTime": @(round(word.endTime * 1000.0) / 1000.0),
                    @"duration": @(round(word.duration * 1000.0) / 1000.0),
                    @"confidence": @(round(word.confidence * 1000.0) / 1000.0),
                    @"speaker": word.speaker ?: @"Unknown"
                };
                if (fields) {
                    NSMutableDictionary *picked = [NSMutableDictionary dictionary];
                    for (NSString *key in full) {
                        if ([fields containsObject:key]) picked[key] = full[key];
                    }
                    // Only on request: where the word is in its media file, which is how it
                    // is placed on the timeline (tests/live check every word with it).
                    if ([fields containsObject:@"sourceMediaTime"]) {
                        picked[@"sourceMediaTime"] = @(round(word.sourceMediaTime * 1000.0) / 1000.0);
                    }
                    if ([fields containsObject:@"sourceMediaPath"]) {
                        picked[@"sourceMediaPath"] = word.sourceMediaPath ?: @"";
                    }
                    [wordList addObject:picked];
                } else {
                    [wordList addObject:full];
                }
            }
        }
        state[@"words"] = wordList;
        if (windowed || offset > 0 || limit >= 0) {
            state[@"wordsMatched"] = @(matched);
            state[@"wordsOffset"] = @(offset);
            state[@"wordsReturned"] = @(wordList.count);
            NSInteger next = offset + (NSInteger)wordList.count;
            state[@"nextOffset"] = next < matched ? @(next) : [NSNull null];
        }
    }

    if (includeSilences && self.mutableSilences.count > 0) {
        NSMutableArray *silenceList = [NSMutableArray array];
        for (SpliceKitTranscriptSilence *silence in self.mutableSilences) {
            if (windowed && (silence.endTime <= windowStart || silence.startTime >= windowEnd)) continue;
            [silenceList addObject:@{
                @"startTime": @(round(silence.startTime * 1000.0) / 1000.0),
                @"endTime": @(round(silence.endTime * 1000.0) / 1000.0),
                @"duration": @(round(silence.duration * 1000.0) / 1000.0),
                @"afterWordIndex": @(silence.afterWordIndex),
                @"startTimecode": SpliceKitTranscript_timecodeFromSeconds(silence.startTime, self.frameRate),
                @"endTimecode": SpliceKitTranscript_timecodeFromSeconds(silence.endTime, self.frameRate),
            }];
        }
        state[@"silences"] = silenceList;
    }

    // Gap histogram — helps users pick a useful silence threshold
    if (includeGapBuckets && self.mutableWords.count >= 2) {
        NSUInteger gaps01 = 0, gaps03 = 0, gaps05 = 0, gaps10 = 0, gaps20 = 0, gaps50 = 0;
        @synchronized (self.mutableWords) {
            for (NSUInteger i = 0; i < self.mutableWords.count - 1; i++) {
                SpliceKitTranscriptWord *current = self.mutableWords[i];
                SpliceKitTranscriptWord *next = self.mutableWords[i + 1];
                double gap = next.startTime - current.endTime;
                // Also count intra-word gaps from suspiciously long words
                double wordExcess = current.duration - 1.0;
                double effectiveGap = MAX(gap, wordExcess);
                if (effectiveGap >= 0.1) gaps01++;
                if (effectiveGap >= 0.3) gaps03++;
                if (effectiveGap >= 0.5) gaps05++;
                if (effectiveGap >= 1.0) gaps10++;
                if (effectiveGap >= 2.0) gaps20++;
                if (effectiveGap >= 5.0) gaps50++;
            }
        }
        state[@"gapBuckets"] = @{
            @"0.1+": @(gaps01),
            @"0.3+": @(gaps03),
            @"0.5+": @(gaps05),
            @"1.0+": @(gaps10),
            @"2.0+": @(gaps20),
            @"5.0+": @(gaps50),
        };
    }

    return state;
}

@end
