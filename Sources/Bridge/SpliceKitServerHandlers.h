//
//  SpliceKitServerHandlers.h
//  SpliceKit - Bridge handlers and helpers defined in SpliceKitServer.m (and its
//  SpliceKitServer*.m / SpliceKitFeature*.m companion files) that other files call
//  directly (in-process, without going through the socket).
//
//  Every declaration here must match its definition; the defining files import
//  this header so the compiler checks both sides.
//

#ifndef SpliceKitServerHandlers_h
#define SpliceKitServerHandlers_h

#import <Foundation/Foundation.h>

#pragma mark - Dispatcher

// The universal dispatcher: routes any {"method", "params"} request to its handler.
NSDictionary *SpliceKit_handleRequest(NSDictionary *request);

#pragma mark - Timeline

NSDictionary *SpliceKit_handleTimelineAction(NSDictionary *params);
NSDictionary *SpliceKit_handleTimelineGetDetailedState(NSDictionary *params);
NSDictionary *SpliceKit_handleTimelineGetMarkers(NSDictionary *params);
NSDictionary *SpliceKit_handleTimelineGetClipInfo(NSDictionary *params);
NSDictionary *SpliceKit_handleTimelineCaptureClipFrame(NSDictionary *params);
NSDictionary *SpliceKit_handleTimelineSelectItems(NSDictionary *params);
NSDictionary *SpliceKit_handleTimelineTrimClip(NSDictionary *params);
NSDictionary *SpliceKit_handleTimelineBeginEdit(NSDictionary *params);
NSDictionary *SpliceKit_handleTimelineEndEdit(NSDictionary *params);
NSDictionary *SpliceKit_handleDirectTimelineAction(NSDictionary *params);
NSDictionary *SpliceKit_handleNativeCaptionsRemove(NSDictionary *params);
NSDictionary *SpliceKit_serverStructureGenerateCaptions(NSDictionary *params);
NSDictionary *SpliceKit_serverStructureRemove(NSDictionary *params);
NSDictionary *SpliceKit_handleSpineGetItems(NSDictionary *params);
NSDictionary *SpliceKit_handleSpineReorder(NSDictionary *params);
NSDictionary *SpliceKit_handleDetectSceneChanges(NSDictionary *params);
NSDictionary *SpliceKit_handleBatchExport(NSDictionary *params);
NSDictionary *SpliceKit_handleExportRange(NSDictionary *params);
NSDictionary *SpliceKit_handleExportStatus(NSDictionary *params);

#pragma mark - Playback

NSDictionary *SpliceKit_handlePlayback(NSDictionary *params);
NSDictionary *SpliceKit_handlePlaybackSeek(NSDictionary *params);
NSDictionary *SpliceKit_handlePlaybackGetPosition(NSDictionary *params);
NSDictionary *SpliceKit_handlePlaybackSetRate(NSDictionary *params);
NSDictionary *SpliceKit_handlePlaybackShuttle(NSDictionary *params);

#pragma mark - Effects, Transitions, Titles

NSDictionary *SpliceKit_handleEffectsListAvailable(NSDictionary *params);
NSDictionary *SpliceKit_handleEffectsApply(NSDictionary *params);
NSDictionary *SpliceKit_handleTransitionsList(NSDictionary *params);
NSDictionary *SpliceKit_handleTransitionsApply(NSDictionary *params);
NSDictionary *SpliceKit_handleTitleInsert(NSDictionary *params);
NSDictionary *SpliceKit_handleSubjectStabilize(NSDictionary *params);
void SpliceKit_installEffectDragSwizzlesNow(void);

#pragma mark - Menus, FCPXML, Music

NSDictionary *SpliceKit_handleMenuExecute(NSDictionary *params);
NSDictionary *SpliceKit_handleProjectOpen(NSDictionary *params);
NSDictionary *SpliceKit_handleProjectRename(NSDictionary *params);
NSDictionary *SpliceKit_handleClipRename(NSDictionary *params);
NSDictionary *SpliceKit_handleFCPXMLImport(NSDictionary *params);
NSDictionary *SpliceKit_handleFCPXMLExport(NSDictionary *params);
NSDictionary *SpliceKit_handlePasteboardImportXML(NSDictionary *params);
NSArray<NSDictionary *> *SpliceKit_windowSnapshotOffMain(void);
NSString *SpliceKit_filesystemPathFromParam(id value);
NSDictionary *SpliceKit_handleFlexMusicListSongs(NSDictionary *params);
NSDictionary *SpliceKit_handleMontageAnalyze(NSDictionary *params);

#pragma mark - Mixer

void SpliceKit_installMixerSkimHooks(void);
id SpliceKit_getMasterAudioDest(void);
BOOL SpliceKit_mixerSetStaticChannelValue(id channel, double value);
BOOL SpliceKit_removeChannelKeyframes(id channel);
BOOL SpliceKit_mixerWriteAutomationPoint(id clip, id channel, double value);
NSDictionary *SpliceKit_handleMixerGetState(NSDictionary *params);
NSDictionary *SpliceKit_handleMixerSetSolo(NSDictionary *params);
NSDictionary *SpliceKit_handleMixerSetMute(NSDictionary *params);
NSDictionary *SpliceKit_handleMixerApplyBusEffect(NSDictionary *params);
NSDictionary *SpliceKit_handleMixerOpenBusEffect(NSDictionary *params);
NSDictionary *SpliceKit_handleMixerSetBusEffectEnabled(NSDictionary *params);
NSDictionary *SpliceKit_handleMixerRemoveBusEffect(NSDictionary *params);

#endif /* SpliceKitServerHandlers_h */
