//
//  SpliceKitTranscriptPanel.h
//  SpliceKit - Text-based editing via speech transcription
//

#ifndef SpliceKitTranscriptPanel_h
#define SpliceKitTranscriptPanel_h

#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>

#pragma mark - Data Model

@interface SpliceKitTranscriptWord : NSObject
@property (nonatomic, copy) NSString *text;
@property (nonatomic) double startTime;       // seconds on timeline
@property (nonatomic) double duration;         // seconds
@property (nonatomic) double endTime;          // startTime + duration
@property (nonatomic) double confidence;       // 0.0 - 1.0
@property (nonatomic) NSUInteger wordIndex;    // index in words array
@property (nonatomic) NSRange textRange;       // range in text view string
@property (nonatomic, copy) NSString *clipHandle; // handle to the FCP clip this word belongs to
@property (nonatomic) double clipTimelineStart;   // where the clip starts on timeline
@property (nonatomic) double sourceMediaOffset;   // offset in source media (trim start)
@property (nonatomic) double sourceMediaTime;     // absolute time in source media file (immutable after creation)
@property (nonatomic, copy) NSString *sourceMediaPath; // path to source media file (immutable)
@property (nonatomic, copy) NSString *speaker;    // detected or assigned speaker name
@end

@interface SpliceKitTranscriptSilence : NSObject
@property (nonatomic) double startTime;        // silence start (end of previous word)
@property (nonatomic) double endTime;          // silence end (start of next word)
@property (nonatomic) double duration;         // endTime - startTime
@property (nonatomic) NSUInteger afterWordIndex;  // index of word before this silence (-1 if before first word)
@property (nonatomic) NSRange textRange;       // range in text view string
@end

#pragma mark - Transcript Panel

// Posted when the transcript window is shown, hidden, closed or minimized.
// userInfo[@"visible"] is an NSNumber BOOL.
FOUNDATION_EXPORT NSString * const SpliceKitTranscriptVisibilityDidChangeNotification;

typedef NS_ENUM(NSInteger, SpliceKitTranscriptStatus) {
    SpliceKitTranscriptStatusIdle = 0,
    SpliceKitTranscriptStatusTranscribing,
    SpliceKitTranscriptStatusReady,
    SpliceKitTranscriptStatusError
};

typedef NS_ENUM(NSInteger, SpliceKitTranscriptEngine) {
    SpliceKitTranscriptEngineFCPNative = 0,   // FCP's built-in AASpeechAnalyzer (fast, on-device)
    SpliceKitTranscriptEngineAppleSpeech,     // SFSpeechRecognizer (slower, network-capable)
    SpliceKitTranscriptEngineParakeet,        // NVIDIA Parakeet TDT 0.6B via FluidAudio (on-device, auto-downloads)
    SpliceKitTranscriptEngineWhisper,         // OpenAI Whisper via WhisperKit (on-device, auto-downloads; no speaker labels)
};

@interface SpliceKitTranscriptPanel : NSObject

+ (instancetype)sharedPanel;

// Panel visibility. The Transcript Editor opens inside FCP's main window, beside the
// Viewer (SpliceKitDockedPanels.h); a separate window only when it cannot dock there.
- (void)showPanel;
- (void)hidePanel;
- (BOOL)isVisible;
// Builds the editor and loads the current project's saved transcript without opening it,
// so work done over MCP shows the moment the user opens it.
- (void)preparePanel;

// Transcription
- (void)transcribeTimeline;                    // auto-detect clips from current timeline
// Primary storyline only: connected clips (B-roll, music, lanes != 0) are left out.
// Remembered for later timeline runs until changed.
@property (nonatomic) BOOL primaryStorylineOnly;
// Word-edge refinement after every run: @"refine" (default) moves each word's start and end
// onto the speech in the audio (helpers/word-aligner.swift); @"none" keeps the engine's
// times. Remembered for later runs until changed.
@property (nonatomic, copy) NSString *alignment;
// Word-for-word transcription: Whisper and Parakeet keep restarts, repeats and fillers
// instead of tidying them away. Off by default; remembered for later runs until changed.
@property (nonatomic) BOOL verbatim;
// The alignment and verbatim settings the words in memory were made with (nil: before
// word-edge refinement existed, or no run yet).
@property (atomic, copy, readonly) NSDictionary *alignmentReport;
- (void)transcribeFromURL:(NSURL *)audioURL
       timelineStart:(double)timelineStart
       trimStart:(double)trimStart
       trimDuration:(double)trimDuration;

