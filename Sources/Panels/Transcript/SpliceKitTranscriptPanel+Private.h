//
//  SpliceKitTranscriptPanel+Private.h
//  Private declarations shared by SpliceKitTranscriptPanel.m and the files split out of it
//  (listed in SOURCES.txt right after it).
//  The functions and variables below were file-static before SpliceKitTranscriptPanel.m
//  was split. They are declared hidden so they stay out of the dylib's exported symbols.
//

#ifndef SpliceKitTranscriptPanel_Private_h
#define SpliceKitTranscriptPanel_Private_h

// The imports SpliceKitTranscriptPanel.m has always been compiled with.
#import "SpliceKitTranscriptPanel.h"
#import "SpliceKitTranscriptDiagnostics.h"
#import "SpliceKit.h"
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import "SpliceKitTime.h"
#import "SpliceKitProcess.h"

@interface SpliceKitTranscriptPanel (TextViewCallbacks)
- (void)handleClickAtCharIndex:(NSUInteger)charIdx;
- (void)handleDeleteKeyInTextView;
- (void)handleDropOfWordStart:(NSUInteger)srcStart count:(NSUInteger)srcCount atCharIndex:(NSUInteger)charIdx;
- (NSUInteger)wordIndexAtCharIndex:(NSUInteger)charIdx;
- (NSRange)selectedWordRange;
- (void)focusSearchField;
@end

@interface SpliceKitTranscriptTextView : NSTextView <NSDraggingSource>
@property (nonatomic, weak) SpliceKitTranscriptPanel *transcriptPanel;
@property (nonatomic) BOOL isDragging;
@property (nonatomic) NSPoint dragOrigin;
@end

@interface SpliceKitTranscriptWord ()
// The word as transcribed, in sourceWords: a word on the timeline is a placement of it
// (see -placeWordsFromTimeline). Weak: sourceWords holds it.
@property (nonatomic, weak) SpliceKitTranscriptWord *sourceWord;
@end

@interface SpliceKitTranscriptPanel () <NSTextViewDelegate, NSWindowDelegate, NSSearchFieldDelegate>
@property (nonatomic, strong) NSPanel *panel;
// Every control of the editor. It sits docked in FCP's main window, or in `panel` when
// the editor cannot dock.
@property (nonatomic, strong) NSView *editorView;
@property (nonatomic, strong) SpliceKitTranscriptTextView *textView;
@property (nonatomic, strong) NSScrollView *scrollView;
@property (nonatomic, strong) NSTextField *statusLabel;
@property (nonatomic, strong) NSProgressIndicator *spinner;
@property (nonatomic, strong) NSButton *refreshButton;
@property (nonatomic, strong) NSTimer *playheadTimer;

// Removes these silences from the timeline (latest first) and re-reads the words' positions.
- (NSDictionary *)deleteSilences:(NSArray<SpliceKitTranscriptSilence *> *)silences;

// Search & Filter UI
@property (nonatomic, strong) NSSearchField *searchField;
@property (nonatomic, strong) NSPopUpButton *filterPopup;
@property (nonatomic, strong) NSButton *deleteResultsButton;
@property (nonatomic, strong) NSButton *deleteSilencesButton;
@property (nonatomic, strong) NSTextField *resultCountLabel;
@property (nonatomic, strong) NSButton *prevResultButton;
@property (nonatomic, strong) NSButton *nextResultButton;

// Data
@property (nonatomic, readwrite) SpliceKitTranscriptStatus status;
@property (nonatomic, readwrite, strong) NSMutableArray<SpliceKitTranscriptWord *> *mutableWords;
@property (nonatomic, readwrite, strong) NSMutableArray<SpliceKitTranscriptSilence *> *mutableSilences;
// Every word the last run transcribed, with its place in its media file. mutableWords is
// where those words play on the timeline now, placed again after every edit (and after an
// undo or an edit made in Final Cut Pro), so a deleted word comes back when its media does.
// Guarded by @synchronized (self.mutableWords) like mutableWords.
@property (nonatomic, strong) NSMutableArray<SpliceKitTranscriptWord *> *sourceWords;
// The timeline as it was when mutableWords was last placed (-timelineSignature), and how many
// transcribed words were on none of its clips then.
@property (atomic, copy) NSString *placedTimelineSignature;
@property (atomic) NSUInteger wordsNotOnTimeline;
@property (nonatomic, readwrite, copy) NSString *fullText;
@property (nonatomic, readwrite, copy) NSString *errorMessage;

// Transcription tracking
@property (nonatomic, strong) NSMutableArray *pendingTranscriptions;
@property (nonatomic) NSUInteger completedTranscriptions;
@property (nonatomic) NSUInteger totalTranscriptions;
@property (nonatomic) BOOL suppressTextViewCallbacks;

