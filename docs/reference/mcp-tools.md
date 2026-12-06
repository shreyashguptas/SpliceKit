# MCP Tools Reference

Every tool the SpliceKit MCP server registers, by area. The operating essentials (session
start, select-before-acting, undo, the core workflows) are in
[.claude/CLAUDE.md](../../.claude/CLAUDE.md); the server's own map of which tool to pick for
which task is its `instructions` (also served as the `splicekit://config/instructions`
resource). Each tool's docstring is the authoritative description of its arguments; this page
says what each one is for.

`tests/test_docs_tool_names.py` checks that every registered tool appears on this page.

## Contents

1. [Session and bridge](#session-and-bridge)
2. [Timeline actions](#timeline-actions)
3. [Reading the timeline](#reading-the-timeline)
4. [Playhead, selection and range](#playhead-selection-and-range)
5. [Editing by handle](#editing-by-handle)
6. [Projects, library and browser](#projects-library-and-browser)
7. [Effects, transitions, color and titles](#effects-transitions-color-and-titles)
8. [Audio and the mixer](#audio-and-the-mixer)
9. [Markers and SRT](#markers-and-srt)
10. [Transcript and captions](#transcript-and-captions)
11. [Scenes, beats, music and song structure](#scenes-beats-music-and-song-structure)
12. [Import, export and interchange](#import-export-and-interchange)
13. [Final Cut Pro's UI](#final-cut-pros-ui)
14. [Lua](#lua)
15. [Objects, runtime and escape hatches](#objects-runtime-and-escape-hatches)
16. [Debugging](#debugging)
17. [Plugins](#plugins)

---

## Session and bridge

- `bridge_status()` — is SpliceKit running; SpliceKit and FCP version info. Call it first.
- `bridge_alive()` — cheap liveness probe that does not touch FCP's main thread.
- `bridge_describe(method="", safety="")` — metadata for every known RPC method: safety
  classification, one-line summary, source (builtin/plugin); filter by method or safety.
- `bridge_safety_tags()` — what each safety classification used by `bridge_describe` means.
- `async_status()` — in-flight RPCs dispatched with `async=true`, with elapsed time.
- `events_subscribe(patterns=["command.*", "crash"])` — limit the bridge events this
  connection receives (exact type, `prefix.*` or `*`); without a subscription all are delivered.
- `events_unsubscribe()` — remove this connection's event allowlist.
- `events_status()` — this connection's current event subscription.
- `background_render_status()` — FCP's live background-render state.
- `background_render_control(action="hold_off" | "low_overhead", seconds=30)` — a short,
  reversible throttle on background rendering while editing.

### Deploy & Restart FCP
```
deploy_and_restart()                 # build, deploy, kill FCP, relaunch, wait for bridge
deploy_and_restart(skip_build=True)  # just restart FCP (skip make deploy)
```

### SpliceKit options

```
get_bridge_options()                                # see all configurable options
set_bridge_option("effectDragAsAdjustmentClip", True)   # drag effects to create adjustment clips
set_bridge_option("viewerPinchZoom", True)              # trackpad pinch-to-zoom on viewer
set_bridge_option("videoOnlyKeepsAudioDisabled", True)  # keep audio disabled in video-only mode
set_bridge_option("suppressAutoImport", True)           # stop auto-opening Import window on card/camera mount
set_bridge_option_value("defaultSpatialConformType", "fill")  # default new clips to Fill (crop to fill frame)
set_bridge_option_value("defaultSpatialConformType", "none")  # default new clips to None (native resolution)
set_bridge_option_value("defaultSpatialConformType", "fit")   # restore FCP default (Fit)
```

---

## Timeline actions

FCP's own commands on the current selection and playhead go through a family of dispatchers.
Each takes an action name; the names each one accepts are listed in its docstring.

- `timeline_navigation_action(action)` — move the playhead, change the selection, or change
  what the timeline shows (nextEdit, selectClipAtPlayhead, zoomToFit, toggleSnapping...).
  Changes no project content.
- `timeline_edit_action(action)` — change the timeline without removing anything: markers,
  effects, titles, ranges, paste, appendEdit / insertEdit (addMarker, addColorBoard,
  addBasicTitle, setRangeStart...).
- `timeline_destructive_action(action)` — delete, cut, blade, replace, trim or retime
  (delete, blade, trimToPlayhead, retimeSlow50, replaceWithGap, overwriteEdit...).
- `history_action("undo" | "redo")` — undo or redo the last timeline edit.
- `playback_action(action)` — transport without changing content (playPause, goToStart,
  nextFrame...).
- `timeline_action(action, dry_run=False)` — the legacy catch-all that accepts all of the
  above by name.
- `batch_timeline_actions(actions, undo_name="Batch Actions")` — a JSON list of timeline and
  playback actions run in one call and one undo step.
- `set_playback_speed(rate=1.5)` or `set_playback_speed(action="faster" | "slower" | "stop")`
  — play at an exact rate, or shuttle along the J/L speed ladders.
- `direct_timeline_action(action=..., ...)` — Flexo's parameterized action methods with real
  arguments (below).

### All timeline actions

The names `timeline_action` accepts, grouped. The split between the narrower dispatchers is
in their docstrings.

| Category | Actions |
|----------|---------|
| Blade | blade, bladeAll |
| Markers | addMarker, addTodoMarker, addChapterMarker, deleteMarker, nextMarker, previousMarker, deleteMarkersInSelection |
| Transitions | addTransition |
| Navigation | nextEdit, previousEdit, selectClipAtPlayhead, selectToPlayhead |
| Selection | selectAll, deselectAll |
| Edit | delete, cut, copy, paste, undo, redo, pasteAsConnected, replaceWithGap, copyTimecode |
| Edit Modes | connectToPrimaryStoryline, insertEdit, appendEdit, overwriteEdit |
| Effects | pasteEffects, pasteAttributes, removeAttributes, copyAttributes, removeEffects |
| Insert | insertGap, insertPlaceholder, addAdjustmentClip |
| Trim | trimToPlayhead, extendEditToPlayhead, trimStart, trimEnd, joinClips, nudgeLeft, nudgeRight, nudgeUp, nudgeDown |
| Color | addColorBoard, addColorWheels, addColorCurves, addColorAdjustment, addHueSaturation, addEnhanceLightAndColor, balanceColor, matchColor, addMagneticMask, smartConform |
| Volume | adjustVolumeUp, adjustVolumeDown |
| Audio | expandAudio, expandAudioComponents, addChannelEQ, enhanceAudio, matchAudio, detachAudio |
| Titles | addBasicTitle, addBasicLowerThird |
| Speed | retimeNormal, retimeFast2x/4x/8x/20x, retimeSlow50/25/10, retimeReverse, retimeHold, freezeFrame, retimeBladeSpeed, retimeSpeedRampToZero, retimeSpeedRampFromZero |
| Keyframes | addKeyframe, deleteKeyframes, nextKeyframe, previousKeyframe |
| Rating | favorite, reject, unrate |
| Range | setRangeStart, setRangeEnd, clearRange, setClipRange |
| Clip Ops | solo, disable, createCompoundClip, autoReframe, breakApartClipItems, synchronizeClips, openClip, renameClip, addToSoloedClips, referenceNewParentClip, changeDuration |
| Storyline | createStoryline, liftFromPrimaryStoryline, overwriteToPrimaryStoryline, collapseToConnectedStoryline, toggleClipConnections (FCP 13: Disconnect/Reconnect Clip) |
| Audition | createAudition, finalizeAudition, nextAuditionPick, previousAuditionPick |
| Captions | addCaption, splitCaption, resolveOverlaps |
| Multicam | createMulticamClip |
| Show/Hide | showVideoAnimation, showAudioAnimation, soloAnimation, showTrackingEditor, showCinematicEditor, showMagneticMaskEditor, enableBeatDetection, showPrecisionEditor, showAudioLanes, expandSubroles, showDuplicateRanges, showKeywordEditor |
| View | zoomToFit, zoomIn, zoomOut, verticalZoomToFit, zoomToSamples, toggleSnapping, toggleSkimming, toggleClipSkimming, toggleAudioSkimming, toggleInspector, toggleTimeline, toggleTimelineIndex, toggleInspectorHeight, beatDetectionGrid, timelineScrolling, enterFullScreen, timelineHistoryBack, timelineHistoryForward |
| Project | duplicateProject, snapshotProject, projectProperties |
| Library | closeLibrary, libraryProperties, consolidateEventMedia, mergeEvents, deleteGeneratedFiles |
| Render | renderSelection, renderAll |
| Export | exportXML, shareSelection |
| Find | find, findAndReplaceTitle |
| Reveal | revealInBrowser, revealProjectInBrowser, revealInFinder, moveToTrash |
| Keywords | showKeywordEditor, removeAllKeywords, removeAnalysisKeywords |
| Other | analyzeAndFix, backgroundTasks, recordVoiceover, editRoles, hideClip, addVideoGenerator |

### Playback actions

playPause, goToStart, goToEnd, nextFrame, prevFrame, nextFrame10, prevFrame10, playAroundCurrent

`playback_action`'s docstring lists the rest (playReverse, playFromStart, playInToOut, loop,
the playRate* ladder, fastForward, rewind, stopPlaying).

### Direct Timeline Actions (`direct_timeline_action`)

Calls Flexo's parameterized `action*` methods directly on FFAnchoredTimelineModule
with real arguments. More powerful than the simple responder-chain `timeline.action`.

#### Retiming (direct control)
```
direct_timeline_action(action="retimeSetRate", rate=0.5, ripple=True)
direct_timeline_action(action="retimeSpeedRamp", to_zero=True)
direct_timeline_action(action="retimeInstantReplay", rate=0.5, add_title=True)
direct_timeline_action(action="retimeJumpCut", frames_to_jump=5)
direct_timeline_action(action="retimeRewind", speed=2.0)
direct_timeline_action(action="insertFreezeFrame")
```

#### Markers (programmatic manipulation)
```
direct_timeline_action(action="changeMarkerType", type_="chapter")
direct_timeline_action(action="changeMarkerName", name="Intro", marker="obj_5")
direct_timeline_action(action="markMarkerCompleted", completed=True)
```

#### Audio (precise control)
```
direct_timeline_action(action="changeAudioVolume", amount=-6.0, relative=True)  # amount is dB here
direct_timeline_action(action="applyAudioFadesDirect", fade_in=True, duration=0.5)
direct_timeline_action(action="setBackgroundMusic", enabled=True)
```

#### Other direct actions
```
direct_timeline_action(action="addKeywords", keywords='["Interview", "B-Roll"]')  # JSON string
direct_timeline_action(action="removeEffectByID", effect_id="HEFlowTransition")
direct_timeline_action(action="createCompoundClipDirect")                      # no name sheet
direct_timeline_action(action="retimeHoldPreset", duration=1.0)                 # at the playhead
direct_timeline_action(action="alignToMusicMarkers")
direct_timeline_action(action="duplicateCaptions", language="es", format_="SRT")
```

#### By handle instead of the selection
```
direct_timeline_action(action="retimeReverse", handles=["obj_3"])          # reverse that clip
direct_timeline_action(action="breakApartClipItems", handles=["obj_9"])    # break apart a compound clip
```
`handles` (a list, a JSON array or a comma-separated string) makes those clips the selection
first, then runs the action on them. A handle that is not a clip in the open project refuses
the whole call, with nothing changed.

#### Raw selector fallback
```
direct_timeline_action(selector="someTimelineModuleSelector:")   # sent to FFAnchoredTimelineModule with nil arguments
```

---

## Reading the timeline

- `get_timeline_clips(limit=100, include_connected=True, include_markers=True)` — everything
  in the current timeline: spine clips, connected clips and markers, each with a handle. A
  clip disconnected with Final Cut Pro 13's Disconnect/Reconnect Clip
  (`timeline_edit_action("toggleClipConnections")`) is listed with the connected clips with
  Parent `free`: it stays in place instead of moving with a clip.
- `analyze_timeline()` — duration, clip count, pacing stats, potential issues (short clips,
  gaps, flash frames).
- `verify_action(description="after blade")` — capture timeline state for before/after
  verification.
- `get_clip_effects(handle="")` — effects on a clip (the first selected one without a handle):
  names, IDs, classes, handles.

### Look inside a clip
```
get_timeline_clips()                      # find the clip's handle
get_clip_info("obj_12")                   # Info inspector fields + (SpliceKit) placement, effects, title text, markers, transcript words, a frame image
capture_clip_frame("obj_12")              # one frame drawn by FCP's renderer (effects, titles, B-roll over it); no playhead move,
                                          # works with FCP in the background or on another desktop Space; at most 960 px wide
capture_clip_frame("obj_12", source="viewer")  # a screenshot of the Viewer instead: moves the playhead and restores it,
                                          # waits (render_timeout, 5 s) for the new frame; stale:true if it never came
```
`get_clip_info` never moves the playhead: its frame is decoded from the source media file (no effects), and the
tool returns it as MCP image content. Titles, generators and gap clips have no source media file and say so; a
compound clip (FCP: reference clip, its `isReferenceClip` flag, verified on 12.3; a multicam or synchronized clip
answers the same flag) has no single one, so `get_clip_info` reports no source file and no frame for it
(`capture_clip_frame` renders it as the project shows it) and `get_timeline_clips` marks it [reference clip].
`kind`, handles and `timings` are SpliceKit bookkeeping, not FCP terms.

### Check the edit for mistakes
```
check_timeline()                                   # the whole timeline: one summary line per kind, then each finding
check_timeline(start_seconds=40, end_seconds=70)   # only findings in that range
check_timeline(min_clip_frames=2, format="json")   # every finding as JSON
```
Run it after each editing pass, before reporting the edit as done. Read-only, no rendering: it reads
the timeline once (`timeline.getDetailedState`), the SpliceKit transcript once (`transcript.getState`,
when it is ready) and, with `check_media` (default on), each media clip's source file
(`timeline.getClipInfo` without a frame, at most 150 clips). It reports `flash_frame` (a clip or gap
clip shorter than `min_clip_frames` frames, default 3, at the project's frame rate), `gap` (a gap clip
on the primary storyline, and whether the timeline starts or ends with one; a gap covered by connected
video is only a note), `disabled_clip` (Clip > Disable), `missing_media` (the source file is not on
disk), `clipped_word` (a primary-storyline cut inside a word, 20 ms tolerance, and a word whose start
a cut removed) and `hard_audio_cut` (info: a straight cut between two clips with audio and no
transition). Each finding has a severity (error / warning / info), timeline seconds and timecode
(non-drop-frame from the timeline's start), the clips' handles and names, and a fix naming the tool
(`trim_clip`, `select_clips` + `timeline_destructive_action("delete")`, `get_audio_levels`...).
The transcript cuts a word whose end an edit removed at the edit point, so a lost word ending cannot
be seen from it: listen, or read the outgoing clip's end with `get_audio_levels`. A word only counts
at a cut when it comes from the media of a clip at that cut (known from the media check), so a
connected voice-over's words are not reported at cuts between clips of picture.

### Review a range: what it shows, says and sounds like
```
review_range(40, 55)                     # clips, words said, 3 rendered frames, loudness, check_timeline
review_range(40, 55, frames=6, target_lufs=-16, check=False)
```
One call after an edit, to see whether it came out right: the clips in the range (every lane), the
words said there (the SpliceKit transcript, when ready), `frames` frames Final Cut Pro renders,
evenly spaced, each as `analyze_frame`'s reading (exposure, cast, flat black...), the range's sound
rendered by FCP (`export_range`'s pipeline) and measured as `measure_loudness` does, and what
`check_timeline` finds in the range. Nothing on the timeline changes; the rendered WAV is removed.
Read-only.

### Read a frame as scopes
```
analyze_frame("obj_12")                    # the clip's midpoint, as FCP's renderer draws it
analyze_frame("obj_12", time_seconds=14.5) # a time inside the clip
analyze_frame(time_seconds=14.5)           # the primary-storyline clip at that time
analyze_frame(format="json")               # the frame at the playhead, the numbers as JSON
```
Scopes as numbers for one frame of the edit, drawn by Final Cut Pro's renderer (the
`capture_clip_frame` path: effects, titles and B-roll over the clip included; no playhead move) and
measured by SpliceKit: Rec.709 luma (mean, median, a 10-bucket histogram, % clipped at >= 0.98 and
crushed at <= 0.02), average R, G, B and the R-G / B-G balance (a cast indicator), mean HSV
saturation, and the share of coloured pixels within ±10° of the vectorscope's skin-tone line (123°
in YUV), with a plain reading ("bright, 4.2% highlights clipped, slight blue cast"). Read-only.
Raw RPC: `timeline.captureClipFrame` (source "render"), which writes the PNG the tool decodes.

### Hear the audio of the clips
```
get_audio_levels("obj_12")                        # one clip (+ its primary-storyline neighbours, summary only, for the cuts)
get_audio_levels(start_seconds=40, end_seconds=70) # every clip with audio in a timeline range
get_audio_levels()                                 # the whole timeline (first 100 clips with audio)
get_audio_levels("obj_12", detail="full")          # the raw per-slice arrays as JSON
```
SpliceKit's own measurement of each clip's source audio, as numbers: per clip the peak and RMS
level per slice (50 ms by default, longer for clips over 30 s so no clip reports more than 600
slices) in dBFS (0 = full scale; -100 is the floor for a slice with no sample above 1e-5), placed
in timeline seconds, with the seconds below the silence threshold (RMS under -50 dBFS by default)
at the clip's start and end, the slices at full scale (peak >= -0.1 dBFS: possible clipping), the
loudest moment, and the RMS of the first and last 100 ms (or one slice, whichever is longer). The
answer carries a sparkline per clip and a waveform strip as inline MCP image content (one row per
lane, light = peak, dark = RMS, red = full scale, white = straight cuts). For neighbouring
primary-storyline clips that were both analysed it reports the outgoing clip's end against the
incoming clip's start and the jump in dB, or that a transition sits on the cut (FCP crossfades
attached audio there, which is not checked). Read-only.

Not Final Cut Pro's audio meters (the mix during playback) and not its timeline waveforms (which
follow the clip's volume and effects): the levels are those of the source media file as decoded by
SpliceKit's `audio-levels` helper (`helpers/audio-levels.swift`, built by `make install`), so FCP's
volume, fades, effects, retiming and the mix of all concurrent clips are NOT applied, the same way
`get_clip_info`'s frame is the raw footage. Channels are pooled, never mixed: a slice's peak is the
loudest sample in any channel and its RMS is over all channels' samples (for a file with one audio
track, the figures ffmpeg's volumedetect gives; a clip line saying mixdownMono fell back to the
decoder's mono mixdown, which reads 3 dB high on dual-mono files). The mapping assumes normal speed
(100%); `retimed` is FCP's own flag (`isRetimed`; a frame-rate conform was seen to set it by itself
on 12.3, and the note compares two readings of the media file's video, its average frame rate and the
rate its shortest frame duration corresponds to, with the project's rate, saying when it cannot tell
which one FCP's Rate Conform goes by) when the clip object answers
one, and "unknown" otherwise. The clip's start point in its source media is read from FCP's
`clippedRange` (else `trimStartTime` / `trimmedOffset`) against the media's start timecode
(`unclippedRange.start`), the same reading the transcript panel uses; when none answers, the levels start
at the file's start and the answer says so. Transitions,
gap clips, titles and generators have no audio of their own; a compound or multicam clip has no
single source file; both are listed as skipped. A harsh audio cut: read the outgoing clip's end and the jump
(a single handle brings its neighbours along), then `trim_clip`, a fade
(`direct_timeline_action("applyAudioFadesDirect")` on the selected clip) or `changeAudioVolume`, and
read again. `slice`, `edge window`, `jump` and the sparkline are SpliceKit bookkeeping, not FCP
terms. Raw RPC: `timeline.getAudioLevels`.

### Measure the loudness of a mix (EBU R128)
```
measure_loudness(path="/tmp/mix.wav")                         # integrated LUFS vs -14 (YouTube), true peak, LRA, flags
measure_loudness(path="/tmp/mix.wav", target_lufs=-23)        # EBU R128 broadcast target
measure_loudness(path="/tmp/mix.wav", start_seconds=30, end_seconds=90)   # one range of the file
measure_loudness(path="", voice_path="/tmp/dialogue.wav", music_path="/tmp/music.wav")
                                                              # voice-minus-music gap of two role stems
measure_loudness(path="/tmp/mix.wav", voice_path=..., music_path=..., min_voice_gap_lu=12, detail="full")
measure_loudness(from_timeline=True)                          # the open project's whole mix, rendered by FCP
measure_loudness(from_timeline=True, start_seconds=30, end_seconds=90)    # a range of the timeline
```
EBU R128 loudness of an audio or media file on disk, per ITU-R BS.1770-4: integrated loudness
(K-weighted, gated at -70 LUFS and 10 LU below), loudness range (LRA, EBU Tech 3342), short-term
(3 s) and momentary (400 ms) maxima, true peak (dBTP, 4x oversampled below 96 kHz) and sample peak,
and a short-term loudness curve (a sparkline; `detail="full"` adds the curve, at most 600 points,
and every flagged range as JSON). Flags, with times in file seconds: **clipping** (true peak above
-1 dBTP), **level jumps** (short-term loudness moving more than 6 LU within 400 ms, with the 3 s
before and after; not where the quieter side is below -50 LUFS) and the **whole mix off target**
(more than 1 LU from `target_lufs`). With `voice_path` and `music_path` (two stems of the same
range, e.g. the dialogue and music roles exported separately) it reports the gap in LU wherever
the voice speaks (its momentary loudness within 15 LU of its integrated loudness), each stem
measured over the speech in the 3 s around that moment, with the minimum, the median and the
ranges where the music comes within `min_voice_gap_lu` (default 10) of the voice.

Given a file it reads that file only and never talks to Final Cut Pro. With `from_timeline=True`
it measures the open timeline instead: `start_seconds` / `end_seconds` are timeline seconds
(default the whole project), rendered with `export_range`'s pipeline to a temporary WAV that is
removed afterwards; times in the answer count from `start_seconds`. Live, the fixture project's
-33 dBFS tone bed read -33.0 LUFS through FCP's render. For stems, export by roles and measure the
files. The measurement runs in SpliceKit's `loudness` helper
(`helpers/loudness.swift`, built by `make tools` into `build/loudness`; `make deploy` copies it to
`~/Applications/SpliceKit/tools`). The server looks in `$SPLICEKIT_TOOLS_DIR` first, then
`build/`, `~/Applications/SpliceKit/tools` and `~/Library/Application Support/SpliceKit/tools`.
A mono file is one channel, as BS.1770 and ffmpeg's `ebur128` read it (3 LU below the same
signal on both channels of a stereo file). The 1 kHz EBU Tech 3341 tones read -23.0 and
-33.0 LUFS, and the results agree with ffmpeg's `ebur128` within 0.3 LU (`tests/test_loudness.py`).
Read-only.

---

## Playhead, selection and range

### Playhead & Selection
```
get_playhead_position()              # current time, duration, frame rate, playing state
get_selected_clips()                 # selected clips in timeline (spine + connected, marked "connected": true)
list_markers()                       # all markers: time, kind, name, completion, handle
list_markers(kind="chapter")         # filter by kind: standard, todo, chapter, keyword, analysis
add_markers_at_times("5.0, 12.0")    # batch standard markers at timeline seconds (JSON form too)
seek_to_time(3.5)                    # jump to 3.5 seconds instantly (faster than stepping)
```
`add_markers_at_times` places every marker in one undo step (Edit > Undo reverts the whole batch).
`get_timeline_clips()` also lists connected clips (titles, B-roll, music on lanes != 0, with
the spine index they are anchored to) and markers; raw RPC: `timeline.getDetailedState` returns
`connectedItems` + `markers`, `timeline.getMarkers` returns markers only.

- `select_clips(handles=["obj_12"], mode="replace" | "add" | "remove")` — select clips by
  handle without moving the playhead; an empty list deselects everything.
- `select_clip_in_lane(lane=1)` — select the clip at the playhead in a lane (1 above the
  primary storyline, -1 below, 0 the primary storyline).

### Set in/out range programmatically
```
set_timeline_range(start_seconds=5.0, end_seconds=10.0)  # mark in at 5s, out at 10s
timeline_action("setRangeStart")   # mark in at current playhead
timeline_action("setRangeEnd")     # mark out at current playhead
timeline_action("clearRange")      # remove range selection
```

---

## Editing by handle

- `blade_at_times([3.0, 6.0, 9.0])` — blade at many timeline times in one call.
- `begin_edit(name="Rough cut")` / `end_edit()` — everything between the two is one Edit >
  Undo step; always call `end_edit`, also after an error.

### Trim a clip to an exact time
```
get_timeline_clips()                                              # find the clip's handle
trim_clip("obj_12", edge="end", to_seconds=8.0, dry_run=True)     # plan: before/projected ranges
trim_clip("obj_12", edge="end", to_seconds=8.0)                   # ripple trim the end edit point to 8.0s
```
This is FCP's default trim, a ripple edit (dragging a clip's start or end point with the Select tool):
subsequent clips move so no gap is left, and connected clips move with the clips they are attached to.
A start-point trim on the primary storyline keeps the clip in place and changes its duration.
`delta_seconds=-0.5` works too (negative = edit point earlier). Each trim is one undo step (Edit >
Undo shows the name SpliceKit passes, "Trim"; inside a `begin_edit` group, that group's step). Undo with `history_action("undo")`.

### Move clips to a new position
```
get_timeline_clips()                                     # find the handles
move_clips(["obj_7"], before="obj_2", dry_run=True)      # plan: the new order, nothing changed
move_clips(["obj_7"], before="obj_2")                    # clip 7 now plays right before clip 2
move_clips(["obj_4", "obj_9"], after="obj_1")            # two clips, in that order, after clip 1
move_clips(["obj_3", "obj_1", "obj_2"])                  # every clip, in the new order: a full reorder
```
Primary-storyline clips only (gaps count as clips); connected clips travel with the clip they are
attached to. With neither `before` nor `after`, the clips go to the end. One call is one undo step,
"Shuffle Clips" in Edit > Undo; inside a `begin_edit` group it joins that group, so one undo
reverts the whole group. Every transition on the primary storyline is removed by the move; the
answer says how many, and undo brings them back. Undo with `history_action("undo")`.

### Roll, slip and slide by an exact amount
```
roll_edit("obj_12", edge="end", delta_seconds=0.5, dry_run=True)  # plan: both clips, media handles, FCP's limit
roll_edit("obj_12", edge="end", to_seconds=8.0)          # the edit after clip 12 moves to 8.0s
slip_clip("obj_12", delta_seconds=1.0)                   # same place and length, 1s later in the source
slide_clip("obj_12", delta_seconds=-0.5)                 # clip moves 0.5s earlier between its neighbours
```
These use Final Cut Pro's own Roll, Slip and Slide trims (the Trim tool), checked first against
FCP's own limit:
- **Roll** moves the edit point between a clip and its neighbour (`"end"` is the edit with the
  next clip, `"start"` the edit with the previous one). One clip gets longer by exactly what
  the other loses; nothing else moves.
- **Slip** keeps the clip's place and length and moves its start and end in the source media
  (+ shows later media). No other storyline clip moves; clips connected to it stay on the same
  frames of its media, so they move by -delta on the timeline.
- **Slide** moves a primary-storyline clip between its neighbours: the previous clip's end
  and the next clip's start adjust, and the project length is unchanged.

A move the media cannot cover is refused with nothing changed. The error gives each clip's
media handles (head and tail seconds) and what FCP allows. A transition on the edit point,
or a missing neighbour, is refused too. Amounts are snapped to whole frames. Each call is
one undo step ("Roll", "Slip" or "Slide"), or joins an open `begin_edit` group.

### Freeze frame and speed ramp by handle
```
freeze_frame(handle="obj_12", at_seconds=14.0, duration_seconds=1.5)   # hold the frame at 14.0s for 1.5s
freeze_frame(at_seconds=14.0, dry_run=True)                              # the spine clip at 14.0s; check only
speed_ramp("obj_12", from_rate=1.0, to_rate=0.25, steps=4, dry_run=True) # 100%, 75%, 50%, 25%
speed_ramp("obj_12", from_rate=0.5, to_rate=2.0)                         # 5 steps, ripple on
direct_timeline_action(action="retimeReverse", handles=["obj_12"])       # reverse, by handle
```
`freeze_frame` inserts FCP's freeze frame at the exact frame and then trims it to
`duration_seconds`; it returns the freeze frame's handle. The freeze replaces the held frame,
so later clips ripple by `duration_seconds` minus one frame. `speed_ramp` splits the clip's
content into `steps` equal parts, each at a constant speed. The speeds step evenly from
`from_rate` to `to_rate` (1.0 = 100%, range 0.02-20), with FCP's speed transitions between
them. The clip must be at one constant speed first. For a ramp to or from a stop, use
`direct_timeline_action("retimeSpeedRamp", to_zero=True)`. Each call is one undo step.

### Compound clips and multicam angles by handle
```
create_compound_clip(["obj_4", "obj_5", "obj_6"], name="Intro")  # one compound clip in their place
list_multicam_angles("obj_8")                                     # angles: number, angle ID, name; active ones
set_multicam_angle("obj_8", angle="Cam B")                        # whole clip to Cam B (video + audio)
set_multicam_angle("obj_8", angle=2, at_seconds=31.0, audio=False) # cut at 31s, switch video only after it
```
- `create_compound_clip` replaces the clips, and the clips connected to them, with one
  compound clip. It returns the new clip's handle and name. Gaps alone are refused.
- `set_multicam_angle` takes an angle's name, its angle ID or its 1-based number. With
  `at_seconds` it is FCP's Cut and Switch: the clip is cut there, and the part after the
  cut switches. It reads the active angles back to confirm the switch.

### Add a source clip, or a range of it, to the timeline
```
browser_list_clips()                                                       # name, event, handle, isProject
add_clip_to_timeline("obj_5", edit="connect", start_seconds=12, end_seconds=18, at_seconds=45, dry_run=True)
add_clip_to_timeline("obj_5", edit="connect", start_seconds=12, end_seconds=18, at_seconds=45)
add_clip_to_timeline("obj_5", edit="insert", at_seconds=0)                 # whole clip, the effect of Insert (W) at 0s
add_clip_to_timeline("obj_5", edit="append")                               # whole clip, the effect of Append (E)
```
Check `isProject` before using a row: a project sits in the browser next to the source
clips but it is a whole timeline, and these tools refuse it. Open it with
`open_project(name)` instead. An exact project name always beats a longer one that merely
contains it, so `open_project("QA Timeline")` opens that and not "QA Timeline 1".
SpliceKit writes the range to FCP's pasteboard and uses FCP's Edit > Paste (`insert`: into the primary
storyline at the playhead, later clips move right) or Edit > Paste as Connected Clip (`connect`: a
connected clip at the playhead; FCP picks the lane); `append` moves the playhead to the end of the
primary storyline, pastes there and leaves the playhead there. For insert and connect this is FCP's
three-point edit: source start + end, playhead as the timeline point. `start_seconds`/`end_seconds` are
the equivalent of a browser range selection (Set Range Start I / End O), counted from the clip's first
frame; `at_seconds` moves the playhead first; `backtimed=True` (connect only, the effect of Connect to
Primary Storyline - Backtimed, Shift-Q) puts the end of the range at the playhead. No overwrite: FCP has
no paste that overwrites (FCP's own E/W/Q/D on the browser's current selection are
`timeline_edit_action("appendEdit" | "insertEdit" | "connectToPrimaryStoryline")` and
`timeline_destructive_action("overwriteEdit")`). The answer re-reads the timeline and reports the placed
clip as `get_timeline_clips()` does, whether its duration matches the range and its position the target
(within two frames, at least 50 ms), and anything else the edit created. The pasteboard is replaced.
The edit is a single paste, so `history_action("undo")` removes it in one step.

- `browser_append_clip(handle)` — append a whole browser clip at the end of the primary
  storyline (FCP: Append, E); a shortcut for `add_clip_to_timeline(edit="append")`.

---

## Projects, library and browser

- `open_project(name, event="")` — open a project by name (an exact name beats a longer one
  that contains it).
- `rename_project(name, new_name, event="")` — rename a project, one undo step; refuses a name
  another project in its event already has.
- `rename_clip(handle, new_name)` — rename a timeline or browser clip by handle, one undo step
  (the media file keeps its name).
- `get_active_libraries()` — the libraries open in FCP.
- `is_library_updating()` — whether any library is being updated or saved.
- `browser_list_clips(event="")` — what is in the browser: name, event, duration, handle,
  and whether each row is a project; for clips also `keywords`, `keywordRanges`, `rating`
  (favorite / reject / partly ... / mixed / none), `ratingRanges` and `notes`.

### Keywords, ratings and notes

By a browser clip's handle (`browser_list_clips`), no selection needed. Ranges are seconds
from the clip's first frame; leave them out for the whole clip. Each change is one undo step.

```
add_keywords("obj_5", ["interview", "Ada"])                      # the whole clip
add_keywords("obj_5", ["good take"], start_seconds=12, end_seconds=31)
set_rating("obj_5", "favorite", start_seconds=12, end_seconds=31)
set_rating("obj_7", "reject")
set_clip_notes("obj_5", "Best answer at 0:14")
browser_search(keywords=["interview"], rating="favorite", min_duration=5)
remove_keywords("obj_5", ["Ada"])                                # or no keywords: all of them
```

- `add_keywords(handle, keywords, start_seconds=None, end_seconds=None, dry_run=False)` —
  keyword ranges, as the Keyword Editor adds them; a new keyword becomes a Keyword Collection.
- `remove_keywords(handle, keywords=[], start_seconds=None, end_seconds=None, dry_run=False)` —
  the named keywords, or every keyword on the clip when none are named.
- `set_rating(handle, rating="favorite" | "reject" | "none", start_seconds=None,
  end_seconds=None, dry_run=False)` — Favorite, Reject or Unrate a clip or a range of it.
- `set_clip_notes(handle, notes, dry_run=False)` — the clip's Notes; an empty string clears them.
- `browser_search(text="", keywords=[], rating="", min_duration=None, max_duration=None,
  event="")` — source clips whose name, notes or keywords contain `text`, that carry all of
  `keywords`, with that rating (favorite, reject, none, hide_rejected), and within the length
  limits. Read-only.

### Put a clip into a library, and take one back out
```
import_media(path="/path/to/clip.mov", event="My Event")   # add footage to an event
import_media(path="/path/to/clip.mov", media="link")       # leave the file where it is (default copies it in)
remove_browser_clip(name="clip", event="My Event")         # the exact inverse; file on disk untouched
remove_browser_clip(name="Old Cut", include_projects=True) # a project is a whole timeline: opt in
remove_browser_clip(name="clip", dry_run=True)             # see what would go first
cleanup_temp_projects(dry_run=True)                        # SpliceKit's own leftovers, nothing of yours
cleanup_temp_projects()                                    # move them to the library trash
```
`remove_browser_clip` refuses a name that matches more than one item and tells you which
ones matched — pass `event=` or a handle to say which. `cleanup_temp_projects` only ever
matches names SpliceKit generates itself ("SK Structure 1271", "_SKPaste_8180",
"SpliceKit Caption Import 7362"), whole-name, number required; a project of yours called
"SK Structure notes" is left alone, and an empty event is never removed.

- `import_url(url, mode="import_only" | "insert_at_playhead" | "append_to_timeline",
  target_event="", title="", highest_quality=False, wait_until_complete=True)` — download a
  media URL (direct link, YouTube, Vimeo) and import it; optionally place it on the timeline.
- `import_url_status(job_id)` — status of a URL import job.
- `cancel_import_url(job_id)` — cancel an in-flight URL import job.

### Roles, sharing and new projects

```
assign_role("audio", "Dialogue")     # assign audio role
assign_role("video", "Titles")       # assign video role
share_project("Export File (default)…")  # a named destination, as File > Share lists it
share_project()                      # whichever one FCP marks "(default)"; opens the Export sheet
create_project()                     # create new project
create_event()                       # create new event
create_library()                     # create new library
```

### Dual timeline

A floating second timeline window.

- `dual_timeline_status()` — the primary/secondary timeline panes and which one has focus.
- `dual_timeline_open(source="primary", focus=False)` — open the secondary timeline window.
- `dual_timeline_sync_root(source="primary")` — clone the source pane's root into the
  secondary timeline.
- `dual_timeline_open_selected_in_secondary(source="primary")` — open the selection in the
  secondary timeline.
- `dual_timeline_focus(pane="primary" | "secondary")` — focus a pane so later commands target it.
- `dual_timeline_close(focus_primary=True)` — hide the secondary window.
- `dual_timeline_toggle_panel(panel, pane="secondary")` — toggle a pane-local panel
  (browser, timelineIndex, audioMeters, effectsBrowser, transitionsBrowser).

---

## Effects, transitions, color and titles

These need a selection first (`select_clips([handle])`).

- `list_effects(type="filter" | "generator" | "title" | "audio" | "all", filter="")` — the
  effects installed in FCP, with their whole effect IDs. Final Cut Pro 13's MotionVFX library
  (mFlare 2, mFilmLook, mTracker 3D, mRotoAI, ...) is listed with `Cloud:` IDs; one marked
  `[needs download]` is a placeholder until its template is downloaded. Only Final Cut Pro's
  own copy can download it (the download signs in with the App Store account, which the
  patched copy cannot load); it lands in ~/Movies/Motion Templates, which both copies share,
  so download it there and it works here. `apply_effect`, `add_title`, `insert_title` and
  `apply_transition` refuse a placeholder with that explanation instead of adding a broken
  effect. `list_titles` marks them the same way.
- `apply_effect(name="Gaussian Blur")` or `apply_effect(effectID=...)` — apply a video
  effect, generator or title to the selected clips.
- `batch_apply_effect(name=..., clip_count=0)` — one effect on each primary-storyline clip
  from the playhead on, one undo step.
- `batch_color_correct(correction="addColorBoard", clip_count=0)` — one color correction on
  each targeted primary-storyline clip.
- `insert_title(name="Basic Title")` or `insert_title(effect_id=...)` — insert a title or
  generator at the playhead (FCP's Connect Title). For an exact place, words and settings,
  see [Titles and generators](#titles-and-generators).
- `get_title_text()` — text, font and size of the selected Motion title.
- `stabilize_subject()` — track a subject in the selected clip (Vision framework) and apply
  inverse position keyframes so it stays fixed on screen.

### Titles and generators

By handle, no selection needed. Each change is one undo step.

```
list_titles(kind="title", filter="lower third")       # every installed template: category, theme, effect ID
add_title(name="Essential Lower Third", at_seconds=12, duration_seconds=4, lane=2,
          text_fields=["Ada Lovelace", "Mathematician"],
          parameters={"Bar Color": "#1E90FF", "Title Animation": "Slide"}, dry_run=True)
add_title(...)                                        # same, without dry_run: the answer gives the handle
get_title_parameters("obj_9")                         # text fields + every inspector setting
set_title_parameters("obj_9", text="Grace Hopper", font="Futura", bold=True, size=80,
                     color="#FFD400", parameters={"Build In": False})
```

- `list_titles(kind="title" | "generator" | "all", filter, category, theme)` — Apple's and your
  own Motion templates. Many share a name ("Bug", "Left", "Upper" are each in a dozen themes):
  the theme tells them apart, the effect ID names one exactly.
- `add_title(name | effect_id, at_seconds, duration_seconds, lane, text / text_fields, font,
  size, bold, italic, color, alignment, parameters, kind, category, theme, dry_run)` — connects
  the title at `at_seconds` (timeline seconds as `get_timeline_clips` reports them; default the
  playhead) for `duration_seconds` (default 10), snapped to frames, on `lane` (1, 2, ... above,
  -1, ... below; default the lowest free lane above). It is styled before it is connected, so
  "Add Title" / "Add Generator" in Edit > Undo removes it whole. Refused, with nothing changed:
  a name several templates share (the answer lists them), a lane that already holds a clip in
  that time range, lane 0, a time outside the primary storyline, and any bad value below.
- `get_title_parameters(handle)` — each text field (words, font, size, bold / italic, color,
  alignment) and each published parameter: its kind (menu with its options, checkbox, color,
  number with its range, percent 0-100, angle in degrees, point), its value, and a keyframe
  count when it is animated.
- `set_title_parameters(handle, text / text_fields, font, size, bold, italic, color,
  alignment, parameters, dry_run)` — `text_fields` takes strings in field order or objects
  `{"index": 1, "text": ..., "color": ...}`; the top-level style keys apply to field 0.
  `parameters` takes `{inspector label: value}`: a menu by option text, a checkbox true / false,
  a color `#RRGGBB`, a number (percent 0-100, angle in degrees), a point `[x, y]`. Every value
  is checked first (unknown labels and menu options come back with the list); a keyframed
  parameter is left alone. One undo step, "Set Title Text" or "Edit Title" (or part of an
  open `begin_edit` group); undo, redo and undo again restore words, style and settings.

### Color grading and format by handle

By a timeline clip's handle (`get_timeline_clips`), no selection needed. The color tools add
Final Cut Pro's own effect to the clip when it has none, and adding plus setting is one undo
step; values left out keep what the clip has, and a keyframed value is refused. Each answer
reads the values back from Final Cut Pro.

```
set_color_wheels("obj_12", shadows={"hue": 210, "amount": 0.15},
                 highlights={"hue": 40, "amount": 0.1}, temperature=5600, saturation=0.1)
set_color_curves("obj_12", luma=[[0, 0], [0.25, 0.2], [0.75, 0.8], [1, 1]])
apply_lut("obj_12", "/path/to/SLog3-to-709.cube", input_space="Rec. 709")
set_project_format(1080, 1920)                  # vertical HD; frame_rate only while empty
set_spatial_conform("obj_12", "fill")            # fill the new frame, crop the sides
get_project_format()
```

- `set_color_wheels(handle, master, shadows, midtones, highlights, temperature, tint, hue,
  saturation, dry_run)` — each wheel takes `{"hue": degrees, "amount": 0-1, "saturation":
  -1..1, "brightness": -1..1}` (hue is the puck's direction, amount how far it is pushed,
  0 = no cast; saturation and brightness 0 = unchanged). `temperature` Kelvin 2500-10000
  (5000 neutral), `tint` -50..50, `hue` the global rotation in degrees, `saturation` a
  shortcut for the master wheel's.
- `set_color_curves(handle, luma, red, green, blue, dry_run)` — each curve as `[[x, y], ...]`
  0-1 with x increasing; (0, 0) and (1, 1) are added when no point is at x = 0 or 1. A curve
  you pass replaces that curve's points.
- `apply_lut(handle, lut_path, input_space="", output_space="", dry_run=False)` — the Custom
  LUT effect with that file. FCP reads LUTs from ~/Library/Application Support/ProApps/Custom
  LUTs, so a file elsewhere is copied there first (the copy stays after an undo).
  `input_space` / `output_space` pick the Convert menus by option text; a name the menu lacks
  is refused with the options before anything changes (no effect added, no file copied).
- `set_spatial_conform(handle, mode="fit" | "fill" | "none", dry_run=False)` — Video inspector
  > Spatial Conform > Type.
- `get_project_format()` — the open project's width, height, orientation, frame rate, color
  space, render format, audio rate, and whether it is empty.
- `set_project_format(width, height, frame_rate=None, dry_run=False)` — the open project's
  resolution, e.g. 1080x1920 vertical; even pixel counts. A different frame rate is refused
  once the project has clips (Final Cut Pro's rule). One undo step.

### Inspector properties
```
get_inspector_properties()                    # read all properties of selected clip
get_inspector_properties("transform")         # just transform (position, rotation, scale)
get_inspector_properties("compositing")       # opacity, blend mode
set_inspector_property("opacity", 0.5)        # set opacity to 50%
set_inspector_property("volume", -6.0)        # set audio volume
set_inspector_property("positionX", 100.0)    # move clip position
```

### Keyframes on a clip by handle
```
set_keyframes("obj_12", "scale", [{"time": 10, "value": 100},
                                  {"time": 12, "value": 120, "interpolation": "smooth"}])   # push-in, 100% -> 120% over 2 s
set_keyframes("obj_12", "opacity", [{"time": 10, "value": 0}, {"time": 10.5, "value": 100}], dry_run=True)
get_keyframes("obj_12")                       # every keyframed property: time, value, interpolation
get_keyframes("obj_12", "volume")             # one property
clear_keyframes("obj_12", "scale")            # or "all"
```
No selection or playhead move; one undo step each ("Keyframe <property>", "Clear <property>
Keyframes"). Times are timeline seconds (as `get_timeline_clips` gives them), snapped to the
project's frames and refused outside the clip. Values are in the inspector's units: positionX /
positionY / anchorX / anchorY in pixels, scale / scaleX / scaleY and opacity in percent, rotation
in degrees, cropLeft / cropRight / cropTop / cropBottom as the Crop section shows them, volume in
dB. Interpolation is the move that leaves a keyframe: linear (default), smooth, ease_in,
ease_out, or hold (a second keyframe one frame before the next). `replace=True` (default)
removes the property's keyframes first.

### Transitions
```
list_transitions()                             # list all 376+ available transitions
list_transitions(filter="dissolve")            # filter by name or category
apply_transition(name="Flow")                  # apply by display name
apply_transition(name="Cross Dissolve")        # apply specific transition
apply_transition(effectID="HEFlowTransition")  # apply by effect ID
```

Transitions are applied at the current edit point. Navigate to an edit point first:
```
timeline_action("nextEdit")           # go to next edit point
apply_transition(name="Flow")         # apply Flow transition there
```

#### Freeze Extend (not enough media handles)
When clips don't have enough extra media beyond their edges for a transition, FCP normally
shows a dialog offering to ripple trim. SpliceKit adds a third option: **"Use Freeze Frames"**.

- **UI button**: Whenever the "not enough extra media" dialog appears (including manual use),
  a "Use Freeze Frames" button is added. It extends clip edges with freeze frames and
  re-applies the transition without shortening the project.
- **API parameter**: `freeze_extend=True` (the default) automatically extends with freeze frames:
```
apply_transition(name="Cross Dissolve", freeze_extend=True)  # auto freeze-extend if needed
```

This creates freeze frames at the outgoing clip's last frame and the incoming clip's first
frame, providing the media handles needed for the transition overlap.

**Final Cut Pro 13** shows no alert before the edit. When the clips have no spare media at the
cut, it overlaps (ripple trims) them right away, so the project gets shorter by the
transition's length, then asks "Clips were trimmed to create the transition." with Keep
Transition / Remove Transition. With `freeze_extend=True`, SpliceKit answers Keep Transition
(only that alert, and only just after its own transition call); the freeze-frame dialog path
above is 12.x only. When the clips do have spare media, the transition uses it and nothing
is trimmed.

- `apply_transition_to_all_clips()` — the default transition (Cross Dissolve) between every
  clip on the timeline.

---

## Audio and the mixer

`get_audio_levels` (above, under [Reading the timeline](#reading-the-timeline)) measures
levels; these tools change them. `direct_timeline_action` changeAudioVolume /
applyAudioFadesDirect work on the selected clip; the tools under
[A clip's audio by handle](#a-clips-audio-by-handle) work on any clip by handle.

- `mixer_get_state()` — every clip overlapping the playhead with its volume and
  volumeChannelHandle (SpliceKit's Audio Mixer).
- `mixer_set_volume(handle, volume_db=-6.0)` (or `volume_linear=0.5`) — set one clip's volume.
- `mixer_volume_begin(effect_stack_handle)` / `mixer_volume_end(effect_stack_handle)` —
  bracket a series of volume changes so they undo as one step.
- `mixer_set_all_volumes(volumes=[{"handle": "obj_42", "volumeDB": -6.0}])` — several faders
  at once.
- `mixer_set_solo(index=-1, role="", mode="toggle", solo=None)` — solo, unsolo or clear solo
  for a role fader.
- `mixer_set_mute(index=-1, role="", mode="toggle", muted=None)` — mute, unmute or clear mute
  for a role fader.
- `mixer_apply_bus_effect(effect_id="" | name="", role="", dry_run=False)` — apply an audio
  effect to a role's bus.
- `mixer_open_bus_effect(effect_index, role="")` — open FCP's editor window for a bus effect;
  `mixer_open_bus_effect(close=True)` closes the open audio effect editor windows.
- `mixer_set_bus_effect_enabled(effect_index, enabled=True, role="")` — enable or disable a
  bus effect.
- `mixer_remove_bus_effect(effect_index, role="")` — remove a bus effect.

### A clip's audio by handle

No selection or playhead move; each call is one undo step, and `dry_run=True` reports
without changing anything.

- `set_clip_volume(handle, db, dry_run=False)` — one flat level in dB (-96 = silent, at most
  +12); the clip's volume keyframes are removed. Undo name "Set Volume".
- `set_audio_fades(handle, fade_in_seconds=None, fade_out_seconds=None, dry_run=False)` — the
  fade handles at the ends of the clip's audio, as Modify > Adjust Audio Fades sets them; 0
  removes a fade, a fade left out is kept. Undo name "Audio Fades".
- `duck_audio(target_handles=None, target_role="music", under="dialogue", amount_db=-12,
  fade_seconds=0.3, padding_seconds=0.15, under_handles=None, source="auto",
  threshold_db=-40, min_gap_seconds=0.5, speech_ranges=None, dry_run=False)` — lowers the
  target clips (by handle, or every clip whose audio role starts with `target_role`) while the
  `under` clips speak, with volume keyframes: ramp down, hold, ramp back up. Speech comes from
  `speech_ranges`, else the timeline transcript when it is ready, else the speech clips' audio
  levels. Each clip is lowered from its own level, existing volume keyframes inside a duck
  included. Undo name "Duck Audio".
- `set_audio_enhancements(handle, loudness=None, loudness_uniformity=None, noise_removal=None,
  voice_isolation=None, hum_removal=None, dry_run=False)` — the Audio inspector's Audio
  Enhancements: each cleanup a percent 0-100, true / "on" or "off"; hum removal "off", "50Hz"
  or "60Hz". With nothing to change it reports the current settings. Undo name "Audio
  Enhancements".

---

## Markers and SRT

- `add_markers_at_times("5.0, 12.0")` — standard markers at timeline seconds, one undo step.
- `list_markers(kind="")` — all markers (standard, todo, chapter, keyword, analysis).
- `timeline_edit_action("addMarker" | "addChapterMarker" | "addTodoMarker")` — a marker at
  the playhead; `direct_timeline_action` changeMarkerName / changeMarkerType edit one.

### SRT Import
```
import_srt_as_markers(srt_content="1\n00:00:05,000 --> 00:00:10,000\nSubtitle text")
```
`import_srt_as_markers` is one undo step (all subtitles from the SRT land in a single Edit > Undo).

---

## Transcript and captions

SpliceKit's Text-Based Editor (not FCP's Transcribe to Captions). Guide:
[transcript-editing.md](../guides/transcript-editing.md).

### Text-based editing via transcript
```
open_transcript()                              # transcribe all clips on timeline
open_transcript(file_url="/path/to/video.mp4") # transcribe a specific file (a path, ~/..., or a file:// URL)
open_transcript(force_retranscribe=True)       # discard cache and re-transcribe (stops a run in progress)
open_transcript(primary_storyline_only=True)   # leave connected clips (B-roll, music) out; remembered
open_transcript(show=True)                     # also open the Transcript Editor (it stays closed otherwise)
open_transcript(wait=True)                     # return when it is ready (timeout_seconds=600), no polling
open_transcript(alignment="none")              # keep the engine's word times (default "refine": snapped to the audio)
open_transcript(verbatim=True)                 # word for word: keep um/uh, repeats, restarts (Whisper, Parakeet)
get_transcript()                               # first 1000 words + silences; status, skipped clips, progress
get_transcript(start_seconds=60, end_seconds=120, fields="text,startTime,endTime", words_only=True)
get_transcript(offset=1000)                    # next page (the answer says where the next page starts)
get_transcript(path="~/t.json")                # every word to a file (JSON for .json, else text); short answer
delete_transcript_words(start_index=5, count=3) # delete words 5-7 (removes video segment)
delete_transcript_words(start_index=5, count=3, pad_ms=40, snap="silence")  # cut in the pause, 40 ms clear of the neighbours
move_transcript_words(start_index=10, count=2, dest_index=3) # reorder clips
search_transcript("hello")                     # search for text in transcript
search_transcript("pauses")                    # find all silences/pauses
delete_transcript_silences()                   # batch-remove all silences from timeline
delete_transcript_silences(min_duration=1.0)   # remove only silences > 1 second
set_transcript_speaker(start_index=0, count=50, speaker="Host")  # label speakers
set_silence_threshold(threshold=0.5)           # recompute silences immediately (no re-transcription)
close_transcript()                             # close the Transcript Editor
```

Word edges are refined after every engine by default (`alignment="refine"`): the `word-aligner`
helper (no speech model, nothing downloaded) moves each word's start and end onto where the voice
starts and stops in the audio (up to 0.35 s earlier than the engine's time, or later by up to the
word's length) and never across a neighbour or a pause, with a 20 ms guard so a cut at the edge
never clips a consonant. Whisper's own edges were measured 373 ms off at the median (it folds
each pause into the next word); refined, 28 ms. It also reports voice that no word covers (over 0.25 s: a restart or
word the engine dropped); `get_transcript` lists each as a warning, "voice with no words at
12.3–12.9 s — a restart or word may be missing", together with how many words moved.
`alignment="none"` keeps the engine's times. `verbatim=True` decodes Whisper a second time, prompted
with disfluent text, and puts those words on the first pass's times (about twice as long); it
makes Parakeet keep its raw tokens, so "um", repeats and
restarts stay in the transcript instead of being tidied away. Asking for a setting the current
transcript was not made with transcribes again. `delete_transcript_words` takes `pad_ms` (keep at
least that much audio next to the words kept on each side; 0, the default, cuts exactly at the
word edges as before) and `snap="silence"` (move each cut to the quietest point of the pause,
within ±`pad_ms` or ±150 ms, never into a kept word); its answer's `cut` gives the times used.

Clips that cannot be transcribed are skipped and listed by `get_transcript` with the reason instead
of failing the run: no audio track (screen recordings), volume at or below -60 dB (a muted connected
clip), media that is missing or unreadable, or a file the transcriber cannot decode. File mode
(`file_url`) needs no project open and keeps its words until `open_transcript()` is called without a
file. A clip FCP rate-conforms (30 fps media in a 29.97 project) is mapped through the conform, so its
words land where they are heard. The raw `transcript.getState` takes `wordsOnly`, `fields`,
`startSeconds`/`endSeconds`, `offset`/`limit`, `includeSilences`, `includeText`, `includeGapBuckets`;
with none of them it returns the full state as before (a 40-minute transcript is ~1.8 M characters).

The Transcript Editor opens inside FCP's main window, in the top row between the Viewer and the
Inspector, from its toolbar button (Transcript) or `open_transcript(show=True)`; clicking the button
again closes it. `open_transcript()` alone transcribes without opening it, so an agent's work never
pops it open mid-edit. Background Tasks (Window > Background Tasks, ⌘9, or the toolbar's progress dial)
opens in the same row instead of as a floating window. Neither is saved into FCP's workspaces. The
editor has an **engine selector dropdown**:
- **Parakeet v3** (default) — NVIDIA Parakeet TDT 0.6B multilingual (25 languages), on-device via FluidAudio
- **Parakeet v2** — English-optimized variant, same speed
- **Apple Speech** — SFSpeechRecognizer (slower; SpliceKit requests on-device recognition)
- **FCP Native** — Built-in AASpeechAnalyzer

All clips are transcribed in a single batch process (model loaded once, reused across clips).
Speaker diarization is available with Parakeet engines (checkbox in UI).

Panel features:
- Shows transcribed text grouped by **speaker segments** with timecode ranges (HH:MM:SS:FF)
- **Silence markers** `[...]` shown inline between words where pauses are detected
- Click a word to jump the playhead to that time
- Click a silence marker to jump to that pause
- Select words and press Delete to remove those video segments (ripple delete)
- Select silence markers and press Delete to remove pauses
- Drag words to reorder clips on the timeline
- Current word is highlighted as playback progresses
- **Search bar** with text search and filter by Pauses or Low Confidence
- **Batch operations**: Delete all search results or delete all silences
- Result count with prev/next navigation (Cmd+F to focus search)

Deleting words performs: blade at start -> blade at end -> select segment -> delete
Moving words performs: blade + cut at source -> move playhead -> paste at destination

- `set_transcript_engine(engine="whisper" | "whisperLargeV3Turbo" | "parakeet" | "parakeetV2" | "fcpNative" | "appleSpeech")` —
  choose the speech recognition engine for the transcript panel. The default is Whisper
  large-v3 (most accurate, no speaker labels); Parakeet is the fastest and labels speakers.

### Captions

Guide: [captions.md](../guides/captions.md). Styled social captions are Motion titles;
native captions are FCP's own caption objects.

- `open_captions(style="", force_retranscribe=False)` / `close_captions()` — open (and start
  transcribing the timeline) or close the social captions panel. `file_url` is refused: the
  panel transcribes only the open timeline; a file goes through `open_transcript(file_url=...)`.
- `get_caption_state()`, `get_caption_styles()` — panel state and the style presets.
- `set_caption_style(preset_id=..., font_size=..., position=...)`,
  `set_caption_grouping(mode="social", max_words=3)` — style and word grouping.
- `set_caption_words(words)` — supply words with timing yourself (bypasses transcription).
- `generate_captions(style=..., position="center", animation="pop")` — styled word-by-word
  caption titles on the user's timeline; `verify_captions()` checks them.
- `generate_native_captions(grouping="word", language="en", format="SRT")` — FCP's native
  captions (FFAnchoredCaption) with word-level timing; `verify_native_captions()` lists them.
- `remove_captions(native=True, dry_run=False)` — delete caption items from the open
  sequence (native captions, or with `native=False` the social title captions).
- `export_captions_srt(path)`, `export_captions_txt(path)` — export the current captions.
- `cleanup_temp_projects(dry_run=False)` — remove scratch projects left by the caption and
  song-structure pipelines.

---

## Scenes, beats, music and song structure

Guides: [scene-and-beat-detection.md](../guides/scene-and-beat-detection.md),
[song-cut.md](../guides/song-cut.md),
[flexmusic-and-montage.md](../guides/flexmusic-and-montage.md).

### Scene Detection

Three tools share the same analysis: one timeline clip (or a file on disk), only the portion
of the media that clip actually uses. Reported cut times are **source media file seconds**, not
timeline seconds; `mark_scene_changes` and `blade_scene_changes` map them onto the clip.

**Target clip** (same resolution for detect / mark / blade): `handle` if given; else the sole
selected clip; else the primary-storyline clip under the playhead; else an error listing spine
candidates. There is no automatic "longest clip" fallback. A compound, multicam, or synchronized
clip is refused — pass `handle` to a specific inner clip or use `file_url` on the underlying file.

**`file_url`**: analyse a path directly (no timeline clip). Times are file seconds only;
`mark_scene_changes` and `blade_scene_changes` refuse this mode (nothing to map cuts onto).

Output includes the scanned window, e.g. `Clip used source media range: 0.000-12.012s`.

```
detect_scene_changes()                                    # read-only: list cuts + scores
detect_scene_changes(threshold=0.2)                       # more sensitive
detect_scene_changes(threshold=0.5, sample_interval=0.25) # less sensitive, faster
detect_scene_changes(handle="obj_12")                     # analyse this clip
detect_scene_changes(file_url="/path/to/footage.mov")     # file-only analysis

mark_scene_changes()                                      # markers at cuts (one undo step)
mark_scene_changes(handle="obj_12", threshold=0.2)
blade_scene_changes()                                     # blade at cuts (one undo step)
blade_scene_changes(handle="obj_12", sample_interval=0.25)
```

`detect_scene_changes(action=...)` with `markers` or `blade` is rejected; use
`mark_scene_changes()` or `blade_scene_changes()` instead.

### Beat Detection

Final Cut Pro's own beat map of the songs on the timeline (what its beat detection stores and
draws as the beat grid):
```
get_beat_grid()                                     # every song with a beat map: tempo, sections, every bar with its beats
get_beat_grid("obj_7")                              # one clip: its beat map, or why it has none
get_beat_grid(start_seconds=30, end_seconds=60)     # only the beats, bars and sections in that range
get_beat_grid(detail="sections")                    # tempo and sections only
get_beat_grid(detail="json")                        # every beat with index, bar, beat-in-bar, section, level, song time
```
Times are timeline seconds; bars and sections are numbered from the start of the song, so the
numbers survive a trim or a move. There is no per-beat strength in FCP's data: the hierarchy is the
strength (section start, downbeat, beat). The map is read fresh on every call, and FCP keeps it per
media file, so another copy of an analysed song has it too. Audio clips FCP can analyse but has not
are listed with the calls that run its detection
(`select_clips(handles=[...])`, then `timeline_action("enableBeatDetection")`); a clip with video
in it is never analysed by FCP. Read-only.

SpliceKit's own analysis of any audio file (no timeline needed):
```
detect_beats(file_path="/path/to/song.mp3")         # detect beats, bars, sections, BPM
detect_beats(file_path="song.mp3", sensitivity=0.8) # more sensitive
detect_beats(file_path="song.mp3", min_bpm=120, max_bpm=180) # for fast music
detect_beats(file_path="song.mp3", limit=32)        # show first 32 timestamps per kind; rest summarized
```
Built and installed with the other Swift helpers (`make tools` / `make install`).

- `analyze_song_structure(file_path)` — verse, chorus, bridge, intro and outro sections of a song.
- `beat_sync_blade(file_path, cut_on="bar", dry_run=False)` — detect a song's beats and blade
  the timeline at every beat, bar, section, downbeat or drop.
- `trim_clips_to_beats(grid="beat", randomize=False, dry_run=False)` — trim video clips so
  they end on the beat map of a beat-detected music clip already on the timeline.
- `sync_clips_to_song_beats(mode="beat", target_mode="auto", dry_run=False)` — the simpler
  wrapper over `trim_clips_to_beats` with editor-friendly defaults.
- `build_song_cut(pace="natural", ...)`, `assemble_random_clips_to_song_beats(grid=..., ...)`
  — a beat-synced cut from a song sequence and a footage sequence (see
  [song-cut.md](../guides/song-cut.md)).
- `song_structure_blocks(file_path, at_seconds=0.0)` — write the song's section labels as
  native captions in the timeline's caption lane.
- `remove_structure_blocks(dry_run=False)` — remove those labels, their storyline and the gap
  they appended (one undo step).
- `toggle_structure_blocks()` — despite the name, deletes the structure block storyline when
  one is there (not reversible; rebuild with `song_structure_blocks`).
- `song_structure_sections(file_path)` — show color-coded sections in a bar above the timeline.
- `sections_get()` — the sections currently in that bar; `sections_hide()` hides it.
- `flexmusic_list_songs(filter="")`, `flexmusic_get_song(song_uid)`,
  `flexmusic_get_timing(song_uid, duration_seconds)` — FlexMusic songs that fit any duration,
  and their beat, bar and section timing at a given length.
- `flexmusic_render_to_file(song_uid, duration_seconds, output_path, format="m4a")` — render
  a fitted song to an audio file.
- `flexmusic_add_to_timeline(song_uid, duration_seconds=0)` — add a FlexMusic song as
  background music.
- `montage_analyze_clips(event_name="")` — score browser clips for a montage.
- `montage_plan_edit(beats, clips, style="beat")` — an edit decision list mapping clips to
  beats (`beats` and `clips` are JSON arrays).
- `montage_assemble(edit_plan, project_name="Montage", song_file="")` — build the montage from
  that plan.
- `montage_auto(song_uid="", event_name="", style="bar")` — analyse, plan and assemble in one
  call (an empty `song_uid` picks a FlexMusic song by clip mood).

---

## Import, export and interchange

- `generate_fcpxml(project_name=..., frame_rate="24", items='[...]')` — valid FCPXML built
  with OpenTimelineIO (gaps, titles, transitions, markers).
- `paste_fcpxml(xml)` — FCPXML onto the open timeline through the pasteboard (no file, no
  dialog); see [fcpxml-paste.md](../internals/fcpxml-paste.md).
- `import_fcpxml(xml=... | path=..., internal=True, library="", wait_seconds=60)` and
  `import_fcpxml_status(job_id)` — import FCPXML from a file on this Mac or a string, as a job.

### Import an FCPXML file
```
import_fcpxml(path="~/Exports/Edit v2.fcpxml")          # read on the Mac side; no need to pass the XML inline
import_fcpxml(path="file:///Users/me/a%20b.fcpxml", library="My Library")
import_fcpxml_status(job_id="3f2a9c1e")                  # a job still running when the wait ended
```
Every import runs as a job (`fcpxml.import` with `async=true`); the tool waits up to `wait_seconds`
(60) and otherwise returns the job id. An FCPXML whose media sits on a network volume keeps FCP's
"Importing Remote Resources" sheet up for minutes: poll `import_fcpxml_status` (it answers off the
main thread and lists FCP's on-screen windows while the job runs) and never import the same file
again while it runs. The library is the one the XML's `<library location>` names when it is open,
else `library=`, else the first open library; the answer says which and why. `internal=True` (the
default) is the safe route: FCP's own open-file route (NSWorkspace `openFile:`, `internal=False`)
asks "Which library do you want to import … into?" in a modal panel that blocks the bridge, so
`internal=False` switches to the internal importer when the named library is open.

### Export FCPXML (No Dialog)
```
export_xml()                                       # export to /tmp/splicekit_export.fcpxml
export_xml(path="/tmp/my_project.fcpxml")           # export to custom path
```
Programmatic export — no save dialog. Returns the FCPXML file path.

### OpenTimelineIO Import & Export
```
export_otio()                                      # export to /tmp/splicekit_export.otio
export_otio(path="/tmp/my_project.otio")           # export as .otio (DaVinci Resolve native)
export_otio(path="/tmp/my_project.fcpxml")         # export as .fcpxml (native FCP exporter)
export_otio(path="/tmp/my_project.edl")            # export as EDL (Premiere/Resolve/Avid)
export_otio(path="/tmp/my_project.edl", rate=29.97) # EDL with explicit frame rate
export_otio(path="/tmp/my_project.aaf")            # export as AAF (Avid Media Composer)
import_otio(path="/tmp/from_resolve.otio")         # import .otio from DaVinci Resolve
import_otio(path="/tmp/project.fcpxml")            # import .fcpxml into FCP
import_otio(path="/tmp/premiere.edl", rate=29.97)  # import EDL from Premiere (set fps)
import_otio(path="/tmp/avid.aaf")                  # import AAF from Avid
import_otio(otio_json='{"OTIO_SCHEMA":...}')       # import raw OTIO JSON string
```

Universal timeline import/export via OpenTimelineIO. Handles all OTIO formats
AND FCPXML/EDL/AAF, replacing `import_fcpxml` / `export_xml` as the primary tools.
Enables timeline exchange with DaVinci Resolve, Premiere Pro, Avid Media Composer.

Supported formats:
- `.otio` — OpenTimelineIO native JSON (DaVinci Resolve, universal)
- `.fcpxml` — Final Cut Pro XML (uses FCP's native importer/exporter for full fidelity)
- `.edl` — CMX 3600 EDL (Premiere, Resolve, Avid — set `rate` for drop-frame)
- `.aaf` — Avid AAF (requires Avid-specific metadata on clips)
- `.otioz` / `.otiod` — OTIO bundles (media files must exist on disk)

`opentimelineio` and `otio-fcpx-xml-adapter` are in `mcp/requirements.txt`, so
`make mcp-setup` (and `make install`) put them in the MCP virtualenv. The EDL adapter is
the one optional extra: for `.edl`, run
`~/.venvs/splicekit-mcp/bin/python -m pip install otio-cmx3600-adapter`
(`otio-fcpxml-adapter`, the newer FCPXML adapter, works in place of the legacy one).
SpliceKit reads Final Cut Pro's FCPXML itself and only falls back to an adapter for
shapes it does not recognise. If `opentimelineio` is missing, `export_otio` /
`import_otio` say how to install it.

### Batch export clips individually
```
batch_export(folder="/path/to/output")                 # every clip on the timeline
batch_export(folder="/path/to/output", scope="selected")  # only the selected clips
```

`folder` is required. Without it the bridge would have to open a folder picker and wait
for someone to answer it, which parks FCP's main thread — a save/open panel cannot be
confirmed over the bridge at all, only cancelled. The folder is created if missing.

Each clip is exported individually with all effects/color grading baked in.
For each clip, SpliceKit:
1. Computes the clip's exact position in the timeline
2. Sets the in/out range (mark in/out) to the clip boundaries
3. Queues the export; the files appear in the folder as FCP renders them

It shares to your default share destination (File > Share > Add Destination), set to
save only while the batch is queued. The playhead is put back afterwards. The answer
names a job: `export_status("export-1")` reports when every file is written.

### Render a range of the timeline to a file (hear and see your own edit)
```
export_range(12.0, 18.0)                                # WAV of what the timeline plays there
export_range(12.0, 18.0, kind="video", path="/tmp/review/cut.mov")   # H.264 + AAC movie
export_range(0, 60, kind="both", wait_seconds=0)        # return at once with the job id
export_status("export-2")                               # state, %, each file's size and length
export_status()                                         # every export since FCP started
```

The same Share > Export File pipeline as File > Share, with no window: every effect,
title, volume change and the mix are applied. `kind="audio"` writes a 48 kHz stereo WAV,
`kind="video"` an H.264 movie with AAC audio at the project's size. The range is snapped
to frames and the file is exactly that long (FCP's out mark includes the frame under it,
so SpliceKit marks one frame before the end). The playhead is put back and the marked
range cleared. Your own Share destinations are not changed (it shares to a copy of Export
File), no file is opened or revealed when it is done, and an existing file is never
overwritten (`name 2`). `path` is a folder (ending in `/`, or existing) or a file whose
extension is replaced by the format's own; empty means a `SpliceKit Exports` folder in
the temporary directory. Opening or revealing a file is suppressed only inside a folder
an export is writing to, while it runs and for a minute after.

---

## Final Cut Pro's UI

### Universal Menu Access
```
execute_menu_command(["File", "New", "Project"])     # any menu item
execute_menu_command(["Modify", "Balance Color"])     # color correction
execute_menu_command(["View", "Playback", "Loop"])    # toggle loop
list_menus(menu="File")                               # discover menu items
list_menus(menu="Modify", depth=3)                    # see nested submenus
```

### Panels and workspaces
```
toggle_panel("videoScopes")          # show/hide video scopes
toggle_panel("inspector")            # toggle inspector
toggle_panel("effectsBrowser")       # effects browser
set_workspace("colorEffects")        # switch workspace layout
```

### Tool selection
```
select_tool("blade")     # switch to blade tool
select_tool("trim")      # switch to trim tool
select_tool("range")     # switch to range selection
select_tool("transform") # switch to transform tool
```

### Viewer Zoom
```
get_viewer_zoom()                    # current zoom level (0.0=Fit, 1.0=100%, 2.0=200%)
set_viewer_zoom(0.0)                 # fit to window
set_viewer_zoom(1.0)                 # 100%
set_viewer_zoom(2.0)                 # 200% — any float value accepted
```

### Screenshots & Visual Verification

Use `capture_viewer()` and `capture_timeline()` to take screenshots of FCP without
bringing it to the foreground. These capture the window's content directly — no `screencapture`
needed. The resulting PNGs can be read by Claude to visually verify edits. Flat detection
trims uniform Viewer chrome / letterbox bars and tests the inner content; a one-colour
content region is reported with `flat: true` and a WARNING line (it can also be a genuinely
black frame or gap). Captures render in-process from FCP's views; a locked screen does not blank them.
They are screenshots of FCP's window: while that window is on another desktop Space, FCP does not
redraw it, so a capture can show an older picture; the answer then says `offSpace: true` with a
WARNING line. To check what a frame of the edit looks like, `capture_clip_frame()` is the reliable
tool: Final Cut Pro's own renderer draws it, wherever the window is.

**When to use:**
- After applying effects, color corrections, titles, or captions → `capture_clip_frame(handle)`
- After blade cuts, rearranging clips, adding markers, or any timeline edit → `capture_timeline()`
- When debugging layout issues (clip positions, gaps, transitions) → `capture_timeline()`
- When verifying text rendering (font, size, position) → `capture_clip_frame(handle, frame_time)`

```
capture_viewer()                     # screenshot viewer to /tmp/splicekit_viewer.png
capture_viewer(path="/tmp/check.png") # screenshot to custom path
capture_viewer(wait_seconds=0)       # don't wait for the playhead's frame (default waits up to 5 s)
capture_timeline()                   # screenshot timeline to /tmp/splicekit_timeline.png
capture_timeline(path="/tmp/tl.png") # screenshot to custom path
```
`capture_viewer` first waits until the Viewer has drawn the frame at the playhead (it redraws a
moment after a seek, seconds when FCP is in the background), so it is safe straight after
`seek_to_time()`; the answer names the frame it shows, or warns that it may be stale.
`capture_viewer`, `capture_timeline` and `capture_inspector` also return the image inline as MCP image
content (`return_image=False` to skip), so any MCP client can look at it without reading the PNG.
For one clip, `get_clip_info()` returns a frame of its source media file and `capture_clip_frame()` the
frame as Final Cut Pro renders the edit, both inline.

### Dialog Automation
While Final Cut Pro shows a modal window or sheet, a call that changes the project is refused
with the pop-up's text and numbered buttons, and every other tool's answer names it in a
`NOTE` (the first line of text, or a `"NOTE"` field first in a JSON answer). Read it and choose: nothing is answered for you, except the "video
properties of this clip are not recognized" alert (dismissed at the start of every bridge
request) and the transition "Clips were trimmed" alert during a SpliceKit transition call.
```
detect_dialog()                      # every pop-up: text, numbered buttons (default/cancel marked),
                                     # fields, checkboxes, pop-up menus, text views, table rows
detect_dialog(image=True)            # ...and a picture of each (also /tmp/splicekit_dialog_<i>.png)
detect_dialog(view_tree=True)        # ...and the raw view hierarchy
click_dialog_button(button="Continue")  # by title: exact first; an ambiguous partial is refused
click_dialog_button(index=1)         # by the button index detect_dialog lists
click_dialog_button(index=0, dialog_index=1)  # on the second pop-up (0 = the front one)
fill_dialog_field(value="My Project") # fill text field (index=, dialog_index=)
toggle_dialog_checkbox("Use custom settings", checked=True)
select_dialog_popup(select="4K")     # choose from dropdown (popup_index=, dialog_index=)
dismiss_dialog()                     # press its Cancel button; none = refused, buttons listed
dismiss_dialog(action="default")     # press its default (Return) button
```
`click_dialog_button` reports `dialogClosed` and, for a confirming button, `documentChanged`;
the button is pressed just after the call finds it, so one that opens another window (New…,
Next…) does not hold the call, and a press that cannot happen within 2 s is called off
(`pressed: false`). The deepest sheet comes first (dialog 0). FCP's tool windows (Keyword
Editor, Background Tasks, HUDs) are not pop-ups: `detect_dialog` lists them under
`otherWindows` and no dialog tool touches them.
Save/open file panels can be cancelled, not confirmed, and say so; macOS's own prompts
(permissions, "quit unexpectedly") belong to other processes and are not visible to the bridge.

Guide: [dialog-automation.md](../guides/dialog-automation.md).

---

## Lua

### Lua Scripting

SpliceKit embeds a Lua 5.4 VM directly in FCP's process. Scripts use the `sk`
module to control FCP with zero latency:

```lua
sk.blade()                          -- blade at playhead
sk.seek(5.0)                        -- jump to 5 seconds
sk.select_clip()                    -- select clip at playhead
sk.color_board()                    -- add color correction
local clips = sk.clips()           -- get timeline clips as Lua table
local pos = sk.position()          -- get playhead position
sk.rpc("effects.apply", {name = "Gaussian Blur"})  -- any RPC method
sk.eval("NSApp.delegate.className") -- ObjC runtime bridge
```

**Entry points:**
- REPL panel: Ctrl+Option+L (Enhancements > Lua REPL)
- Live coding: save .lua files to `~/Library/Application Support/SpliceKit/lua/auto/`
- JSON-RPC: `lua.execute`, `lua.executeFile`, `lua.reset`, `lua.getState`, `lua.watch`
- MCP tools: `lua_execute`, `lua_execute_file`, `lua_reset`, `lua_watch`, `lua_state`

Reference: [lua-sdk.md](lua-sdk.md); tutorial: [lua-scripting.md](../guides/lua-scripting.md).

---

## Objects, runtime and escape hatches

Last resort, raw Objective-C. Guide: [runtime-introspection.md](runtime-introspection.md).

### Object Handles
```
# Get a handle to an object
r = call_method_with_args("FFLibraryDocument", "copyActiveLibraries", "[]", true, true)
# r = {"handle": "obj_1", "class": "__NSArrayM", ...}

# Use handle in subsequent calls
call_method_with_args("obj_1", "objectAtIndex:", '[{"type":"int","value":0}]', false, true)

# Read properties via KVC
get_object_property("obj_2", "displayName")

# Always clean up
release_all_handles()
```

Argument types: string, int, double, float, bool, nil, sender, handle, cmtime, selector

- `call_method(class_name, selector, class_method=True)` — a zero-argument ObjC method.
- `call_method_with_args(target, selector, args='[...]', class_method=True, return_handle=False)`
  — any ObjC method with typed arguments via NSInvocation.
- `get_object_property(handle, key, return_handle=False)` — one property via KVC.
- `set_object_property(handle, key, value, value_type="string")` — set a property via KVC.
  Bypasses undo.
- `list_handles()`, `inspect_handle(handle)`, `release_handle(handle)`,
  `release_all_handles()` — the handles the bridge is holding.
- `raw_call(method, params='{}')` — a raw JSON-RPC call to the bridge.
- Runtime introspection: `get_classes(filter)`, `get_methods(class_name)`,
  `get_properties(class_name)`, `get_ivars(class_name)`, `get_protocols(class_name)`,
  `get_superchain(class_name)`, `explore_class(class_name)`,
  `search_methods(class_name, keyword)`; binary level: `list_loaded_images(filter)`,
  `get_image_sections(binary)`, `get_image_symbols(binary, filter)`,
  `get_notification_names(binary)`, `dump_runtime_metadata(binary, classes_only)`.

### Key Classes
| Class | Use |
|-------|-----|
| FFAnchoredTimelineModule | Timeline editing (1435 methods) |
| FFAnchoredSequence | Timeline data model |
| FFAnchoredMediaComponent | Clips in timeline |
| FFAnchoredTransition | Transitions |
| FFLibrary / FFLibraryDocument | Library management |
| FFEditActionMgr | Edit commands |
| FFEffectStack | Effects on clips |
| PEAppController | App controller |
| PEEditorContainerModule | Editor/timeline modules |

Full class reference: [fcp-api.md](fcp-api.md).

---

## Debugging

Developer tooling; guide: [debug-tools.md](debug-tools.md).

- In-process debugger: `debug_breakpoint`, `debug_trace_method`, `debug_watch`,
  `debug_crash_handler`, `debug_threads`, `debug_eval`, `debug_load_plugin`,
  `debug_observe_notification`.
- FCP's internal debug flags: `debug_get_config()`, `debug_set_config(key, value)`,
  `debug_enable_preset(preset)`, `debug_reset_config(scope="all")`.
- Framerate: `debug_start_framerate_monitor(interval=2.0)`, `debug_stop_framerate_monitor()`.

---

## Plugins

- `plugin_list()` — loaded SpliceKit plugins with their manifests.
- `plugin_list_methods()` — registered plugin methods with descriptions and parameter schemas.
- `reload_plugin_tools()` — register newly available plugin methods as MCP tools (the client
  has to list tools again to see them).