// State
- (NSDictionary *)getState;
- (NSDictionary *)getStateWithOptions:(NSDictionary *)options;  // paging / field filters, see .m
- (void)restorePersistedStateForCurrentSequenceIfNeeded;
- (void)ensurePersistedStateLoaded;  // restore if needed, handles project switches
- (void)clearTranscript;  // clear all words/silences from memory and disk cache
@property (nonatomic, readonly) SpliceKitTranscriptStatus status;
@property (nonatomic, readonly) NSArray<SpliceKitTranscriptWord *> *words;
@property (nonatomic, readonly) NSArray<SpliceKitTranscriptSilence *> *silences;
@property (nonatomic, readonly, copy) NSString *fullText;
@property (nonatomic, readonly, copy) NSString *errorMessage;
// Set while the words in memory came from transcribeFromURL: (file mode) rather
// than from the open timeline. The timeline persistence checks leave them alone.
@property (nonatomic, readonly, copy) NSString *sourceFilePath;
- (void)leaveFileMode;  // forget the file transcript so the timeline's can be restored

// Editing operations - return result dictionaries
// An error result while a transcription runs (its words are about to be replaced), else nil.
// The edit methods below return it themselves; performEditAsOneUndoStep checks it before opening an undo group.
- (NSDictionary *)refusalWhileTranscribing;
// Runs `edit` on the main thread as one undo step named `name` (Edit > Undo <name>), however
// many blades, deletes and pastes it makes. Refused while a transcription runs, before the
// group opens, so a refused edit leaves no empty undo step. A result without an error names
// the step in "undoStep". The RPCs and the editor's own Delete key, drag and buttons use it.
- (NSDictionary *)performEditAsOneUndoStep:(NSString *)name edit:(NSDictionary *(^)(void))edit;
- (NSDictionary *)deleteWordsFromIndex:(NSUInteger)startIndex count:(NSUInteger)count;
// The same, with a safer cut. padMs > 0 keeps at least that much audio after the word
// before and before the word after (the cut moves inward when they are closer), so a word
// time that is slightly off never clips a neighbour. snap @"silence" moves each cut to the
// quietest point known within ±padMs of its edge (±150 ms when padMs is 0): the middle of
// the pause between the words, from the word times and the detected silences. padMs 0 and
// snap nil or @"none" cut exactly as -deleteWordsFromIndex:count:.
- (NSDictionary *)deleteWordsFromIndex:(NSUInteger)startIndex count:(NSUInteger)count
                                 padMs:(double)padMs snap:(NSString *)snap;
// Words that need not be next to each other: one cut per run of neighbours, latest first.
- (NSDictionary *)deleteWordsAtIndexes:(NSIndexSet *)indexes;
- (NSDictionary *)moveWordsFromIndex:(NSUInteger)startIndex count:(NSUInteger)count toIndex:(NSUInteger)destIndex;

// Engine selection
@property (nonatomic) SpliceKitTranscriptEngine engine; // default: SpliceKitTranscriptEngineWhisper (large-v3)
@property (nonatomic, copy) NSString *parakeetModelVersion; // @"v3" (multilingual) or @"v2" (English)
@property (nonatomic, copy) NSString *whisperModel; // @"large-v3" (highest quality) or @"large-v3-turbo" (faster)
// The engine as transcript state and the RPCs name it: fcpNative, appleSpeech, parakeet, whisper.
- (NSString *)engineIdentifier;
// Puts the open panel's engine dropdown and speaker checkbox in step with `engine`
// after it was changed from outside the panel (the transcript.setEngine RPC).
- (void)refreshEngineControls;

// Silence operations
@property (nonatomic) double silenceThreshold;  // seconds, default 0.3
- (void)detectSilences;                          // recompute silences from word timings
- (void)redetectSilencesAndRefreshUI;            // detectSilences + rebuild text view
- (NSDictionary *)deleteAllSilences;
- (NSDictionary *)deleteSilencesLongerThan:(double)minDuration;

// Speaker assignment
- (void)setSpeaker:(NSString *)speaker forWordsFrom:(NSUInteger)startIndex count:(NSUInteger)count;

// Search
- (NSDictionary *)searchTranscript:(NSString *)query;

// Playhead sync
- (void)updatePlayheadHighlight:(double)timeInSeconds;

@end

#endif /* SpliceKitTranscriptPanel_h */