// Search state
@property (nonatomic, strong) NSMutableArray<NSValue *> *searchResultRanges; // NSRange values
@property (nonatomic) NSInteger currentSearchIndex;
@property (nonatomic, copy) NSString *currentSearchQuery;
@property (nonatomic, copy) NSString *currentFilter; // "all", "pauses", "lowConfidence"

// Progress bar
@property (nonatomic, strong) NSProgressIndicator *progressBar;

// Playhead tracking — stores the last highlighted word range to avoid clearing the whole document
@property (nonatomic) NSRange lastPlayheadHighlightRange;

// Options menu
@property (nonatomic, strong) NSPopUpButton *enginePopup;
// parakeetModelVersion is declared in the public header so the transcript.setEngine RPC can set it.

// The command-line engine a Parakeet/Whisper run uses, set by -prepareCLIEngine at the start
// of each run: its user-facing name, --model value, model download size and whether it
// labels speakers. cliEngineNotice says when Whisper was missing and Parakeet ran instead.
@property (atomic, copy) NSString *cliEngineName;
@property (atomic, copy) NSString *cliModelArg;
@property (atomic, copy) NSString *cliModelSize;
@property (atomic) BOOL cliSpeakers;
@property (atomic, copy) NSString *cliEngineNotice;

// Speaker diarization (macOS 26+)
@property (nonatomic, strong) NSButton *speakerDetectionCheckbox;
@property (nonatomic) BOOL speakerDetectionEnabled;

// Frame rate for timecodes
@property (nonatomic) double frameRate;
@property (nonatomic) BOOL suppressPersistenceWrites;
@property (nonatomic, copy) NSString *lastRestoredSequenceKey;
// NO until a timeline run read the sequence's frame duration; getState then
// reports the rate as unknown instead of the 24 fps default.
@property (nonatomic) BOOL frameRateKnown;
@property (nonatomic, readwrite, copy) NSString *sourceFilePath;
// Live progress for getState: the helper's last PROGRESS line and when the run began.
@property (atomic, copy) NSString *progressMessage;
@property (atomic) double progressFraction;
@property (atomic, strong) NSDate *transcriptionStartDate;
// Clips/files a timeline run left out, with the reason (no audio track, missing,
// the helper could not read it). Reported by getState so a partial transcript says so.
@property (atomic, copy) NSArray<NSDictionary *> *skippedSources;
// Each run takes a number; a helper that finishes after a newer run started (a
// forced re-run over a stuck one) drops its result instead of overwriting.
@property (atomic) NSUInteger runGeneration;
@property (atomic, strong) NSTask *activeHelperTask;
// Word-edge refinement (SpliceKitTranscriptPanel+Alignment.m): what the last run did, the
// voiced spans no word covers (in source time, like sourceWords; guarded by
// @synchronized (self.mutableWords)) and where they play on the timeline now.
@property (atomic, readwrite, copy) NSDictionary *alignmentReport;
@property (nonatomic, strong) NSMutableArray<SpliceKitTranscriptWord *> *sourceSpeechWithoutWords;
@property (atomic, copy) NSArray<NSDictionary *> *speechWithoutWordsOnTimeline;
@end

#pragma GCC visibility push(hidden)

#pragma mark - Defined in SpliceKitTranscriptPanel.m

extern Class SFSpeechRecognizerClass;
extern Class SFSpeechURLRecognitionRequestClass;
void SpliceKitTranscript_loadSpeechFramework(void);
BOOL SpliceKitTranscript_isSpeakerDiarizationAvailable(void);
NSString *SpliceKitTranscript_timecodeFromSeconds(double seconds, double fps);
extern NSPasteboardType const SpliceKitTranscriptWordDragType;
extern NSString *const FCPAttrItemType;
extern NSString *const FCPAttrWordIndex;
extern NSString *const FCPAttrSilenceIndex;
extern NSString *const FCPAttrSpeakerName;
extern NSString *const FCPAttrSegmentStartIndex;
extern NSString *const FCPAttrSegmentEndIndex;

#pragma GCC visibility pop

// Implemented in SpliceKitTranscriptPanel.m, called from another file.
@interface SpliceKitTranscriptPanel ()
- (void)persistTranscriptStateForCurrentSequence;
- (void)loadSavedEngineChoice;
- (void)saveEngineChoice;
- (void)performSearchHighlighting;
- (void)scrollToCurrentSearchResult;
- (void)assignSpeakers;
+ (NSString *)audioProblemForFileAtPath:(NSString *)path;
- (NSDictionary *)deleteTimelineRange:(double)deleteStart end:(double)deleteEnd;
- (NSString *)problemCuttingFrom:(double)start to:(double)end timeline:(id)timeline;
- (void)clearSelectionAndRangeOfTimeline:(id)timeline;
- (NSString *)selectPrimaryStorylinePieceFrom:(double)start to:(double)end timeline:(id)timeline;
- (void)setPlayheadToTime:(double)seconds;
- (void)adoptWordsAsSourceWords;
- (BOOL)placeWordsFromTimeline;
- (void)refreshWordPositionsIfTimelineChanged;
@end

