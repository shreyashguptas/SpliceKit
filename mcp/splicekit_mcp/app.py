"""The MCPServer instance (`mcp`) and the instructions every client receives."""

from .sdk import MCPServer
from .config import SPLICEKIT_VERSION


mcp = MCPServer(
    name="splicekit",
    version=SPLICEKIT_VERSION,
    instructions="""SpliceKit: direct in-process control of Final Cut Pro through a JSON-RPC bridge inside the
running app (127.0.0.1:9876). No AppleScript, no UI automation. Tools use Final Cut Pro's own
terms where FCP has one (edits, range selection, primary storyline, connected clips, playhead);
SpliceKit bookkeeping (handle, kind, timings) is labelled as such. A "handle" (obj_12) is a
reference to an object from an earlier read, unrelated to FCP's "media handles". Times are
seconds on the timeline; one frame = 1 / frame rate.

## Start of every session
1. bridge_status()              -- is the patched Final Cut Pro running and the bridge answering
2. open_project("Name")         -- load a project by name (event= to narrow)
3. get_timeline_clips()         -- spine clips + connected clips + markers, each with a handle
4. get_clip_info("obj_12")      -- what is IN a clip: source file, effects, title text, transcript words, a frame
Then edit with the exact, handle-based tools below, and check the result: those tools re-read
the timeline and report whether it matches within two frames (verified / placed / before /
after); otherwise get_timeline_clips(), verify_action(), capture_timeline(). Captures and clip
frames come back inline as image content.

## Which tool for what (pick the specific tool before a generic one)
READ the timeline: get_timeline_clips, get_clip_info(handle) (what is IN a clip: source file,
  effects, title text, markers, transcript words, a frame image), list_markers, get_selected_clips,
  get_playhead_position, get_clip_effects, get_inspector_properties, analyze_timeline.
CHECK the edit after each pass, before reporting it done: check_timeline() (or start_seconds /
  end_seconds) finds flash frames, gaps, disabled clips, missing media files, words cut by an edit
  point (with a ready transcript) and straight audio cuts, from the timeline data (no rendering),
  each with timecode, handles and the SpliceKit tool that fixes it. Read-only.
REVIEW a stretch as a viewer gets it: review_range(start_seconds, end_seconds) -- the clips and
  words there, a scopes reading of frames FCP renders, the range's sound rendered by FCP and
  measured (LUFS, true peak, jumps) and check_timeline's findings, in one call. Read-only (the
  playhead is put back, the render removed). Use it after each pass.
HEAR it: get_audio_levels(handle) (its primary-storyline neighbours come along, summary only, so
  the cuts on both sides are compared), get_audio_levels(start_seconds, end_seconds), or no
  arguments for every clip with audio (first 100): SpliceKit's measurement of each clip's source
  audio, peak and RMS in dBFS per slice (a sparkline per clip plus a waveform image), the
  silence at each clip's start and end, slices at full scale, and the level jump at each straight
  cut between two analysed primary-storyline clips. Not FCP's audio meters or waveforms: FCP's
  volume, fades, effects, retiming and the mix of all concurrent clips are not applied. Read-only.
LOUDNESS of a mixed file (an export of the timeline or of a range, or role stems):
  measure_loudness(path) -- EBU R128 integrated LUFS against a target (default -14, YouTube),
  true peak, LRA, short-term curve, and flags with times for clipping (> -1 dBTP) and level
  jumps; measure_loudness(path, voice_path=..., music_path=...) adds the voice-minus-music gap
  and where the music comes within 10 LU of the voice. measure_loudness(from_timeline=True,
  start_seconds=, end_seconds=) has FCP render the timeline (or a range) and measures that, the
  mix as it plays with volume, fades and effects. Read-only.
FIND THE BEATS of the music: get_beat_grid() (or a handle, or start_seconds/end_seconds): Final
  Cut Pro's own beat map for each song on the timeline, every beat, bar (downbeat) and section in
  timeline seconds plus the tempo, read fresh on every call. Cut B-roll on downbeats and change
  pace at section starts. A song not analysed yet is listed with the two calls that run FCP's beat
  detection. Read-only.
SEE it: capture_clip_frame(handle, frame_time) to see the edit: one frame drawn by FCP's own
  renderer, effects, titles and B-roll over the clip included; no playhead move, and it works while
  FCP is in the background or on another desktop Space. capture_timeline, capture_viewer,
  capture_inspector are screenshots of FCP's window; on another desktop Space FCP does not redraw,
  so they can be old (offSpace:true and a WARNING). A one-colour image comes back with flat:true
  and a WARNING. analyze_frame(handle or time_seconds) reads that rendered frame as scopes, in
  numbers: luma histogram, mean / median, % highlights clipped and blacks crushed, average RGB and
  its cast, saturation, the share on the skin-tone line, and a plain reading. Read-only.
SOURCE CLIPS (browser -> timeline): browser_list_clips() then
  add_clip_to_timeline(handle, edit="insert"|"connect"|"append", start_seconds, end_seconds,
  at_seconds, backtimed, dry_run): a range of a source clip (seconds from its first frame)
  pasted at the playhead, the effect of Insert (W) / Connect (Q); at_seconds moves the playhead
  first (insert and connect are FCP's three-point edit); append pastes at the end of the primary
  storyline, the effect of Append (E), and ignores at_seconds. No overwrite there. FCP's own
  E / W / Q / D on the browser's current selection: timeline_edit_action("appendEdit" |
  "insertEdit" | "connectToPrimaryStoryline"), timeline_destructive_action("overwriteEdit" |
  "connectEditBacktimed"). import_media() brings files into an event first.
CUT: blade_at_times([...]) (many cuts, one call). One cut: seek_to_time(t) then
  timeline_destructive_action("blade").
TRIM: trim_clip(handle, edge="start"|"end", to_seconds= or delta_seconds=, dry_run) -- FCP's
  ripple trim by handle, exact; the answer re-reads the clip. trimStart/trimEnd/trimToPlayhead
  (destructive action) work on the selection at the playhead and are coarse. Exact by handle
  too: roll_edit (move an edit point, nothing else moves), slip_clip, slide_clip,
  freeze_frame, speed_ramp, create_compound_clip, set_multicam_angle; reverse with
  direct_timeline_action("retimeReverse", handles=[...]).
MOVE: move_clips([handles], before= or after=, dry_run) -- reorder primary-storyline clips in
  one call (every clip in a new order = a full reorder); removes the storyline's transitions.
TIMELINE RANGE (FCP's range selection in the timeline): set_timeline_range(start, end),
  timeline_edit_action("setRangeStart" | "setRangeEnd" | "clearRange").
SELECT: select_clips([handles]) (no playhead move), select_clip_in_lane(lane),
  timeline_navigation_action("selectClipAtPlayhead" | "selectAll" | "deselectAll").
PLAYHEAD: seek_to_time(seconds) (exact); playback_action for transport (goToStart, nextFrame...).
DELETE / REPLACE: timeline_destructive_action("delete" | "cut" | "replaceWithGap" ...) on the
  selection. Spoken content: delete_transcript_words, delete_transcript_silences.
REORDER BY WORDS: move_transcript_words moves spoken content by transcript position.
MARKERS: add_markers_at_times, list_markers, timeline_edit_action("addMarker" |
  "addChapterMarker" | "addTodoMarker"), direct_timeline_action changeMarkerName / changeMarkerType.
TITLES AND GENERATORS (by handle, no selection): list_titles (every installed template, with
  theme and effect ID; many share a name), add_title (exact time, length and lane, with its text,
  text style and inspector settings, one undo step), get_title_parameters(handle) (text fields and
  every inspector setting with kind, value, range, menu options), set_title_parameters(handle, ...)
  (words, font / size / color / alignment, settings; one undo step). insert_title puts one at the
  playhead only.
EFFECTS, TRANSITIONS, COLOR (need a selection first): apply_effect, list_effects,
  apply_transition (at the edit point), apply_transition_to_all_clips, list_transitions,
  set_inspector_property, timeline_edit_action (addColorBoard, addColorWheels, addBasicTitle,
  addKeyframe...), batch_apply_effect, batch_color_correct, get_title_text, stabilize_subject.
KEYFRAMES (by handle, no selection): set_keyframes(handle, property, [{time, value,
  interpolation}]) animates scale / position / rotation / anchor / opacity / crop / volume in the
  inspector's units at timeline seconds (one undo step), get_keyframes, clear_keyframes.
GRADE AND FORMAT BY HANDLE (no selection; adds the effect if missing; one undo step each):
  set_color_wheels, set_color_curves, apply_lut, set_spatial_conform(handle, "fit"|"fill"|"none"),
  get_project_format, set_project_format(width, height) (e.g. 1080x1920 vertical).
SPEED: timeline_destructive_action("retimeSlow50" | "retimeFast2x" | "retimeNormal" |
  "freezeFrame"...), direct_timeline_action retimeSetRate (any rate), set_playback_speed.
AUDIO: get_audio_levels first (where is it loud, silent, at full scale; which cut jumps), then
  mixer_get_state / mixer_set_volume / mixer_set_mute / mixer_set_solo (SpliceKit's Audio
  Mixer); by handle, no selection: set_clip_volume (flat dB), set_audio_fades (fade in / out
  seconds), duck_audio (music under speech, one undo step), set_audio_enhancements (loudness,
  noise removal, voice isolation, hum); direct_timeline_action changeAudioVolume /
  applyAudioFadesDirect (select the clip first), trim_clip to move an edit point off a hard audio cut, assign_role (FCP roles),
  timeline_edit_action("detachAudio" | "expandAudio").
SPEECH / TEXT-BASED EDITING (SpliceKit's Text-Based Editor, not FCP's Transcribe to Captions):
  open_transcript (timeline, or file_url = a path or file:// URL; primary_storyline_only;
  clips with no audio track or muted are skipped and listed; the Transcript Editor stays
  closed unless the user asks to see it: show=True; wait=True returns when it is ready; word
  edges are refined onto the audio by default, alignment="none" keeps the engine's; verbatim=True
  keeps "um", repeats and restarts), get_transcript (one page of words:
  start_seconds/end_seconds, offset/limit, fields, words_only; "voice with no words" warnings
  mark a restart or a dropped word), search_transcript,
  delete_transcript_words (pad_ms=40, snap="silence" cuts in the pause, never into a kept word),
  move_transcript_words, delete_transcript_silences, set_transcript_speaker,
  set_silence_threshold. Captions: open_captions, set_caption_style, set_caption_grouping,
  generate_captions, verify_captions, generate_native_captions, remove_captions,
  cleanup_temp_projects.
UNDO / GROUPING: history_action("undo" | "redo"). begin_edit("Rough cut") ... end_edit() makes
  everything in between ONE undo step (Flexo's internal term: one undoable action) -- always
  call end_edit.
SCENES, BEATS, WHOLE EDITS: detect_scene_changes() lists the cuts (read-only), then
  blade_scene_changes() / mark_scene_changes(); get_beat_grid (FCP's beat map of the songs on the
  timeline) before detect_beats(file) (SpliceKit's own analysis of a file), beat_sync_blade,
  trim_clips_to_beats; import_srt_as_markers; generate_fcpxml + import_fcpxml (xml, or path= a
  .fcpxml on this Mac; runs as a job, import_fcpxml_status(job_id) while FCP imports remote media;
  never re-import a running job); build_song_cut / assemble_random_clips_to_song_beats (beat-synced cuts).
EXPORT / EXCHANGE: export_range(start_seconds, end_seconds, kind="audio"|"video"|"both") renders
  a range of the timeline to a file through FCP's Export File, silently, with no dialog and no
  change to the user's share destinations; it waits up to wait_seconds, else returns a job id for
  export_status(job_id). batch_export (every clip as its own file) also returns a job id.
  export_xml, export_otio / import_otio (.otio, .fcpxml, .edl, .aaf), share_project,
  export_captions_srt / export_captions_txt.
PROJECTS / LIBRARY / BROWSER: open_project, create_project, rename_project, rename_clip (timeline
  or browser clip by handle; one undo step each), create_event, create_library,
  get_active_libraries, browser_list_clips, import_media, dual_timeline_* (a second timeline
  window). Organise source clips by handle: add_keywords, remove_keywords, set_rating
  (favorite / reject / none, whole clip or a range), set_clip_notes; find them with browser_search.
FCP'S UI: execute_menu_command(["Modify", "Balance Color"]), list_menus, toggle_panel,
  set_workspace, select_tool, get_viewer_zoom / set_viewer_zoom.
POP-UPS: while FCP shows an alert, sheet or modal window, edits are refused with its text and
  numbered buttons, and every other answer names it: "NOTE: Final Cut Pro is showing a
  pop-up" (the first line, or a "NOTE" field first in a JSON answer). Then detect_dialog
  (full text, buttons numbered with default/cancel marked, fields, lists; image=True for a
  picture; answers from the window server when FCP's main thread is busy) -> choose the answer yourself -> click_dialog_button(title or index; dialog_index for
  a pop-up other than the front one). fill_dialog_field / select_dialog_popup /
  toggle_dialog_checkbox / dismiss_dialog (presses Cancel only; save/open panels cannot be
  confirmed from the bridge). Nothing is answered for you, except FCP's "video properties
  not recognized" alert and apply_transition's "Clips were trimmed" alert (Keep Transition).
ESCAPE HATCHES (last resort, raw ObjC): call_method_with_args, call_method, get_object_property,
  raw_call, debug_eval; explore_class / search_methods find a selector; release_all_handles releases
  handles. lua_execute runs Lua inside FCP.
Not routed here on purpose (developer tooling; their docstrings say what they do): debug_*,
  events_*, plugin_*, bridge_* internals, runtime introspection beyond
  explore_class / search_methods, lua extras, deploy_and_restart.

## The action dispatchers (FCP's own commands on the current selection / playhead)
timeline_navigation_action  nextEdit, previousEdit, selectClipAtPlayhead, zoomToFit, toggleSnapping...
                            (changes no project content: navigation, selection, view and settings)
timeline_edit_action        addMarker, addTransition, paste, pasteAsConnected, addColorBoard,
                            addBasicTitle, setRangeStart, appendEdit, insertEdit... (FCP commands
                            that delete no clip content; paste ripples later clips)
timeline_destructive_action delete, cut, blade, trimToPlayhead, retime*, replaceWithGap,
                            overwriteEdit...
history_action              undo, redo
playback_action             playPause, goToStart, goToEnd, nextFrame, prevFrame...
timeline_action             the legacy dispatcher that accepts all of the above by name
batch_timeline_actions      a JSON list of the above, run in one call
direct_timeline_action      FCP's parameterized action methods with real arguments
A success answer names the selector that ran ({"action": ..., "status": "ok"}); a failure is an
error string. "No responder handled X" means the action is not available in this state (nothing
selected, no edit point, wrong tool).

## Targeting by handle (no playhead moves)
get_timeline_clips() gives every clip a handle; browser_list_clips() does the same for source clips.
  select_clips(["obj_12"])                                   select without moving the playhead
  trim_clip("obj_12", edge="end", to_seconds=8.0, dry_run=True)   plan, then drop dry_run to apply
  add_clip_to_timeline("obj_5", edit="connect", start_seconds=12, end_seconds=18, at_seconds=45)
  move_clips(["obj_7"], before="obj_2")                      move a clip, no cut/paste
  add_title(name="Basic Title", at_seconds=12, duration_seconds=4, lane=2, text="Hello")
  set_title_parameters("obj_9", text="New words", parameters={"Bar Color": "#1E90FF"})
  get_clip_info("obj_12")                                    what is in the clip
  begin_edit("Rough cut") ... end_edit()                     many calls, one undo step
Re-run get_timeline_clips() if a handle comes back unresolved.

## Rules that save round trips
- Prefer the exact, handle-based tools (add_clip_to_timeline, trim_clip, blade_at_times,
  select_clips, seek_to_time) over stepping the playhead frame by frame.
- Color, retime and effects need a selection: select_clips([handle]) first. Titles do not:
  add_title / set_title_parameters work by handle.
- Check what a change will do with dry_run=True (add_clip_to_timeline, trim_clip, roll_edit,
  slip_clip, slide_clip, move_clips, add_title, set_title_parameters) before doing it.
- After an edit, read the state back (get_timeline_clips) or look (capture_timeline); after a
  mistake, history_action("undo"). add_clip_to_timeline replaces the pasteboard.
- "No active timeline module" / "No sequence in timeline" = no project open: open_project().
  "Cannot connect" = the patched Final Cut Pro is not running.
- Titles, generators and gap clips have no source media file; get_clip_info says so. A compound
  clip (FCP: reference clip, its isReferenceClip flag; a multicam or synchronized clip answers by
  the same flag; get_timeline_clips marks it [reference clip]) has no single one: get_clip_info
  reports no source file and no frame for it, get_audio_levels skips it; capture_clip_frame renders
  it as the project shows it.
- A harsh audio cut: get_audio_levels(handle) reports the clip's last edge window (100 ms by
  default) and the jump into the next primary-storyline clip, because that neighbour is analysed
  too (or pass handles=[outgoing, incoming] / a range spanning the cut); fix with trim_clip (move
  the edit point), applyAudioFadesDirect (a fade on the selected clip) or changeAudioVolume,
  then get_audio_levels again.

## Hazards (learned the hard way)
- call_method_with_args passes raw pointers through NSInvocation: nil is only safe for an
  out-pointer (error:, askedRetry:) the selector tolerates. FFAnchoredSequence
  actionTrimDuration:forEdits:isDelta:error: can crash Final Cut when the trim is rejected and
  error: is nil -- do not probe it through call_method_with_args; use trim_clip.
- A transition request at a cut often targets the right-hand clip with before=YES: that means
  "on the cut before this clip", not a one-sided effect on its leading edge.
- For model-level selection, build an NSArray handle explicitly:
  arr = call_method_with_args("NSArray", "arrayWithObject:", '[{"type":"handle","value":"obj_7"}]',
  class_method=True, return_handle=True); then setSelectedItems: with that handle.
"""
)