// Implemented in SpliceKitTranscriptPanel+UI.m, called from another file.
@interface SpliceKitTranscriptPanel (UI)
- (void)setupPanelIfNeeded;
- (void)updateSpeakerCheckboxState;
- (void)selectEnginePopupForCurrentEngine;
- (void)rebuildTextView;
- (void)startPlayheadTimer;
- (void)stopPlayheadTimer;
- (void)updateStatusUI:(NSString *)message;
- (void)openSpeechRecognitionSettings;
- (void)setErrorState:(NSString *)error;
@end

// Implemented in SpliceKitTranscriptPanel+Clips.m, called from another file.
@interface SpliceKitTranscriptPanel (Clips)
- (NSArray *)collectClipInfosForSequence:(id)sequence primaryObject:(id)primaryObject errorMessage:(NSString **)errorMessageOut;
- (BOOL)effectiveRangeForTimelineObject:(id)item
                          primaryObject:(id)primaryObject
                                  start:(double *)startOut
                               duration:(double *)durationOut;
- (void)performTimelineTranscription;
- (NSArray *)anchoredItemsForTimelineItem:(id)item;
- (BOOL)readTimeRange:(NSString *)selectorName of:(id)object into:(CMTimeRange *)out;
- (id)transcriptAssetCandidateForClipInfo:(NSDictionary *)clipInfo assetsSelector:(SEL)assetsSel;
- (NSString *)mediaPathForTranscriptAsset:(id)asset;
@end

// Implemented in SpliceKitTranscriptPanel+Engines.m, called from another file.
@interface SpliceKitTranscriptPanel (Engines)
- (void)requestSpeechAuthorizationWithCompletion:(void(^)(BOOL authorized))completion;
- (void)performFCPNativeTranscription;
- (void)performAppleSpeechTranscription;
- (void)transcribeAudioFile:(NSURL *)audioURL
              timelineStart:(double)timelineStart
                  trimStart:(double)trimStart
               trimDuration:(double)trimDuration
                 clipHandle:(NSString *)clipHandle
                 completion:(void(^)(NSArray<SpliceKitTranscriptWord *> *, NSError *))completion;
@end

// Implemented in SpliceKitTranscriptPanel+Alignment.m, called from another file.
#pragma GCC visibility push(hidden)
// The word-aligner helper (SpliceKit_findHelperTool; SPLICEKIT_WORD_ALIGNER_PATH overrides).
NSString *SpliceKitTranscript_wordAlignerPath(void);
// Runs it on one media file. words: {word, startTime, endTime} in file seconds. Returns its
// JSON ({words, speechWithoutWords, analysis}) or nil with *errorOut set.
NSDictionary *SpliceKitTranscript_runWordAligner(NSString *helper, NSString *mediaPath,
                                                 NSArray<NSDictionary *> *words, NSString **errorOut);
#pragma GCC visibility pop
@interface SpliceKitTranscriptPanel (Alignment)
// After any engine produced a run's words (in mutableWords, before they are adopted):
// refines their edges per media file unless alignment is @"none", records alignmentReport
// and the speech-without-words spans, then calls `finish` on the main queue. clipInfos:
// the run's clips (mediaURL, mediaOrigin, rateFactor); nil in file mode.
- (void)refineWordEdgesForClips:(NSArray<NSDictionary *> *)clipInfos then:(dispatch_block_t)finish;
- (void)forgetAlignment;
- (void)placeSpeechWithoutWordsOnClips:(NSArray<NSDictionary *> *)clips frame:(double)frame;
- (NSArray<NSDictionary *> *)speechWithoutWordsSourceDictionaries;
- (void)restoreSpeechWithoutWordsFromDictionaries:(NSArray *)dicts;
- (void)addAlignmentStateTo:(NSMutableDictionary *)state windowStart:(double)windowStart windowEnd:(double)windowEnd;
@end

// Implemented in SpliceKitTranscriptPanel+Parakeet.m, called from another file.
@interface SpliceKitTranscriptPanel (Parakeet)
- (void)performParakeetTranscription;
- (void)transcribeFileWithParakeet:(NSURL *)audioURL timelineStart:(double)timelineStart generation:(NSUInteger)generation;
@end

// Implemented in SpliceKitTranscriptTextView.m, called from another file.
@interface SpliceKitTranscriptTextView ()
- (void)setupDragTypes;
@end

#endif /* SpliceKitTranscriptPanel_Private_h */
