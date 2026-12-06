# Changelog

All notable user-facing changes to SpliceKit. This fork has no release feed
and no auto-update: build from the repository with `make install`, and update
by pulling it. Entries below the fork point describe upstream releases as they
shipped and mention features (Sparkle updates, Sentry reporting, log upload)
that this fork has removed.

## [Unreleased]

### Check, see and hear an edit
- **`check_timeline`** finds editing mistakes from the timeline data, with timecode, handles
  and the tool that fixes each: flash frames, gaps, disabled clips, missing media, words cut
  by an edit point (with a ready transcript; a voice-over's words only at its own cuts) and
  straight audio cuts.
- **`analyze_frame`** reads a frame FCP renders as scopes in numbers: luma histogram, clipped
  highlights and crushed blacks, average RGB and its cast, saturation, skin-tone share.
- **`review_range(start, end)`** in one call: the clips and words in a range, frame readings,
  the range's sound rendered by FCP and measured, and `check_timeline`'s findings.
- **`measure_loudness(from_timeline=True)`** measures the mix as it plays (FCP renders it).

### Export a range, rename, explain imports
- **`export_range(start, end, kind)`** renders a timeline range to WAV, MOV or both through
  FCP's Export File, with no dialog, the user's share destinations untouched and the playhead
  put back; exact to the frame. Long renders return a job for **`export_status`**, as
  `batch_export` now does (it moved to `SpliceKitServerShare.m`).
- **`rename_project`** and **`rename_clip`** (timeline or browser clip by handle), one undo step.
- **`import_fcpxml`** explains a "no respective media" warning: the clip and asset start and
  duration, and the usual cause, a timecode start (`start="3600s"` for 01:00:00:00).

### Animate, mix and cut exactly, by handle
- **Keyframes:** `set_keyframes`, `get_keyframes`, `clear_keyframes` for position, scale,
  rotation, anchor, opacity, crop and volume, in the inspector's units at timeline seconds.
- **Audio:** `set_clip_volume`, `set_audio_fades`, `duck_audio` (music under speech from the
  transcript or levels, one undo step), `set_audio_enhancements` (loudness, noise removal,
  voice isolation, hum).
- **Cutting:** `roll_edit`, `slip_clip`, `slide_clip`, `freeze_frame`, `speed_ramp`,
  `create_compound_clip`, `list_multicam_angles` / `set_multicam_angle`; `direct_timeline_action`
  takes `handles`.

### Grade, reformat and organise, by handle
- **`set_color_wheels`, `set_color_curves`, `apply_lut`, `set_spatial_conform`**: FCP's Color
  Wheels, Color Curves and Custom LUT effects (added when missing) and Fit / Fill / None.
- **`get_project_format` / `set_project_format`** (e.g. 1080x1920 vertical; the frame rate only
  while the project is empty).
- **`add_keywords`, `remove_keywords`, `set_rating`, `set_clip_notes`, `browser_search`** on
  browser clips, whole or a range; `browser_list_clips` lists keywords, ratings and notes.

### Loudness of a mix: `measure_loudness`
- **EBU R128 / ITU-R BS.1770-4 loudness of any audio file**: integrated LUFS against a target
  (default -14, YouTube), true peak (4x oversampled), loudness range (LRA), short-term and
  momentary maxima and a short-term curve, from a new `loudness` helper
  (`helpers/loudness.swift`, built by `make tools`). The Tech 3341 tones read -23.0 / -33.0 LUFS
  and the results match ffmpeg's `ebur128` within 0.3 LU.
- **Flags with times**: clipping (true peak over -1 dBTP), level jumps (short-term loudness
  moving over 6 LU within 400 ms) and the whole mix off target. Given a voice stem and a
  music stem, the voice-minus-music gap while the voice speaks, and where the music comes
  within 10 LU of it.

### Transcript words start and end where they are spoken
- **Word edges are refined against the audio after every engine** (`open_transcript(alignment=
  "refine")`, the default). The engines' word times were up to 0.3 s off, so a cut at a word
  clipped it. A new model-free helper, `word-aligner` (energy and spectral flux every 10 ms,
  an adaptive noise floor with hysteresis), moves each start and end onto the voice (up to
  0.35 s earlier, or later by up to the word's length), never across a neighbour or a pause,
  plus a 20 ms guard. Whisper starts each word where the one before it ended, so its starts
  ran up to 0.75 s early: live on the test fixture, its edges were 373 ms off at the median
  (728 ms worst); refined, 28 ms (39 ms). On the offline benchmark (`say` words) the median
  edge error falls from 152 ms to 22 ms. `alignment="none"` keeps the engine's times.
- **Voice with no words is reported.** `get_transcript` warns "voice with no words at
  12.3–12.9 s — a restart or word may be missing" for every voiced span over 0.25 s that no
  word covers, such as a restart Whisper merged away.
- **`open_transcript(verbatim=True)`** keeps fillers, repeats and restarts: Whisper decodes a
  second time prompted with disfluent text and those words take the first pass's times
  (WhisperKit's own word times are wrong after a prompt), Parakeet keeps its raw tokens. Off
  by default; about twice as long with Whisper; rebuild the transcriber helpers
  (`make transcribers`) to use it.
- **`open_transcript(wait=True)`** returns when the transcript is ready, with its status, word
  count and skipped clips.
- **Safer cuts:** `delete_transcript_words(pad_ms=, snap="silence")` keeps a margin next to the
  words kept and cuts in the quietest point of the pause. Defaults cut as before.

### Final Cut Pro's pop-ups: noticed, read in full, pictured, answered as chosen
- **You hear about a pop-up on the next call.** While Final Cut Pro shows an alert, sheet or
  modal window, every answer carries `pendingDialog` and every MCP tool's answer names the
  pop-up's text and buttons: a `NOTE:` line on top of text, a `"NOTE"` field first in a JSON
  answer (it still parses), after the first line of an error (which keeps its own first line,
  and the stale-server notice is kept). An edit is still refused (it
  crashed FCP inside a modal loop), but the refusal now says what the pop-up says and lists
  its numbered buttons instead of "showing a modal dialog (NSPanel)".
- **`detect_dialog` reads all of it.** An alert's exact message and informative text (read
  from its `NSAlert`), its buttons in NSAlert's order with return codes, its "Don't ask
  again" checkbox and accessory text; text views, the rows of tables and outline views, and
  pop-up menus (they were reported as buttons before). Buttons carry an `index`, `isDefault`
  and `isCancel`. SwiftUI content is reported as unreadable instead of as nothing.
  `detect_dialog(image=True)` returns a picture of each pop-up.
- **The click tools find what `detect_dialog` finds, and number buttons the same way.** One
  finder (modal, then sheets, a sheet on a sheet before its parent, then alerts) and
  one collector serve every dialog tool (`Sources/Bridge/SpliceKitDialogReader.m`); before,
  `click_dialog_button(index=)` counted differently from the list and could press another
  button, and fill/checkbox/popup/dismiss looked in fewer places. Every action tool takes
  `dialog_index` for a pop-up other than the front one.
- **Only the button you chose is pressed.** A partial title that matches more than one button
  is refused with the candidates. `dismiss_dialog()` presses only a real Cancel; on a pop-up
  without one it used to press the default button, and now it says so and lists the buttons.
- **A successful click reads as one.** `click_dialog_button` / `dismiss_dialog` report
  `dialogClosed` and `documentChanged` separately (Continue on an export alert changes
  nothing in the project), and wait for the pop-up from outside FCP's main thread, so an
  app-modal alert's close is seen.
- **A button that opens another window no longer holds the call.** The button is pressed
  just after the call finds it, so New… (a Save panel) or Next… (the Export panel's Save
  sheet) answers within about 2 s instead of timing out after 20 s with FCP's main thread
  held. A sheet on the modal window is now dialog 0, ahead of the window under it, and a
  Save/Open panel says that only cancelling it works from the bridge instead of listing no
  buttons. A click that closes its pop-up and edits nothing now returns in under a second.
- **A tool window is not a pop-up.** The Keyword Editor, Background Tasks, HUDs and the
  Viewer's overlays were counted as pop-ups, so a dialog tool could act on them and
  `dismiss_dialog` could close the Keyword Editor. Only modal windows, sheets and alerts are
  pop-ups now; `detect_dialog` lists tool windows under `otherWindows`. `dismiss_dialog`
  never closes a window (closing a modal one left its modal session running): a pop-up with
  no Cancel button is left open with its buttons listed.
- **A press happens now or never.** A press that Final Cut Pro's main thread does not reach
  within 2 s is called off, and one whose pop-up was answered at the Mac in the meantime is
  skipped; either way the call says `pressed: false` instead of a late press landing on
  whatever came next. A busy-path picture has its own file name, so a late write cannot
  replace the picture of another answer. Outline rows (an event's clips) read as indented
  text.
- **New Project and New Event say what they opened.** `create_project` and `create_event`
  reported "a modal save/open file panel" that only cancel could close, every time; Final
  Cut Pro opens a sheet (Project Name, In Event, Starting Timecode; Event Name, Library)
  that the dialog tools fill and answer. They now watch for what actually opens and
  report it as `detect_dialog` reads it; a main thread that stops answering is still
  reported as a file panel. The save-panel timeout warning is given only for a save panel.
- **A click sees every edit.** `documentChanged` came from comparing undo names, so a
  second edit named like the first ("Add Marker" twice) read as no change. FCP's undo
  groups are counted now (an edit closes one; a read, a seek or typing into a pop-up's
  field closes none).
- **`dismiss_dialog` refuses an action it does not know.** Any word other than
  `cancel` or `default`/`ok` pressed the default button, so a typo could confirm a
  "Replace". A pop-up with no default button is left open with its buttons listed (it
  used to fall back to a button titled OK, Done or Share).
- **`toggle_dialog_checkbox(checked=...)` runs the checkbox's action** through the
  responder chain too, as a click does; it was skipped when the checkbox had no explicit
  target, so the New Event sheet never showed its project settings.
- **New Library says what it is**: a Save panel that edits wait for while reads still
  answer, not one that stops every call.
- **The picture shows the text.** When the window server gives no picture (no Screen
  Recording permission), the pop-up's views are drawn onto its own background colour; an
  alert's blurred backdrop used to come out transparent, and in Dark Mode its white text
  with it.
- Flags such as `hasDialog`, `isModal` and `checked` are JSON `true`/`false`, not `1`/`0`. A
  plain bridge error reads as its message instead of a Python dict.
- Documented FCP's "has background tasks that are not yet complete" alert (exporting while
  Stabilization or optical-flow analysis runs) in the dialog guide, confirmed live:
  `-[FFSequenceExporter queueShareOperationsForBatches:addToTheater:]` runs it app-modally
  after a "Preparing media for share…" wait, after the Save panel; `batch_export` meets it
  inside its own call. Cancel cancels the share, Continue queues it.

### Signing
- **Never signs with a certificate Apple has revoked, even one the keychain still calls
  valid.** `security find-identity -v` can list a revoked Apple Development certificate as
  valid, with no `CSSMERR_` mark, until something asks Apple; `make deploy` signed with it
  and macOS moved the app to the Trash. `scripts/sign-app.sh` now asks Apple's OCSP
  responder about each candidate (`security verify-cert -R ocsp`) and skips one reported
  revoked, trying the next and falling back to an ad-hoc signature. `SPLICEKIT_SIGN_IDENTITY`
  (a hash, a name, or `-` for ad hoc) overrides the choice; `--list-identities` and
  `--is-revoked <SHA-1>` show what it sees.
  The question to Apple is given 10 s: offline or slow, the certificate is used, as
  before, instead of holding `make deploy`.

### Final Cut Pro 13.0
Checked against Final Cut Pro 13.0 (build 460023): `make fcp-compat` found two names gone,
and the full live tool sweep passes on the new release.
- **The patched copy starts again.** Final Cut Pro 13 asks iCloud for its new cloud content
  library at launch (`PMLCloudContent`), and CloudKit kills a re-signed app that asks
  (SIGTRAP: it has no iCloud entitlement, and macOS refuses a self-signed app that claims
  one). SpliceKit now answers CloudKit itself in that case, the way it answers a Mac with no
  iCloud account (`Sources/Core/SpliceKitCloudKitOffline.m`, `tests/test_cloudkit_offline.py`).
- **Never signs with a revoked certificate.** When Xcode replaces an Apple Development
  certificate, the old one stays in the keychain marked revoked, and `make install` signed
  with it. macOS then treats the app as malware and moves it to the Trash ("Malware Blocked
  and Moved to Trash"). Revoked and expired certificates are skipped now, and a signature
  that still reports one is redone ad hoc (`scripts/sign-app.sh`, `tests/test_sign_identity.py`).
- **Transitions on 13.** Final Cut Pro 13 no longer asks before a transition that has no
  spare media: it overlaps the clips and then asks "Clips were trimmed to create the
  transition." `apply_transition` and `apply_transition_to_all_clips` answer Keep Transition
  (that alert only, just after their own call) instead of leaving it open, and
  `apply_transition` no longer adds nothing right after an undo.
- **MotionVFX.** `list_effects` shows whole effect IDs (it cut them at 40 characters) and
  marks Final Cut Pro 13's MotionVFX placeholders `[needs download]`; `list_titles` too.
  `apply_effect`, `add_title`, `insert_title` and `apply_transition` refuse one with an
  explanation instead of adding a broken effect. The patched copy cannot download them (the
  download signs in with the App Store account, which a re-signed app cannot load), but it
  uses what Final Cut Pro's own copy downloads to ~/Movies/Motion Templates: downloaded
  MotionVFX titles, generators and transitions list as ready, add, and render (checked with
  the In Motion pack, its mOSC plug-in included).
- **Disconnect/Reconnect Clip.** `timeline_edit_action("toggleClipConnections")` sends 13's
  new command, and `get_timeline_clips` lists a disconnected clip (Parent `free`); it used to
  vanish from the list.
- **Native captions use the format you ask for, SRT by default** (13's default). The format
  used to be ignored, and the caption role was written as a bare "ITT.en", which Final Cut
  Pro reads as a role named ITT in its default format: ITT on 12.x, SRT on 13. Roles are now
  written as FCP writes them ("CEA-608?captionFormat=CEA608.en"); ITT, SRT and CEA608 each
  checked live on 13.
- `add_clip_to_timeline`'s pasteboard fallback uses 13's `writeAnchoredObjects:userInfo:options:`.

### Fixed (found while testing on 13; most were older)
- **Caption words set by hand were overwritten by a transcription.** `set_caption_words`
  while the panel was still transcribing (`open_captions` starts one when its saved words no
  longer fit the project) lost the words when that transcription landed. Its result is now
  dropped: the words given by hand are the newer request.
- **`capture_clip_frame` showed an old frame while Final Cut Pro was on another desktop
  Space.** There FCP does not redraw its window, so the Viewer screenshot kept the frame from
  before the seek (a title just added did not appear) and the answer still said the Viewer had
  changed. It now has Final Cut Pro's own renderer (the one behind project thumbnails) draw the
  frame: effects, titles and B-roll over the clip included, frame-accurate, no playhead move,
  wherever the window is; `source="viewer"` keeps the Viewer screenshot, which is also the
  fallback. `capture_viewer`, `capture_timeline` and `capture_inspector` say `offSpace` with a
  warning when the window is on another Space.
- **A crash after generating title captions.** Replacing the previous captions removed their
  storyline by editing Final Cut Pro's model directly, which left titles its renderer still
  pointed at (SIGSEGV in `FFSourceVideoEffect _invalidateCachedMD5:`). Captions, structure
  blocks and structure sections now delete through Final Cut Pro's own delete, and replacing
  captions is one undo step ("Insert Captions").
- **Native captions landed late, or stretched the project with a gap.** They were pasted at
  wherever the playhead was; they now go to the project's first frame and the playhead comes
  back. Title captions and structure blocks too. Captions never reach past the project's end.
- **Captions reused words from deleted clips.** Saved or held caption words that no longer fit
  the project (a clip deleted since, or past its end) are dropped and the timeline transcribed
  again; a forced re-transcribe asked for while one runs is no longer lost.
- **`remove_captions` left an empty "SpliceKit Storyline"** of gaps behind; the storyline goes too.
- **`trim_clips_to_beats` / `sync_clips_to_song_beats`**: every clip after the first trimmed one
  ended off the beat (each trim ripples the clips after it). Clips are planned where they will be.
- **`assemble_random_clips_to_song_beats` / `build_song_cut` built empty projects** while
  reporting success: segments now go in through `add_clip_to_timeline`'s path and count only
  when the timeline grows; the song is connected (and cut to length) when it is a clip in
  another project; new projects go in the open project's event, not SpliceKit's scratch event.
- **Name lookups picked an empty twin.** Final Cut Pro lists each project twice (the project
  and its event entry); lookups by name now take the real project, so `clip_source_project_name`
  finds its clips and switching back after captions loads the right project.
- **Scratch projects left in the library.** Every caption and structure-block run left its
  scratch project behind after a restart: it was moved to the library trash, which on Final
  Cut Pro 13 did not survive quitting. It is now removed from its event the way
  `remove_browser_clip` removes a project (checked across a restart). Structure blocks and
  native captions delete the scratch project they made, not one found by name later, and
  `cleanup_temp_projects` clears old ones, loaded or not.
- **`get_timeline_clips`** no longer lists an audio clip a second time (its media part, with
  the untrimmed length), and its duration is current straight after an edit.
- **`paste_fcpxml` with no `xml` imported whatever FCPXML was on the clipboard** (one a previous
  SpliceKit step left there put an unexpected project in the library). `xml` is required now;
  the bridge's `fcpxml.pasteImport` takes `fromClipboard: true` to use the clipboard on purpose.
- **`deploy_and_restart`** relaunches Final Cut Pro in the background (`open -g`) instead of
  bringing it to the front, and its last-resort kill only matches the patched copy.
- **`mixer_open_bus_effect(close=True)`** closes the effect editor windows it opens; the live
  sweep now opens and closes one instead of skipping the tool.
- New live check: `tests/live/live_captions_check.py` (formats, placement, project length,
  playhead, undo, removal, stale words) and `tests/live/live_capture_check.py` (rendered
  frames: titles, cuts, playhead, Viewer fallback, a downloaded MotionVFX title).

### Added
- **`make install` checks your Final Cut Pro version.** `FCP_TESTED_VERSION` names the
  release this checkout was last checked against (now 13.0, build 460023). When the App Store copy
  is a different one, `make install` and `make install-check` say so and tell you to ask
  Claude to update the repository for it; when the repository matches the App Store copy but
  the patched copy is older (it never updates itself), `make install` offers to rebuild it from
  the new release. `make fcp-compat` lists the FCP classes, methods, ivars and keys SpliceKit
  uses that a release no longer has, with the lines that use them, against
  `patcher/fcp-names-baseline.txt` (`make fcp-baseline` rewrites it). Against 12.4 it finds
  one: `supportsBeatDetection` (`scripts/fcp_compat.py`, `tests/test_fcp_compat.py`).

### Changed
- **The Transcript Editor and Background Tasks open inside Final Cut Pro's main window.**
  Each is a pane in the top row, between the Viewer and the Inspector, instead of a floating
  window: the Transcript toolbar button, Window > Background Tasks (⌘9) and the toolbar's
  progress dial open it, and a second click closes it. Neither is written into FCP's saved
  layouts or workspaces. `open_transcript()` (`transcript.open`) no longer opens the editor;
  pass `show=True` to open it (`Sources/Panels/SpliceKitDockedPanels.m`). When the top row
  has no room for one more pane (a narrow window or a portrait display), each opens as a
  window, as before. In the docked editor, J, K, L and Space work as they do in the timeline,
  and closing the pane gives the keyboard back to the window. Background Tasks stays docked
  and up to date through full-screen playback. Final Cut's main window is never restyled as a
  floating HUD panel, which Background Tasks asks of the window it sits in and which took away
  the main window's minimize and resize buttons.
- **`debug_trace_method` and `debug_breakpoint` no longer crash Final Cut Pro.** They called
  the hooked method with a nil argument and dropped its return value, so tracing any method
  that returns something (`-[PEBackgroundTaskModule groupTileForTask:]`, say) aborted FCP.
  Both now use one forwarding hook (`Sources/Core/SpliceKitMethodHook.m`) that passes the
  caller's arguments through and returns the original's result, for any signature whose
  arguments travel in registers, several arguments included (these used to be listed as
  traced without being hooked). Anything else is refused with the reason. Class methods are
  hooked on the metaclass, and an inherited method only on the class asked for.
- **The MCP server runs on the official MCP Python SDK 2.3** (`mcp>=2.3,<3`; 2.2 before).
  The protocol is unchanged: 2026-07-28, the newest revision, with the `initialize`
  handshake of earlier revisions still accepted. Run `make mcp-setup` to upgrade the
  virtualenv.
- **`make install` and `make deploy` are quiet and warning-free.** The build prints one short
  line per file (`  CC  Sources/...`; `make V=1` shows the full compiler commands), so a
  routine install no longer scrolls past hundreds of lines. A clean build has no warnings:
  the two deprecated-but-irreplaceable macOS calls (window capture, the FCPXML paste's screen
  freeze) each live in one documented helper; the drag-and-drop hook reads the legacy
  filenames pasteboard type by name; and the VP9 decoder's class table gets the same 4-byte
  lead-in its base class already had, so its pointers are aligned on Intel Macs (the linker
  warned "pointer not aligned" and fell back from chained fixups). `codesign`'s "replacing
  existing signature", make's "Nothing to be done", and the optional yt-dlp / ffmpeg notes
  are gone or reworded as `[i] Optional:`.
- **`make install` no longer reports Claude Desktop as an error when it is already set up.**
  It refused to touch the config while Claude Desktop was running, even when the config
  already pointed at this checkout; it now says "Already configured" and moves on
  (`scripts/claude_config.py matches`).
- **Checked against Final Cut Pro 12.4 (build 454072).** The patched copy is rebuilt from 12.4
  (`make install` offers this once the App Store copy is 12.4), and everything was run live on
  it: the MCP live check, the bridge endpoint suite, the timeline read checks, the titles check and the tool
  sweep. 12.4 needs macOS 26.6 or newer. Of the 2,064 FCP names SpliceKit used on 12.3, one was
  gone: `-[FFAnchoredSequence supportsBeatDetection]`, renamed `supportsBeatGrid`;
  `get_beat_grid` reads either, and FCP's beat detection was checked live on 12.4 (a 120 BPM
  click track: 33 beats, 0.500 s apart).
- **`import_otio` imports into an existing event and names it, instead of making one.**
  The `.otio` -> FCPXML converter named the event after the timeline, so every call created
  an event; removing the project it brought in then left an empty one behind. It now imports
  into the library's first event, which is where `import_media` puts things too, and takes an
  `event` argument to pick another. It creates a new project and leaves the open one alone.
- **`cleanup_temp_projects` also sweeps the scratch *events* SpliceKit's own FCPXML declares**
  (`SpliceKit Captions`, `SpliceKit Structure`), removing one as a unit when it holds nothing
  but SpliceKit scratch. That is the only way to clear a scratch project Final Cut Pro has not
  loaded: an unloaded sequence has no reachable `FFSequenceRecord`, but its event always does.
  It only ever matches names SpliceKit generates itself.
- **`export_otio` reports what it could not carry**, in `not_carried_across`, instead of
  dropping it quietly.
- **The MCP server now runs on the official MCP Python SDK 2.x** (`mcp>=2.2,<3`,
  `MCPServer`), which implements the current stable protocol revision
  2026-07-28. Older clients that still use the legacy `initialize` handshake
  connect exactly as before. Tool annotations are built as the SDK's
  `ToolAnnotations` model, and the server reports SpliceKit's version to the
  client. An unexpected exception inside a tool now reaches the client as a
  `ToolError` carrying the exception text, instead of the SDK's bare
  "Error executing tool" message.
- **`make install` verifies the whole chain before it reports success.** The
  MCP server is started as a stdio subprocess and driven with the official SDK
  (`tests/mcp_server_check.py`): both connect modes, every tool, resource and
  prompt against a stand-in bridge; then the patched Final Cut Pro is opened
  and read from through the same server. New targets: `make mcp-check`,
  `make mcp-check-live`; new install flag `--no-launch`; the patcher gained
  `--yes` and leaves the MCP config to `make install`
  (`SPLICEKIT_SKIP_MCP_CONFIG=1`). `make install` now finds a Homebrew
  keg-only Python, treats a running Claude Desktop (config not written) as
  an unfinished install, and no longer swallows Ctrl-C after a menu.
- **`detect_beats` output is formatted** for reading in the MCP answer: beat, bar, and section
  timestamps are grouped with BPM and duration, and **`limit`** (default 16) controls how many
  timestamps of each kind are printed; the rest are summarized while full counts stay in the
  summary.
- **`deploy_and_restart` no longer runs `make deploy` before quitting Final Cut Pro.** Deploy
  replaced the dylib inside the running app bundle and could leave the bridge broken on relaunch.
  The order is now quit, then `make deploy` (skipped when `skip_build` is passed), then relaunch.
  It also recognises **`/Applications/Final Cut Pro Modified.app`** when that is the patched install.

### Fixed
- **Transcript words stay where the timeline plays them after edits.** After deletes, moves,
  Delete Silences or an undo, some words lost their place ("Resync: matched 49 words, 16
  unmatched") and kept their old times, so the next edit cut at the wrong place or past the end
  of the timeline (one delete aimed at 22.57-23.37 s on a 17.97 s timeline) and dropped the words
  anyway. A cut rounded to a frame left part of a deleted word or clipped the start of the next
  one, and a saved transcript loaded after the timeline changed kept every word of a removed
  clip. Now every transcribed word is placed again on the clips the timeline plays after each
  edit, after an undo or redo, after an edit made in Final Cut Pro, and when a saved transcript
  is loaded: a word comes back when its media does (undo), shows twice when a clip is used twice,
  and a pause cut from a long word's tail keeps the word (`Sources/Panels/Transcript/SpliceKitTranscriptPlacement.m`,
  `tests/test_transcript_placement.py`). A transcript edit made after the timeline changed since
  the transcript was last read is refused, with nothing cut, and asks for `get_transcript` again,
  since the old word numbers name other words. `get_transcript` reports `wordsNotOnTimeline`.
- **Transcript edits no longer delete B-roll.** Deleting words or pauses, and moving words,
  selected the clip at the playhead, which is the connected clip when one sits above the
  words: a pause under B-roll deleted the B-roll and left the pause. They now select the
  primary storyline piece itself, and delete it the way holding ` while pressing Delete does,
  so clips connected to it stay on the timeline. A selected B-roll clip is no longer bladed
  either, and an In/Out range no longer takes the place of the words. An edit is refused,
  with nothing changed, when the cut would not be exactly the words: a word under one frame
  long, or a blade that did not cut (it used to delete or move the whole piece after it).
- **Delete Silences cuts the pauses, not the speech next to them.** It works from the last
  pause back to the first, so the earlier ones never move, but it also shifted each one back
  by the time already removed: every pause after the first was cut that far too early, into
  the words before it. Checked by deleting every pause on a test timeline and transcribing
  the result again: all 52 words were still there.
- **Each transcript edit is one undo step.** The editor's Delete key, drag to move, Delete
  Silences and delete-search-results buttons each made one undo step per blade and delete;
  they are now one named step (Edit > Undo Delete Words / Move Words / Delete Silences), as
  the MCP transcript tools already were. Deleting search results makes one cut per run of
  neighbouring words and reads the timeline back once, instead of once per word (about 20
  seconds of spinning for 50 results). Holding J, L or Space in the editor no longer repeats
  the command.
- **Final Cut Pro no longer crashes when a caption transcription finishes.** The caption
  panel's transcriber ends on a background queue, and the code after it (regrouping, saving the
  draft for the open project) looked up the active timeline, a lookup that also loosens the
  dual-timeline browser's width constraints and lays the window out. AppKit aborts on layout off
  the main thread, so a Whisper caption run could take FCP down at the end (seen on 12.4 in the
  live sweep). The finish now runs on the main thread, and the constraint change always does.
- **Captures no longer come back as a thin strip while the Sections bar is showing.** With
  Final Cut Pro in the background, `capture_viewer`, `capture_timeline` and `capture_inspector`
  fell back to the widest visible window, and SpliceKit's Sections bar is a floating panel a few
  points wider than the main window, so every capture was a 2563 x 24 image of it. They now use
  Final Cut Pro's own main window (a `PEWindow`), and never a panel or child window. The live
  tool sweep also hides the Sections bar after `song_structure_sections`, which it used to
  leave up.
- **WebM and MKV (VP9/VP8) clips play at the right speed again.** Final Cut plays these
  through a stream-copied MP4 ("shadow") that SpliceKit writes with ffmpeg, rewriting the
  timestamps to a constant frame rate. ffmpeg 9 changed how that rewrite (`setts`) reads its
  expressions, so frames meant to be 1/30 s apart came out one second apart: the Viewer showed
  about one source frame per second. The rewrite now sets the stream's time base first
  (`-time_base:v`), which reads the same on old and new ffmpeg, and a remux whose length does
  not match the source is rejected instead of used. A true 30 fps or 24 fps file was also taken
  for 29.97 / 23.976 (the nearest standard rate now wins), which played 0.1% slow against
  its audio. Shadows made by older builds are not reused. Checked live on 12.4: 30, 24 and
  60 fps clips show the right frame at every time tried, and a clip with a flash and a beep on
  every second stays in sync in Final Cut's own export. A clip imported before this fix
  keeps its broken copy: Final Cut will not relink it to a shorter, repaired file ("must be
  long enough to cover all the clips"), so import the WebM again. `tests/test_urlimport_media.py`
  builds the helpers and runs the remux on real 24, 30, 60 and 29.97 fps WebMs with the
  installed ffmpeg.
- **Final Cut Pro's own dialogs are no longer answered behind your back after adding
  transitions.** SpliceKit answers the "not enough extra media" alert itself while it adds
  a transition. Adding transitions to all clips (and the direct `addTransitionsDirect`
  action) switched that on and never off when no alert came, so from then on every alert in
  Final Cut Pro was answered without being shown: a timeline delete was quietly cancelled
  and reported as done. It is now on only while the transitions are being added
  (`tests/test_transition_alert_scope.py`).
- **WebM and MKV clips are named after their file.** The stream-copied MP4 was called
  `<name>.<hash>.mp4`, so every import showed up as "Interview.6e70a541" (and was copied into
  Original Media under that name). The hash is now the folder
  (`URLImports/normalized/6e70a541/Interview.mp4`) and the clip is "Interview". Older
  `<name>.<hash>.mp4` files in that folder are no longer used, but are left where they are:
  a clip imported with "leave files in place" may still point at one. Two imports of the
  same file at once no longer share a temporary file (one could delete the other's), and a
  remux that comes out shorter than the source (a subtitle track that runs on past the
  picture) is accepted.
- **Final Cut Pro no longer crashes when captions are undone or removed right after they
  are made.** The caption panel refreshes each title 0.2, 0.75 and 1.5 s after setting its
  text; if the captions, or the clip they hang on, were gone by then, the refresh reached a
  detached title's torn-down render sources and FCP segfaulted (it crashed one live tool
  sweep). Each refresh now checks that the title still belongs to the open project first.
- **The MCP server survives Final Cut Pro restarts and says when it is out of date.** The
  first tool call after Final Cut Pro quit or restarted failed with "Connection closed"; it
  now reconnects first. A connection that drops mid-call says so and is not retried (the
  edit may have run). "Method not found" from the bridge now says that Final Cut Pro runs an
  older SpliceKit build and how to deploy the new one, and "Unauthorized" says where the key
  lives. And when the server's own code changes on disk after it started (a pull or a merge
  while the MCP client keeps the old process), every error ends with a note to reconnect the
  server and `bridge_status` reports `mcpServerCodeChanged`: a server started before bridge
  authentication existed failed every call with "Unauthorized" while the code on disk was
  fine. Successful results are left as they are, so anything parsing them keeps working.
- **The live tool sweep no longer leaves a download behind.** Each run left one
  "SpliceKit Sweep URL <n>.mov" in `URLImports/downloads`; it is deleted once its clip is.
- **Security: a web page can no longer drive Final Cut Pro through the bridge.** The bridge on
  127.0.0.1:9876 answered each line of a browser's HTTP request with a parse error and then
  ran the JSON body, so any page could POST a request (`lua.execute` included) and have it
  run. A connection whose line is not a JSON object (an HTTP request, a WebSocket handshake) is
  now closed before its body is read, and nothing runs until the client proves it holds the
  bridge key: 256 random bits the patched app writes on first launch to
  `~/Library/Application Support/SpliceKit/bridge-key`, readable by you only. The key itself
  never crosses the socket: every connection opens with a `bridge.hello` nonce and requests
  carry `"auth"`: HMAC-SHA256(key, nonce), so a program that grabbed the port while Final Cut
  Pro was closed would collect nothing it could use. One good answer authenticates the rest
  of the connection; a missing or wrong one (or the raw key, or another connection's answer)
  is refused ("Unauthorized", -32003) and the connection closed. Before the key, a line may be at most
  64 KB, so nobody on the Mac can grow FCP's memory with an endless one; the key file is never
  read or chmod-ed through a symlink, and only the process that holds the port reads or makes
  it. The MCP server, `scripts/splicekit_client.py` (which gains `--watch <event type>`),
  `tests/live/live_rpc.py` and the Logitech haptics plugin answer the challenge. Requests are also read whole
  once authenticated, however long (a fixed 64 KB buffer cut longer ones in two), and a JSON array no longer
  reaches the dispatcher. Live check: `tests/live/live_bridge_security_check.py`
  (`Sources/Bridge/SpliceKitServer.m`).
- **Rebuilding the patched copy can no longer leave you without one.** The patcher deleted the
  existing patched app before copying Final Cut Pro (about 7 GB), so a copy that failed part way
  (a full disk, an interrupted run) left nothing to launch. It now copies beside the old one,
  swaps the finished copy in, and only then deletes the old one; a failed copy leaves the old
  app as it was (`patcher/patch_fcp.sh`).
- **`deploy_and_restart` makes sure Final Cut Pro really started.** It ran `open` the moment
  the old process exited and never checked the result; macOS, still finishing the quit, could
  treat that as a no-op, so twice on 12.4 the tool reported "Launched" with nothing running and
  the bridge never came back. It now waits for the new process and asks once more when none
  appears. It also looks for the patched app only: it used to count the App Store Final Cut
  Pro as the one it had quit or launched (`mcp/splicekit_mcp/tools/dev.py`).
- **A new project no longer opens an old project's transcript or captions.** Saved transcripts
  and captions were filed under the project's name alone (the library and event names read
  empty), so a project named like an earlier one, such as a fresh test library's
  "QA Timeline", restored the earlier project's words; deleting or moving those words would
  have cut the wrong parts of the timeline. They are now filed under Final Cut Pro's own
  identifier for the project alone, so renaming a project keeps its transcript too, and a
  transcript saved the old way is still restored for the project it came from. Switching to a project with nothing saved now clears the panel instead
  of keeping the last project's words (`Sources/Core/SpliceKitRuntime.m`).
- **Titles and generators, fully: list, add exactly, read and change every setting.**
  `list_titles` lists every installed title and generator (Apple's and your own Motion
  templates) with its category, theme and full effect ID, and flags the names several templates
  share ("Bug" alone is fifteen lower thirds). `add_title` connects one at an exact time,
  length and lane (above or below the primary storyline; by default the lowest free lane
  above), with its words, text style and inspector settings, as one undo step — built off the
  timeline and connected with FCP's own anchor action, so no playhead move and no pasteboard.
  `get_title_parameters` reads each text field (words, font, size, bold / italic, color,
  alignment) and each published parameter the inspector shows, with its kind, value, range and
  menu options. `set_title_parameters` changes any of them, every value checked first, as one
  undo step that undo, redo and undo again restore. Ambiguous names, occupied lanes, times off
  the storyline, unknown parameters or options and out-of-range values are refused with what
  would work. Bridge: `titles.list`, `titles.add`, `titles.getParameters`,
  `titles.setParameters` (`Sources/Bridge/SpliceKitServerTitles.m`); live check:
  `tests/live/live_titles_check.py`.
- **The Transcript Editor can transcribe with Whisper large-v3, and does by default.** The
  engine dropdown now offers Whisper large-v3 (most accurate) and Whisper large-v3 turbo
  (faster) next to Parakeet, FCP Native and Apple Speech, through the same
  `whisper-transcriber` helper the caption panel uses; `set_transcript_engine` takes
  `whisper` / `whisperLargeV3` and `whisperLargeV3Turbo`. Whisper does not label speakers,
  so the Speakers checkbox is off for it; Parakeet still does. When Whisper is not
  installed a run falls back to Parakeet v3, and the status line and `get_transcript`
  (`engineNotice`) say so. The panel's status and error messages name the engine that ran,
  the dropdown follows an engine set over MCP, and the panel now also finds a Parakeet
  helper installed under `~/Library/Application Support/SpliceKit/tools/`. The engine
  picked in the dropdown is remembered across launches (one set over MCP lasts the
  session), and opening a project with a saved transcript no longer switches the engine
  to the one that made it.
- **`move_clips`: reorder primary-storyline clips in one call.** Name the clips by
  handle and where they go (`before=` / `after=` a clip, or the end); passing every clip
  gives a full reorder. It builds the permutation for the existing `spine.reorder` RPC,
  which until now only Lua scripts could reach. One undo step ("Shuffle Clips" in Edit >
  Undo, or the `begin_edit` group's name inside one); `dry_run` shows the new order first.
  The move removes the primary storyline's transitions, and the answer says how many;
  undo brings them back.
- **`remove_browser_clip`: take a clip back out of a library.** SpliceKit could put clips
  into a library and never remove them, so every `import_media` and `import_url` call left
  one behind and nothing short of Final Cut Pro's own UI could clear it. The bridge RPC is
  `media.removeClip`, which calls `-removeOwnedClipsObject:` on the event's
  `FFMediaEventProject` — the exact inverse of the add the import makes. The media file on
  disk is untouched. It refuses a project unless `include_projects` is passed, because
  removing a project removes a whole timeline, and it reports which kind it removed rather
  than calling a project "1 clip". `dry_run` lists what it would remove without removing it.
- **`get_audio_levels`: the audio of the timeline as numbers and a picture.** For one
  clip (its primary-storyline neighbours come along, summary only, so the cuts on both
  sides are compared), a list of clips, a time range or the whole timeline (first 100
  clips with audio), the peak and RMS level per slice (50 ms by default; longer for long
  clips) in dBFS, placed in timeline seconds, with the silence at each clip's start and
  end, the slices at full scale, the loudest moment, the first and last 100 ms, a
  sparkline per clip, a waveform strip returned as inline MCP image content, and for
  neighbouring primary-storyline clips that were both analysed the level jump at the cut
  (or the transition on the cut, under which FCP crossfades attached audio). The decoding
  runs in a new helper, `tools/audio-levels.swift` (AVFoundation audio decoding inside
  Final Cut Pro's process deadlocks), streaming so memory stays flat on long clips, built
  and ad-hoc signed by `make install` (patcher step 3c, which now also builds the silence
  detector the command palette's silence remover needs) and looked up in the patched
  app's SpliceKit.framework/Resources first. The bridge RPC is `timeline.getAudioLevels`;
  the clip-to-source-file mapping is the one `get_clip_info` reports. These are
  SpliceKit's measurements of the source media as decoded, not FCP's meters or
  waveforms: FCP's volume, fades, effects, retiming and the mix are not applied, and the
  answer says so. First run against a live Final Cut Pro: QA run 2 on FCP 12.3 (see Fixed below);
  `tests/live_timeline_reads_check.py --audio-check` re-runs it.
- **`add_clip_to_timeline`: a range of a browser clip onto the timeline.** The
  range (`start_seconds`/`end_seconds` from the clip's first frame) is written
  to FCP's pasteboard and placed with FCP's Edit > Paste (insert, the effect of
  W) or Paste as Connected Clip (connect, the effect of Q) at the playhead
  (`at_seconds` moves it first; for these two this is FCP's three-point edit),
  or appended at the end of the primary storyline (the effect of E); connect
  can be backtimed (Shift-Q); `dry_run` resolves without editing. The bridge
  (`browser.placeClip`) re-reads the timeline before and after (by object
  identity, so the 2000-handle table limit cannot fool it) and reports the
  placed clip, whether the range was honored and whether it landed where
  asked, within two frames (at least 50 ms), plus anything else the edit
  created. No overwrite: FCP has no paste that overwrites. Not yet run
  against a live Final Cut Pro; `tests/live_timeline_reads_check.py
  --place-check` does that. The legacy `browser.appendClip` / `insertClip` /
  `connectClip` answers keep `clip` as the name and gain the same report
  (`placementVerified` is now a real check). The server's instructions are now
  a task-organized map of the editing tools (developer/debug families are left
  out on purpose).
- **`move_clips` (and `spine.reorder`): undo, redo, undo works, and no crash.** The move
  kept its own undo entry, whose redo registered nothing: after undo -> redo the next undo
  was an empty "Shuffle Clips" step and the clips stayed moved. It also rebuilt the primary
  storyline without Final Cut Pro's model lock, so FCP's background render tracker could
  read it mid-rebuild and FCP quit (seen on fast undo / redo). The move now runs inside
  FCP's own edit transaction: FCP records it, any number of undo / redo steps alternate,
  and inside `begin_edit` / `end_edit` it joins that one undo step.
- **Transcript edits made while a transcription is running are refused, not misapplied.**
  A run clears the word list partway through and fills it again at the end, while
  `get_transcript` keeps listing the previous run's words until then. A
  `move_transcript_words` / `delete_transcript_words` / `delete_transcript_silences` in
  that window either failed with "Index out of range" (after the clear; about one live
  sweep in three) or cut the timeline by words that were about to be replaced (before
  it). They now answer "A transcription is running … wait until get_transcript shows
  Status: ready", before any undo group opens, so nothing lands in Edit > Undo. The live
  sweep waits for `Status: ready` as well as the sample word before editing.
- **The Transcript Editor window behaves like a normal window.** It floated at
  `NSFloatingWindowLevel` all the time with `hidesOnDeactivate` off, so it sat on top of
  every other app. It now floats above Final Cut Pro's own windows only while Final Cut Pro
  is the active app, and drops to the normal level (behind the app you switch to) when it
  is not. It has a standard title bar with minimize. Every time it is shown it opens centred
  in front of Final Cut Pro's window, on the display and desktop (Space) you are on, so it
  can no longer get lost on another desktop or display. The toolbar button brings a window
  that is open on another desktop, or minimized, to you instead of hiding it, and it goes
  dark when the window is closed with its close button or minimized.
- **Every SpliceKit window behaves the same way now.** Social Captions, the Audio Mixer,
  the SpliceKit Log, the Lua REPL and the windows Lua scripts open (`sk.alert`,
  `sk.prompt`) all floated above every app; the Log and the Lua REPL also joined every
  desktop. They now share the Transcript Editor's behaviour (`Sources/Core/SpliceKitWindows`):
  a standard title bar with minimize, above Final Cut Pro's windows only while it is the
  active app, behind other apps otherwise, and opened centred in front of Final Cut Pro on
  the desktop you are on. The Splices menu items bring a window that is open on another
  desktop or minimized to you instead of hiding it. `sk.toast` shows over Final Cut Pro's
  window and only while Final Cut Pro is active, not at status-bar level on every desktop.
  The Sections bar and the timeline Overview strip, which sit on the timeline, were
  floating panels on every desktop and so showed above other apps; they are now
  normal-level child windows of Final Cut Pro's window, on its desktop only.
- **Captions failed out of the box: "Whisper large-v3 transcriber not found".** Whisper
  large-v3 is the caption panel's default engine, but its helper (`whisper-transcriber`)
  was only built with `scripts/build-transcribers.sh --all`, so `make install`,
  `make deploy` and `make transcribers` never built it and every caption run failed. It is
  now built by default next to `parakeet-transcriber` (a failed build is still not fatal),
  and a redeploy that wipes the framework's Resources copies back the installed
  Application Support copy when this checkout has no build of its own. WhisperKit is
  pinned to exactly 0.18.0 with its `Package.resolved` committed, as FluidAudio is. When
  the Whisper helper is missing anyway, the caption panel falls back to Parakeet v3 rather
  than failing, logs it, says so in its status line, and `get_caption_state` reports it as
  `Engine fallback`. The engine menu and the download message now give large-v3's real
  size, ~3 GB on disk, not ~1.5 GB. Proven outside Final Cut Pro: the built helper
  transcribes a spoken "The quick brown fox jumps over the lazy dog" with large-v3, every
  word with its timing.
- **The OTIO round trip lost the edit.** Exporting the QA project — three items on the primary
  storyline, the first a compound clip holding two clips of its own, plus a connected clip
  anchored inside it — reported "1 track, 2 clips", and re-importing produced four gaps and
  41.034s where 40.040s went in. Four separate causes:
  - `otio-fcpx-xml-adapter` 1.0 was the only reader and it crashes on a nested `<ref-clip>`,
    so a compound clip was swapped for a gap of the same length before it ever saw it — the
    compound clip and the connected clip anchored inside it were simply gone. FCPXML is now
    read directly (`_otio_fcpx_build_timeline`): a `<ref-clip>` is flattened into the clips it
    actually contains, trimmed as it is trimmed, with its connected clips re-anchored onto
    whichever of them covers the moment they sat at. The adapter stays as the fallback for
    shapes this does not recognise, and both upstream fixture tests still pass through it.
  - Anchored clips had nowhere to go. Each lane is now its own OTIO track, with a leading gap
    so a clip anchored twelve seconds in lands twelve seconds in.
  - Every clip came back as a `MissingReference` — nothing to play. Clips now carry an
    `ExternalReference` built from the `<asset>`'s media-rep, with `available_range` from the
    asset's own start and duration.
- **The `.otio` -> FCPXML converter then dropped almost everything on the way back.**
  - It crashed outright on `"available_range": null` with `-[NSNull objectForKeyedSubscript:]`.
    JSON null is a real object in Objective-C, so `ref[@"available_range"]` was truthy and the
    next subscript killed it. Nulls are now stripped once, at the door.
  - It pinned every `<asset start="0s">` and wrote clip in-points relative to that. Final Cut
    Pro validates a clip's in-point against the asset's start and **silently drops anything
    outside it while still reporting the import succeeded**: camera media starting around
    1705373670/30000s had every clip thrown away. The media's real start is now carried
    through and in-points are written to match it.
  - It wrote spine items as `<clip>` with a nested `<video>`, on the belief that `<asset-clip>`
    has a restricted DTD. On FCP 12.3 that is backwards: FCP's own export nests
    `<adjust-transform>` and anchored clips inside `<asset-clip>`, and it is the `<clip><video>`
    form that gets dropped. Measured both ways against build 450152 — the same document imports
    as 1 spine item as `<clip><video>` and 4 as `<asset-clip>`.
- **`cleanup_temp_projects` reported "No scratch import projects found" while `_SKPaste_*`
  projects sat in the library.** It enumerated `library _deepLoadedSequences`, which only
  answers sequences Final Cut Pro currently has loaded, and a scratch project that was imported,
  copied from and switched away from is not loaded; it now walks the library's events through
  the same `SpliceKit_browserClipsOfEvent` that `browser.listClips` uses. It also gated on
  `-isProject`, which likewise only answers YES once the sequence is loaded. And the paste route
  itself was never named in `SpliceKit_isScratchImportProjectName`.
- **Trashing a scratch project would have trashed the whole event it lived in.**
  `SpliceKit_libraryItemForSequence` asked the sequence for `-libraryItem`, which answers the
  `FFEventRecord` the project lives **in**, not the project's own record — for the QA timeline,
  the event holding every source clip. Two such event trashes were found in the library's
  `__Trash`. It now prefers `-targetSequenceRecord` and refuses an event record outright.
- **The FCPXML paste route leaked its temp project.** It asked
  `-[FFAnchoredTimelineModule deleteSequence:]` to remove it, from a module that is back on the
  user's sequence by then; that silently did nothing. It now trashes the project's own library
  record and logs when it cannot.
- **`browser_list_clips` offered items that were already in the library trash.**
  `-displayOwnedClips` keeps answering an item after it is trashed, renamed with a random
  suffix, so cleanup reported the same projects again right after removing them. Trashed items
  are now dropped from the listing.
- **`browser_list_clips` reported `"isProject": false` for every project Final Cut Pro had not
  loaded.** `-isProject` only answers YES once the sequence is loaded, so right after launch
  every project except the open one read NO — and callers duly handed a project to
  `add_clip_to_timeline`. `-sequenceType` answers `"sequence"` for an unloaded project and
  `"clip"` for a source clip, so the two together cover both states.
  `SpliceKit_browserItemIsProject` is now the one implementation, used by `browser.listClips`,
  `browser.placeClip`'s refusal and `media.removeClip`.
- **`open_project` could not open a project Final Cut Pro had not loaded, its `event=` filter
  never matched, and a partial name could beat an exact one.** It searched
  `library _deepLoadedSequences`; it now walks the library's events, the same walk
  `browser_list_clips` makes. The event name came from `-[FFAnchoredSequence event]`, which FCP
  12.3 does not answer, so every candidate reported `event=""` — including in the "Available:"
  list the error prints, which is how it went unnoticed; the event is the object holding the
  sequence, which the new walk has in hand. And Final Cut Pro hands out "QA Timeline 1" when
  "QA Timeline" is taken, so `open_project("QA Timeline")` opened whichever the walk reached
  first. An exact name now wins.
- **Final Cut Pro crashed when a bridge edit ran during a timeline drag.** A drag over the
  timeline holds a temporary transaction open, and ending it runs the same
  `-[FFUndoHandler undoableEnd:option:error:]` the modal-dialog crashes died in
  (`-[TLKTimelineView draggingExited:]` -> `_handlerDidStopTracking:` ->
  `_endTemporaryTransactionWithCommit:error:`). The existing guard only covered a modal dialog,
  so an FCPXML import running over the bridge went straight through. Anything that changes the
  document now waits for the drag to finish, the same way it waits for a dialog, and says so;
  `-isTracking` is Final Cut Pro's own flag, which it gates its own actions on. Reads are
  unaffected. `SpliceKit_methodIsAllowedDuringModal` is now `SpliceKit_methodIsAllowedWhileBusy`,
  since it answers for both.
- **`beat-detector` was never built or installed by the Makefile.** `make tools` and
  `make install` now compile and ad-hoc sign it like `audio-levels` and the other Swift helpers.
- **`make tools` / `make deploy` failed on `tools/mixer-app` under Swift 6.4** because `@State`
  is a macro and bare `swiftc` from Xcode Command Line Tools has no SwiftUIMacros plugin. The
  Makefile now passes **`-plugin-path`** to the SwiftUIMacros dylib when one exists on the machine.
- **Markers were placed in the wrong time base in three code paths.** The range passed to
  `actionAddMarkerToAnchoredObject:` must be in the clip's **source media** coordinates
  (`range.start = clipSourceStart + (desiredTimelineTime − clipTimelineStart)`). Add-marker,
  batch marker, and scene-mark flows now use that mapping.
- **Marker remove, rename, retype, and complete always answered "not supported on this Final Cut
  Pro build".** Those selectors live on **`FFAnchoredSequence`**, not `FFAnchoredTimelineModule`;
  the bridge now targets the sequence.
- **Scene detection picked an arbitrary clip and could descend into a compound.** It now resolves
  one target (handle, sole selection, or playhead clip; error with candidates otherwise), refuses
  compound / multicam / synchronized clips unless you name an inner clip or pass `file_url`, and
  decodes only the clip's used source media range. Detect is read-only; **`mark_scene_changes`** and
  **`blade_scene_changes`** are separate tools. Reported cut times are file seconds; mark/blade map
  them onto the clip. **`file_url`** analysis refuses mark/blade. On FCP 12.3 it also uses the same
  media URL resolver as **`get_clip_info`** (`originalMediaRep.fileURL` alone is often nil).
- **`mark_scene_changes`, `add_markers_at_times`, and `delete_transcript_words` are each one undo
  step** (one Edit > Undo reverts the whole operation).
- **`get_active_libraries` listed pointer dumps** instead of usable library names; it now returns
  display names and paths.
- **`analyze_song_structure` (structure-analyzer) emitted a zero-length trailing section** at the
  end of the report; that spurious section is gone.
- **The Vision Pro RPC namespace was never wired into the request dispatcher**, so all 16
  `visionpro.*` methods returned "Method not found" even though the handler was implemented and
  compiled in. Requests whose method name starts with `visionpro.` are now dispatched by prefix.
- **`debug.setConfig`, `debug.resetConfig` and `debug.enablePreset` ran on the bridge's background
  queue** and Final Cut Pro raised "Modifications to the layout engine must not be performed from
  a background thread". All three now perform their work on the main thread.
- **`debug.observeNotification` ignored stop/remove** and answered "Already observing". Start and
  stop are normalised to add and remove like the other debug observe endpoints.
- **`debug.getImageSymbols` ignored its `limit` parameter** and walked every class and method in
  the image calling `dladdr` on each; on the 21 MB Flexo framework that timed out the bridge. It
  now honours `limit`, enforces a 2 s budget, and reports `truncated`, `stopReason`, and
  `classesScanned`. `debug.getImageSections` and `runtime.dumpMetadata` had the same unbounded
  walk and received the same guards.
- **Together, the fixes above stop `tests/test_mcp_endpoints.py` from crashing Final Cut Pro.**
  That suite previously crashed FCP with SIGSEGV inside Apple's CoreAnimation layout (3/3 runs,
  including on a clean tree at c7bd882 with none of these changes). It now completes 3/3 with
  exit 0 and leaves the timeline unchanged.
- **The retime note called a variable-frame-rate file's average rate its nominal rate** (QA run
  4: a 30 fps screen recording with dropped frames, averaging 29.74 fps, was reported as
  "nominally 29.740 fps"). `AVAssetTrack.nominalFrameRate` is frame count over duration. The
  helper now also reads the rate the track's shortest frame duration corresponds to
  (`minFrameDuration`; not reported above 240 fps) and answers both as what they are
  (`videoFrameRateAverage`, `videoFrameRateShortest`; `videoFrameRate` stays the average); the
  note names both, calls a file whose readings differ a variable-frame-rate recording, asserts
  FCP's Rate Conform only when both differ from the project's rate and says the question is open
  when they straddle it (a 29.97 fps file in a 600-tick timescale reads 30.000 by its shortest
  frame). Not yet re-run against that file.
- **`list_menus(validate=True)` did not resolve the Edit > Undo title, and reported the item
  disabled while an undoable step existed** (QA run 4): AppKit resolves Undo / Redo through the
  key window, and with Final Cut Pro in the background, the state SpliceKit is normally driven
  in, validation leaves them "Undo" / "Redo" and disabled. `menu.list` now also returns
  `undoState` (canUndo / canRedo and the action names, read from the library document's undo
  manager, which is what Edit > Undo and `history_action` act on) for the Edit menu or the whole
  menu bar, and a `note` that action names resolve in the title regardless of focus while enabled
  states follow the key window. Measured on 12.3 with FCP not frontmost: title reads e.g. Undo Trim,
  disabled.
- **Window captures reported success on a one-colour image** (QA run 4: Viewer chrome around
  black gap content fooled the first flat test). `viewer.capture`, `timeline.capture`,
  `inspector.capture` and `timeline.captureClipFrame` now test the captured image for a single
  flat colour (32×32 downscale, uniform border trimmed per edge, inner pixels within 2/255) and
  answer `flat`, `flatColor` and a `warning`; the status stays ok because a flat frame can be real
  (a black frame). The MCP tools print the warning; the live check says the frame is not verified.
- **The dialog summary picked up a popup's value as a field** (QA run 4: "Compound Clip Name: /
  Library: / Item 1"): labels ending in a colon are taken first now, other text only when fewer
  than two of those exist.
- **`get_clip_info` invented a source media file for a compound clip** (QA run 3, the surviving
  half of run 2's compound-clip bug): for a compound clip on the timeline (FCP: reference clip,
  its `isReferenceClip` flag; a multicam or synchronized clip answers the same flag) it named the
  first media file found inside, read the compound's
  own inner range as that file's start timecode, and decoded frames from it, which at some times
  showed footage the Viewer never plays there. The bridge now applies the same
  `isCompoundClip` / `isReferenceClip` reading `get_audio_levels` uses (plus the nested-source
  depth check): such a clip reports `containerKind`, no `sourceMedia`, no start point and no
  frame, with a `sourceMediaError` / `frameError` saying why and pointing at
  `capture_clip_frame`. Connected clips now carry the same `isReferenceClip` / `isCompound`
  flags as spine items, `get_timeline_clips` marks them `[reference clip]` / `[compound clip]`
  in its text with a one-line legend, and `tests/live_timeline_reads_check.py --clip-info-check`
  now picks an ordinary clip first, checks a second frame at 80% into it (the requested time, the
  file time and the decoder's actual time must agree) and fails when a container clip is given a
  source file or a media-file frame.
- **`get_audio_levels` read 3 dB high on dual-mono files** (QA run 3: every figure exactly
  +3.0 dB above ffmpeg's volumedetect on three files; a file whose true peak is -2.9 dBFS would
  have been counted as at full scale). The helper decoded a mono mixdown; an exact +3.0 dB is
  what a power-preserving mixdown gives for two channels carrying the same signal. The helper
  (`tools/audio-levels.swift`) now decodes up to eight audio tracks, each at its own channel
  count, and pools the channels: a slice's peak is the loudest sample in any channel and its RMS
  is over all channels' samples, by construction the figures volumedetect gives for the same range
  of a file with one audio track (not yet re-measured against ffmpeg on a Mac) (`channelsMode:
  "pooled"`; several audio tracks are pooled, each weighted by its channels). On ordinary stereo
  files the peak now reads the true per-channel maximum, up to 3 dB above the old mixdown's peak
  where the two channels' peaks do not coincide, so full-scale counts can rise there; the RMS is
  unchanged. The mono mixdown remains only as the fallback when no track decodes that way, is
  named `mixdownMono` in the answer with its +3 dB caveat, and the header now says how channels
  are treated. `channels="separate"` now reports each channel of the first track (up to eight,
  no longer two) with its own peak max, RMS mean and full-scale count next to the pooled line;
  the QA report's "summary line missing in separate mode" could not be reproduced offline (the
  renderer prints it unconditionally), so this round adds the per-channel figures instead.
- **`get_audio_levels` can now say when a frame-rate conform explains the retime flag.** The
  helper reports the media file's video frame rate; when FCP's `isRetimed` is true and that rate
  differs from the project's, the note says the file is rate-conformed (FCP's Rate Conform),
  that a conform on its own was seen to set the flag (QA run 3) and that FCP's conform keeps the
  mapping, and that a speed change on top of it cannot be told apart; when the rates match, that
  a conform is unlikely to be the reason and the clip is most likely retimed. QA run 3
  established the case: a 30 fps, variable-frame-rate .mp4 screen recording in a 29.97 fps project answered
  `isRetimed` = true at 100% speed, both 29.97 fps .mov files answered false (QA run 4: that
  .mp4 is a variable-frame-rate recording averaging 29.74 fps; see above).
- **A trim inside a `begin_edit` group logged no `[Trim]` line** (QA run 3); one line per trim
  now, naming the group, its own closed undo step, or why none could be opened.
- **The pending-dialog note named the Compound Clip Name sheet "Window"** (QA run 3): AppKit's
  placeholder title. `detect_dialog` and the `dialogPending` note now carry a `summary` built
  from the sheet's field labels ("sheet with the fields Compound Clip Name: / In Event: /
  Starting Timecode:") when the title is a placeholder.
- **`list_menus` could not show a validated title such as Edit > "Undo Trim"** (QA run 3): it
  read the static titles. `list_menus(validate=True)` (RPC `menu.list` `validate`) now runs
  each listed menu's validation first, what AppKit does when the menu opens, so titles set on
  validation and the enabled states are current. Off by default. QA run 4: with Final Cut Pro in
  the background this does not resolve Undo / Redo (see the run-4 entry above).
- **`get_audio_levels` skipped every clip whose media file carries a start timecode** ("the
  clip lies entirely before the start of its media file"; QA run 2: three of five clips, the
  ones with audio). The clip's start point in its source media was read from
  `trimStartTime` / `trimmedOffset`, which FCP 12.3's clips do not answer, and the media's
  timecode origin (`unclippedRange.start`, tens of thousands of seconds for a camera file)
  was then subtracted from a zero that had never been read. The start point now comes from
  the clip's `clippedRange` (the reading the transcript panel's clip-to-file conversion has
  always used), then the older selectors; when none answers, the levels start at the file's
  start and the answer says so instead of subtracting anything; a helper "empty range" is
  reported as a mapping that does not fit, naming the readings. `get_clip_info` reads the
  start point the same way.
- **`trim_clip` could not be undone** ("Cannot undo - nothing to undo"): `operationTrimEdit`
  changed the model without an undoable action. The trim is now one undo step, "Trim",
  opened and closed with the same `actionBegin:` / `actionEnd:save:error:` pair
  `begin_edit` uses (inside an open `begin_edit` group, that group's step covers it); the
  answer names the step. The live check restores the edge with a compensating trim when
  an undo fails, instead of leaving the timeline changed.
- **A compound clip was not detected and was analysed against the wrong file.** On the
  timeline a compound clip is an `FFAnchoredClip` that answers `isReferenceClip` = YES
  (verified on 12.3; an ordinary clip's `FFAnchoredCollection` answers NO to both
  `isCompoundClip` and `isReferenceClip`). Both flags are asked now: `isCompoundClip` gives
  `kind: compound clip`, `isReferenceClip` alone gives `kind: reference clip` (a compound,
  multicam or synchronized clip stands in for an event clip the same way, so it is not
  called a compound clip); `get_timeline_clips` carries `isCompound` or `isReferenceClip`,
  and `get_audio_levels` skips both. Independently, it skips any clip whose first media
  component was found two or more containers down, since nothing says which part of the
  clip that file is.
- **`timeline_action` said "ok" while Final Cut Pro was waiting on a sheet** (QA run 2:
  `createCompoundClip` and its Compound Clip Name sheet). The answer now carries
  `dialogPending`, the dialog's description and a note pointing at `detect_dialog` /
  `click_dialog_button` / `dismiss_dialog` when a sheet or modal dialog is open after the
  action. The check runs at the RPC entry only, so batch actions, `blade_at_times`, the
  command palette and Lua, which run actions in loops, are unaffected.
- **`add_clip_to_timeline` reported `status: ok` with nothing placed.** An edit after which
  no new clip appears is an error now (the pasteboard replacement and playhead move are
  reported with it). A project (FCP's `isProject`), including the open timeline's own, is
  refused as a source, and `browser_list_clips` marks projects with `isProject: true`.
- **`select_clip_in_lane`'s `candidatesInLane` counted only the clips before the match**;
  it counts the whole lane.
- **End times were truncated when a clip started at time zero**: `start + duration` was
  formed by integer division in the start's timescale (timescale 1 at zero), so an
  18.018 s clip ended at 18.000 s in `get_timeline_clips` and `get_audio_levels` while
  `get_clip_info` said 18.018 s. The sum is now exact when one timescale is a multiple of the
  other and rounded otherwise, in every reader.
- **The "retimed clip" note overstated what is known.** FCP's `isRetimed` flag was true on
  two clips whose file range mapped 1:1; the flag may also cover a frame-rate conform.
  The note and the tool text now say which flag answered and that SpliceKit cannot tell a
  speed change from a conform.
- **The log said nothing useful about any of this.** `~/Library/Logs/SpliceKit/splicekit.log`
  now records each clip `get_audio_levels` skips, with its reason, and each helper run
  (file, range, time), the undo step a trim opened, a placement after which nothing
  appeared, and a dialog left open by an action.
- **Ordinary clips were classified as compound clips.** Final Cut Pro wraps every clip
  that carries both video and audio in an `FFAnchoredCollection`, and SpliceKit read that
  class name as "compound clip": `get_clip_info` said `kind: compound clip` for camera
  footage, `get_audio_levels` skipped every such clip ("no single source media file") and
  analysed nothing on an ordinary timeline, `trim_clip` refused them, and
  `get_timeline_clips` flagged them `isCompound`. FCP's own `isCompoundClip` flag is asked
  now (FCP 12.3's FFAnchoredCollection answers it: false for those clips, per the QA run on
  a Mac); a multicam flag, when one answers, gives `kind: multicam clip`, skipped by
  `get_audio_levels` the same way. `trim_clip` refuses transitions and storylines (primary
  or connected) only.
- **`tools/audio-levels.swift` did not compile with Swift 6.4** (`as? CMFormatDescription`
  is an error there: "conditional downcast to CoreFoundation type will always succeed"), so
  `make install` produced a patched app without the helper and `get_audio_levels` always
  reported it missing. The cast compares the CF type ID now; that form was compiled and run
  under Swift 6.4 on macOS 27 in the QA session (192 kHz mono, stereo per channel, a 186 s
  file in 0.18 s at 23 MB).
- **`make install` hid that failure behind "Verified on this Mac".** It now checks the
  patched framework for `audio-levels` and `silence-detector`, names any missing one in the
  final banner and exits non-zero; patcher step 3c prints the compiler output. `make
  install-check` reports the helpers and exits non-zero when the app is not patched, a
  helper is missing, the MCP virtualenv is missing or stale, or the live read fails; it
  used to run the live check against a stale virtualenv, print a traceback and exit 0.
- **`add_clip_to_timeline` by `name` or `index` never found a clip** ("Clip not found"):
  the lookup asked events for `ownedClips`, which FCP 12.3 does not answer as an array. It
  now walks the same `displayOwnedClips` listing `browser_list_clips` shows, so `index` is
  that listing's index, and the error says what was searched. It also accepted the handle
  of a clip already on the timeline and appended a copy of it; such handles are refused,
  with FCP's copy and paste named as the way to repeat a timeline clip.
- **`select_clip_in_lane` found no connected clips** ("0 candidates in that lane"): it read
  each spine clip's `anchoredItems` as an NSArray, which FCP does not hand back for every
  clip. Candidates now come from the same walk `get_timeline_clips` reports (lane relative
  to the primary storyline, absolute range, nested clips included), the selection goes
  through the path `select_clips` uses, and the answer carries the clip's range and whether
  it is selected.
- **`import_media(event=...)` failed for every event name** ("No event found"): the lookup
  asked `FFEventRecord` for `name`; it answers `displayName`, the name the browser shows.
  The error now names the event that was asked for.
- **`bridge_status` reported the Mac's uptime as `process_uptime_seconds`** (it read
  `systemUptime`) and a stale version, 3.1.148: the patcher's own clang compile passed no
  `-DSPLICEKIT_VERSION`, so the header's fallback won. Uptime now counts from SpliceKit's
  load into the process (at launch), the patcher passes the version from
  `Version.xcconfig`, and the header fallback reads "unversioned" instead of a number.
- **`tests/live_timeline_reads_check.py` misread refusals**: a JSON-RPC error object was
  tested as if it were a string, so `--place-check` failed on a correct refusal and
  `--audio-check` could not recognise "helper not found". Errors are reduced to their
  message before the checks see them.
- **`Scripts/launch.sh` looked for the patched app under `~/Applications/SpliceKit`**, where
  older patchers put it; `make install` installs "Final Cut Pro Modified.app" in
  `/Applications`, which it checks first now.
- **Bridge round trips are serialized.** The 2.x SDK runs synchronous tools in
  worker threads, so two tool calls can overlap; the shared socket to the bridge
  is now guarded by a lock so responses cannot be mixed up between them.
- **`batch_color_correct` and `batch_apply_effect` with `clip_count=0` are
  bounded at 1000 clips** instead of looping until the bridge reports an error.
- **Startup no longer waits on a busy Final Cut Pro.** The import-time plugin
  probe uses a 2 s timeout (the bridge connect timeout is now 5 s, reads 30 s),
  so the MCP handshake is not held up by a main thread stuck in a dialog.
  `reload_plugin_tools` no longer re-registers tools it already added, and the
  bridge socket is closed at exit. `SPLICEKIT_HOST` other than loopback is
  refused unless `SPLICEKIT_ALLOW_REMOTE=1`.

### Removed
- `tests/livecam_mask_history_soak.m`, a soak test for LiveCam, which was removed earlier,
  and fake-bridge answers in `tests/mcp_server_check.py` for RPC names that do not exist.
  `SpliceKitServerPalette.m` is now `SpliceKitServerDualTimeline.m`: the command palette is
  gone and the file only holds the dual timeline handlers.
- **LiveCam and the Command Palette.** Both features are gone: their panels, toolbar buttons,
  Splices menu items, the Cmd+Shift+P shortcut, the palette's voice dictation, the
  `liveCam.*` and `command.*` bridge RPCs and the MCP tools `livecam_open`, `livecam_close`,
  `livecam_status`, `show_command_palette`, `hide_command_palette`, `search_commands` and
  `execute_command`. Every command the palette ran has its own MCP tool (timeline_action and
  the other action dispatchers, apply_effect, apply_transition, insert_title, the transcript,
  beat, montage and dual-timeline tools), and `execute_menu_command` reaches any FCP menu
  item. `apply_transition_to_all_clips` called through the palette and now calls
  `timeline.action` directly. Only the Transcript Editor button is left in Final Cut Pro's
  toolbar; a saved toolbar layout that still holds the old buttons is cleaned up at launch.
  The camera and microphone permission text are Final Cut Pro's own again after the next
  `make install`.
- **SpliceKit runs no language model of its own any more.** It only exposes tools over MCP,
  and the MCP client does the thinking. The Command Palette's natural-language engines are
  gone: Apple Intelligence and Apple Intelligence+ (the FoundationModels Swift scripts the
  palette wrote to a temp file and ran with `swift`), and Gemma 4 (the `mlx_lm.server` it
  started on port 8080, the `pip install mlx-lm` it ran when the package was missing, and
  the model download that followed). With them went the AI engine popup under the palette,
  Tab-to-ask-AI and the automatic AI query after a pause with no matches, the RPCs
  `command.ai`, `command.aiGemma` and `command.aiAppleAgentic`, the MCP tools `ai_command`
  and `ai_command_gemma`, the `aiEngine` and `gemmaModel` bridge options (`options.get` /
  `options.set`), and the `SpliceKitAIEngine` / `SpliceKitGemmaModel` user defaults, which
  are no longer read. The palette's fuzzy search, command execution, favorites and voice
  dictation (it types what you say into the search field) are unchanged, as are
  `show_command_palette`, `hide_command_palette`, `search_commands` and `execute_command`.
  Transcription engines (Parakeet, Whisper, Apple Speech, FCP Native) are not affected.
- **Blackmagic RAW (BRAW) support is gone.** The prototype format reader, its probe tool
  and the `braw_probe` MCP tool have all been removed; nothing in `Sources/`, `mcp/`,
  `tests/` or `docs/` refers to BRAW any more. Entries further down this file describe it
  as it shipped in earlier releases and are kept as history, not as a description of this
  build. `.braw` files behave exactly as they do in unmodified Final Cut Pro.
- **Vision Pro support is gone.** The whole `visionpro.*` RPC namespace and its 16 MCP
  tools (the AIME exchange, the camera and mask paths, the preview panel) have been
  removed. They never worked in this fork to begin with — the namespace was never wired
  into the request dispatcher, so every one of those tools answered "method not found".
  Nothing is sent to the local network by SpliceKit any more. Mentions of Vision Pro left
  in `docs/FCP_APPLICATION_INTERNALS.md` and `docs/fcp_defaults_keys.csv` are about Apple's
  own spatial-video features inside Final Cut Pro, which are untouched.
- **Every remaining path that could send data off this Mac, except the user's
  own actions.** The dylib's Sentry stubs and their call sites (breadcrumbs,
  launch phases, RPC exception capture), the patcher's Sentry SDK and Sparkle
  auto-update packages, the "Check for Updates" command, the "Share Logs"
  button (which uploaded the latest FCP crash report and SpliceKit logs to
  filebin.net), the `SUFeedURL` / `SUPublicEDKey` / `SUEnableAutomaticChecks`
  keys, the `appcast.xml` feed and the `release.sh` script (Sentry dSYM upload,
  Sparkle signing, GitHub release) are gone. Crash handling is the local
  NSException/signal logger writing under `~/Library/Logs/SpliceKit`. What
  still talks to the network is listed in `docs/THIRD_PARTY_DEPENDENCIES.md`:
  the loopback bridge and
  downloads the user starts (URL import, transcriber models, the `mcp`
  package from PyPI, install-time Homebrew/Python and `insert_dylib`).

## [3.3.9] — 2026-08-29

### Added
- **LiveCam now shows a live dBFS audio monitor directly below the microphone
  selector.** The larger color-coded meter includes a numerical peak readout,
  peak-hold marker, headroom scale, and a held clipping warning.
- **Optional Logitech MX Master 4 haptic feedback is now supported through the
  included Logi Options+ plugin source.** SpliceKit emits typed events for FCP's
  native haptics as well as clip and playhead snapping, with editable waveform
  mappings for the mouse.

### Changed
- **LiveCam's green-screen pipeline now remains bounded during long sessions.**
  Mask history uses materialized pooled buffers, adaptive inference timing, and
  the selected capture resolution instead of accumulating lazy image graphs or
  silently falling back to a larger camera format.
- **Smooth Scroll now animates FCP's native playhead at display refresh.** It
  reuses one display link, hands the first frame off cleanly, and safely restores
  FCP's scrolling behavior after interactions or when the feature is disabled.

### Fixed
- **LiveCam recordings no longer force mono USB microphones through a fixed
  stereo writer format.** Audio encoding now follows AVFoundation's
  session-aware recommendation, preserves the microphone's native capture
  format, and runs callbacks on an audio-priority queue. This removes the
  Shure MVX2U's unnecessary real-time mono-to-stereo conversion and protects
  capture from 4K video pressure. LiveCam status and logs now also report the
  source sample rate, channel count, and any source-timestamp discontinuities
  separately from writer back-pressure drops.
- **The LiveCam audio monitor now decodes each Core Media buffer using its live
  channel layout and buffer count.** This fixes the meter appearing correctly
  but remaining frozen with microphones that supply a variable-sized
  `AudioBufferList`.
- **Smooth Scroll now handles duplicate playback notifications and FCP 12.3's
  anchored timeline state correctly.** Native scrolling is reliably restored
  when playback ends, a user interacts with the timeline, or the timeline is
  torn down.

## [3.3.2] — 2026-04-21

### Changed
- **SpliceKit is now authoritative for BRAW playback even when third-party
  Media Extensions are installed.** Apple prioritises Media Extension
  video decoders (e.g. BRAW Toolbox's Decoder.appex) over legacy
  in-process VT registrations. SpliceKit now overrides four
  `FFMediaExtensionManager` predicates so FCP's Media Extension routing
  consistently sees the in-process VT decoder as authoritative for the
  six BRAW FourCCs (`braw`, `brxq`, `brst`, `brvn`, `brs2`, `brxh`):
  - `copyDecoderInfo:` returns nil — Media Extension lookup misses,
    decoder selection falls through to `VTRegisterVideoDecoder`'s
    in-process registry where `SpliceKitBRAW_registerInProcessDecoder`
    has bound all six variants to `SpliceKitBRAWInProcess_CreateInstance`.
  - `copyProcessorInfo:` returns nil — same routing intent for the RAW
    processor side (SpliceKit handles BRAW RAW adjustments in-process
    via the `FFSourceVideoFig.setRAWAdjustmentInfo:` hook in
    `SpliceKitBRAWRAW.mm`; we don't want a third-party RAW processor
    inserted into the pipeline).
  - `isAppExclusiveDecoder:` returns YES — signals "the in-app decoder
    is exclusive for this codec, skip Media Extension lookup".
  - `isDecoderUsingMediaExtension:` returns NO — callers that gate on
    this predicate (cache invalidation, Inspector display,
    asset-rep-provider selection) believe FCP is using the in-process
    path even when a third-party Media Extension is registered for the
    codec.

  Other codecs are still routed to whichever Media Extension claims
  them (Sony Raw via nablet, AVI/MKV via QLVideo, etc.). The first
  redirect for each FourCC logs one line so it's visible at startup;
  subsequent calls are silent.

  Known limitation: this only changes decoder/processor selection.
  Format reader selection (the .braw container parser) lives below FCP
  in `mediaextensiond` and is not yet redirected — Apple resolves
  format readers by UTI lookup before the asset reaches `FFAsset`, so
  if BRAW Toolbox's `FormatReader.appex` is installed it can still win
  that lookup. Disabling its format reader requires either OS-level
  `pluginkit -e ignore` (heavy-handed; affects all apps) or shipping
  SpliceKit's own format reader as a competing Media Extension; both
  are tracked separately.

### Fixed
- **Crash in FCP's thumbnail manager when an installed Media Extension
  returns nil for a VTExtensionProperties key.** FCP's thumbnail dispatch
  thread calls `-[FFMediaExtensionManager copyDecoderInfo:]`, which calls
  Apple's `VTCopyVideoDecoderExtensionProperties`. That function builds a
  CFDictionary of six required keys (extension identifier, name, URL, host
  bundle name, host bundle URL, codec name) by querying the matched
  Media Extension. If any value resolves to nil — for example, an
  extension whose `CodecInfo` array does not declare an entry for the
  FourCC the format description carries — VT calls
  `__setObject:forKey:` with nil and `__NSDictionaryM` raises
  `NSInvalidArgumentException`. The exception unwinds to FCP's uncaught
  handler and abort()s the process. SpliceKit now wraps non-BRAW codec
  lookups in a `@try`/`@catch` that swallows that one specific exception
  (matched on `__setObject:forKey:` + `object cannot be nil` reason text)
  and returns nil, mirroring the `kVTCouldNotFindExtensionErr` path that
  FCP already handles cleanly. Any other exception is re-raised so we
  don't hide unrelated bugs. (BRAW codecs avoid the original method
  entirely under the routing change above, so they can't reach the
  crash.) First catch logs in full; subsequent catches throttle to one
  log line per minute with a running count.
- **LiveCam camera/microphone access is restored.** Re-signing Final Cut
  Pro with `--entitlements` replaces Apple's full entitlement set on the
  bundle, which stripped `com.apple.security.device.camera`,
  `com.apple.security.device.microphone`, and
  `com.apple.security.device.audio-input` so LiveCam's "Allow Camera"
  button did nothing and TCC silently denied every request. The patcher
  now injects the three device entitlements into every codesign invocation
  (BRAW plugin bundles, framework, app bundle) and signs with
  `--options runtime` so the hardened runtime is engaged. The modded
  app's `Info.plist` also gains `NSCameraUsageDescription` and
  `NSMicrophoneUsageDescription` so TCC has a consent string to show.
- **Final Cut Pro is now launched via `NSWorkspace.openApplication`
  instead of `Process()`.** macOS TCC tracks a "responsible process" for
  privacy decisions; spawning FCP through fork+exec from the patcher made
  the patcher the responsible process for all of FCP's subsequent
  camera/mic requests, so tccd checked the patcher's entitlements and
  declined. Routing through LaunchServices makes FCP its own top-level
  process and lets TCC evaluate FCP's own entitlements.
- **Patcher install + update now strip extended attributes immediately
  before each `codesign` invocation.** The initial post-copy sweep can be
  invalidated by the steps in between it and signing (insert_dylib
  rewriting the Mach-O, PlistBuddy edits to `Info.plist`, BRAW bundle
  copies from quarantined sources), which re-attach
  `com.apple.FinderInfo` or resource forks and trigger codesign's
  "resource fork, Finder information, or similar detritus not allowed"
  rejection. The extra strip runs as the first step of the sign shell
  pipeline in both the fresh-install and update paths, on both the
  Developer ID and ad-hoc fallback attempts.
- **"Launch FCP" now surfaces a clear error when the modded bundle is
  missing.** `canLaunchFCP` only inspects patcher state (not patching,
  not already launching, not running); it does not verify the bundle is
  still on disk. If the user deleted the modded app or the patch never
  completed, `NSWorkspace.openApplication` surfaced this as a raw
  `NSCocoaErrorDomain Code 4` Sentry event with no actionable guidance.
  A `FileManager.fileExists` pre-flight at the top of `launch()` now
  catches this case and writes a clear "run the patch again" message to
  the patcher log instead.
- **Build fails fast on undefined `SpliceKit_` symbols.** The dylib was
  built with `-undefined dynamic_lookup`, so missing implementation files
  were never caught at link time — they only surfaced in production as
  `PC=0x0` crashes inside `safeInstall` blocks at launch. The build
  system now scans `nm -u build/SpliceKit` for any unresolved
  `_SpliceKit_*` symbol and fails the build if one is present. Three
  latent crash sites that would have triggered this were fixed in the
  same pass.

## [3.2.10] — 2026-04-20

### Fixed
- **Crash on first install of the overview bar.** Two call sites were
  hitting the FFAnchoredCollectionImageCreation renderer synchronously
  before the child panel had finished attaching and the active sequence
  had finished becoming current, so the renderer occasionally landed on
  a half-built graph and crashed. Both paths now go through a single
  `scheduleInitialRerender` helper that defers the invalidate + rerender
  via `performSelector:afterDelay:`, so the first paint always lands
  after the run-loop turn where the collection is actually renderable.
- **Smooth Scroll now respects the Continuous Scrolling preference.** The
  gate that decided whether to engage the 120 Hz centered-scroll takeover
  was reading `keepsPlayheadCenteredDuringPlayback` on TLKScrollingTimeline
  — which reads correct by name but is actually a rate-derived computed
  value set only during fast-forward / rewind (and always off at the
  default playback rate of 1.0). Swapped the gate over to the real
  user-facing `scrollDuringPlayback` flag on TLKTimelineView
  (backed by the `FFScrollDuringPlaybackKey` NSUserDefaults key and
  pushed into the view from
  `-[FFAnchoredTimelineModule updateTimelineScrollDuringPlaybackToMatchUserDefaults]`).
  Now:
  - Continuous Scrolling ON → Apple's step-based centering is paused
    and our display-link-driven scroll is authoritative, so the
    timeline content slides continuously under a stationary playhead.
  - Continuous Scrolling OFF → we leave Apple's native edge-tracking
    alone and just draw the smooth 120 Hz playhead line on top, so the
    playhead slides smoothly across the viewport until it reaches the
    side threshold and FCP's autoscroller takes over.

## [3.2.09] — 2026-04-20

### Added
- **Smooth Scroll** — a new master toggle in the Splices menu (on by
  default) that replaces Final Cut's 24/30 Hz playback-centering step
  scroll with a proper 120 Hz display-link-driven path. The clip view
  follows the playhead continuously instead of hopping sideways once per
  source frame; on a ProMotion display the timeline content now actually
  slides smoothly under a stationary playhead line during centered
  playback. Toggle from *Splices → Smooth Scroll*, or via the
  `timelinePerformanceMode` bridge option. Three sub-features are
  individually exposed as bridge options for A/B:
  - `timelinePlayheadOverlay` — draws a cosmetic playhead line at the
    display refresh rate by extrapolating
    `-[TLKTimelineView _setPlayheadTime_NoKVO:animate:]` samples forward
    via `-[TLKTimelineView locationRangeForTime:]`, and pauses
    `TLKScrollingTimeline` during playback so Apple's step-scroll doesn't
    fight our smooth path. Clip view bounds are updated directly via
    `setBoundsOrigin:` + `reflectScrolledClipView:` on every tick, with a
    safety gate that falls back to overlay-only if the clip-view or
    time-to-x mapping can't be resolved. Apple's real playhead layer is
    hidden during playback so only one line is visible.
  - `timelineInteractionSuspend` — observes
    `TLKEventHandlerDid{Start,Stop}TrackingNotification` (marquee-zoom,
    scroll-bar drag, range drag) and swizzles
    `-[TLKTimelineHandler magnifyWithEvent:]` to cover pinch (which runs
    its own inline event loop and never posts tracking notifications).
    While an interaction is active, `setDisableFilmstripLayerUpdates:YES`
    + `setSuspendLayerUpdatesForAnchoredClips:YES` +
    `setMinThumbnailCount:0` are applied so the per-cell
    `FFFilmstripCell` rebuild (which otherwise fails
    `isEquivalentToFilmstripCell:` on every zoom step because
    `timeRange`, `frame.size`, and `audioHeight` all change) goes away;
    one coalesced `_reloadVisibleLayers` runs on tracking end. Prior
    state is saved per-view via an ObjC-boxed associated object (ARC
    frees it when the view deallocs).
  - `tlkOptimizedReload` — swizzles
    `+[TLKUserDefaults optimizedReload]` so the hidden
    `TLKOptimizedReload` flag actually takes effect. Apple's
    `_loadUserDefaults` in current FCP reads `TLKItemLayerContentsOperations`
    and `TLKEnableUpdateFilmstripsForItemComponentFragments` from plist
    but never wires the `optimizedReload` bit to any NSUserDefaults key;
    we override the getter so the optimized ripple-adjustment skip in
    `-[TLKLayoutManager _performHorizontalLayoutForItemsAdded:...]` is
    reachable.

### Fixed
- **MCP bridge no longer gets poisoned by event frames.** The server's
  default for event delivery flipped to opt-in — clients must call
  `events.subscribe` to receive `method:"event"` frames. Previously a
  single-socket JSON-RPC client (like the MCP bridge) could have the
  next tool call consume an unsolicited event as its response and
  permanently desync the socket. The Python bridge client also now
  skips any frame that lacks a matching `id` or that carries a `method`
  field, so stray notifications can't be consumed as responses.
- **Async `command.completed` reports `status:"error"` for normal RPC
  failures**, not only for ObjC exceptions. Clients no longer have to
  peek inside the nested `result` payload to tell whether the command
  succeeded.
- **Per-client socket writes are now atomic AND ordered.** Every
  connected fd has a dedicated serial `dispatch_queue_t`; both RPC
  replies and event broadcasts route through it so bytes can't
  interleave mid-line and events B/C can't overtake event A on the same
  socket. Replaces the earlier mix of `fwrite`/`fflush` on the RPC path
  with raw `write()` on the async path.
- **Timeline overview bar now tears down its notification observers on
  uninstall.** Block-based `addObserverForName:...usingBlock:` returns
  opaque tokens that the previous `removeObserver:bar` call couldn't
  reach; toggling the feature off then back on stacked duplicate
  observers and left hidden rerenders scheduled. Tokens are now
  captured in a single array and released explicitly.
- **`TLKOptimizedReload` toggle no longer sticks permanently off** when
  the first call happens to disable it (the previous `dispatch_once`
  plus early-return ate the one-shot token).

## [3.2.07] — 2026-04-19

### Fixed
- **HEVC MP4s tagged `hev1` now import into Final Cut.** Apple's
  AVFoundation / QuickTime / Final Cut decoder only accepts HEVC when the
  MP4 sample-entry is `hvc1` (parameter sets in extradata); files muxed
  with `hev1` — including most Dolby Vision iTunes rips — played in VLC
  but showed up as unimportable in FCP. The hook extension filter now
  covers `.mp4`/`.m4v`/`.mov` alongside the Matroska family, detects the
  `hev1` tag via AVURLAsset's codec FourCC, and retags the file for
  Final Cut.
- **Zero-duplication fast path for large HEVC retags.** A full
  stream-copy remux of a 19 GB DV rip would have to write out another
  19 GB (and needs the headroom to do it). Instead we use APFS
  `clonefile()` to make an instant COW snapshot, `mmap` the tail 64 MB
  of the clone (where the moov box sits on non-faststart MP4s), find
  the `hev1` sample-entry by its box-size prefix, and overwrite 2 bytes
  in place (`e`→`v`, `v`→`c`). Total extra disk: a single modified
  block (~KB). Total runtime: a few seconds. The original file on disk
  is untouched — only the clone is modified.

## [3.2.06] — 2026-04-19

### Fixed
- **MKV shadow-remux now handles h264, hevc, av1, prores** (and mpeg4 /
  mpeg2video) — the previous pass only covered VP9/VP8, so typical WEB-DL
  releases (h264 + E-AC3 + subrip) failed to import. Audio is handled
  independently: aac/mp3/ac3/eac3/alac/pcm stream-copy, everything else
  transcodes to AAC 192k stereo so the shadow MP4 is guaranteed playable.
- **HEVC Main-10 10-bit MKVs are now decoded in FCP.** Apple's
  AVFoundation/FCP only accepts HEVC with the `hvc1` sample-entry tag;
  ffmpeg defaults to `hev1` from Matroska input, which plays in VLC but
  refuses to open in Final Cut. We force `-tag:v hvc1` on HEVC sources.
- **Subtitle / attachment streams no longer break the remux.** Explicit
  `-map 0:v:0 -map 0:a:0?` replaces `-map 0`, so subrip subtitles (two per
  episode on most WEB releases) and font attachments are dropped instead
  of failing the MP4 mux.
- **B-frame display order survives the CFR timestamp rewrite.** New
  `setts` expression rewrites DTS to a clean `N·frameTicks` grid while
  preserving each packet's source PTS–DTS offset (snapped to whole
  frame-durations). VP9/VP8 behaviour is unchanged (offset term collapses
  to 0); h264/hevc/av1 now keep their B-frame reordering instead of all
  frames collapsing to `pts==dts`.
- **Media Import "Processing files for import…" no longer stalls.** The
  hook short-circuits for any non-`.mkv`/`.webm`/`.mka`/`.mk3d`
  extension (previously it ran ffprobe on every file in the tree — a
  `~/Movies/` with Motion Templates and JDownloader sub-folders meant
  thousands of pointless probes) and uses a deterministic
  `basename.<hash>.mp4` shadow path so re-entering the hook for the same
  source (3–5× per Media Import row) hits the existing shadow instead of
  respawning ffmpeg.

### Changed
- **Menu renamed from "Enhancements" to "Splices"** in Final Cut's menu
  bar. The Debug menu-bar dropdown is no longer installed — the Debug
  prefs pane still rebuilds, just doesn't clutter the menu bar.

## [3.2.05] — 2026-04-18

### Added
- **MKV / WebM imports.** Drop .mkv or .webm files onto Final Cut and SpliceKit
  generates a shadow MP4 remux on the fly. FCP sees a native container; the
  original file stays untouched on disk.
- **Highest Quality toggle for URL imports.** New checkbox in the
  "Import URL to Library" / "Import URL to Timeline" dialog (and a
  `highest_quality` parameter on the MCP `import_url` tool) fetches the highest
  available resolution from YouTube / Vimeo — 1080p, 1440p, or 4K via VP9 / AV1
  — instead of YouTube's 720p progressive-mp4 cap. Leave it off for the fast
  720p path.
- **Share Logs** button in the Patcher status panel — one-click upload of the
  latest Final Cut Pro crash log plus SpliceKit logs to filebin.net, with the
  link copied to the clipboard.

### Fixed
- **URL import FCPXML parse failure** when the downloaded filename contained
  ampersands or other XML-reserved characters (e.g. a YouTube title containing
  "PS5 & PS5 Pro"). `NSURL.absoluteString` leaves `&` literal in file URLs; we
  now XML-escape the `src=` URL before it lands in the generated FCPXML, so
  `FFXMLTranslationTask` accepts it.
- **URL import progress HUD.** Finer-grained updates (~5× more frequent), the
  live percent is embedded in the status text, and the duplicate
  "Downloading YouTube media… 100.0% 72%" readout is gone. Spinner now stays
  vertically centered against the label whether it wraps to one line or two.
- **LiveCam** mask kernel dispatch and shader-coordinate fix resolves
  subject-lift / green-screen edge artifacts on some machines.
- **BRAW** settings inspector locks to a dark appearance to match FCP's other
  inspectors.

### Developer / Setup
- `.mcp.json` now points at the `mcp-setup` venv interpreter, so Claude Desktop
  MCP works without hand-editing Python paths.
- MCP `import_url` tool gained `highest_quality: bool = False` for programmatic
  access to the new quality toggle.

---

## Older releases

For full notes on prior releases, see the
[GitHub Releases page](https://github.com/elliotttate/SpliceKit/releases).
Highlights:

- **v3.2.04** — LiveCam: native webcam booth with subject-lift green screen and
  ProRes 4444 alpha capture.
- **v3.2.03** — URL import workflow for direct media and YouTube VOD URLs
  (Command Palette, Lua, MCP).
- **v3.2.02** — Fixed jerky Effects-browser sidebar scroll on installs with
  many effects.
- **v3.2.01** — Native Blackmagic BRAW color grading (Gamma, Gamut, ISO,
  tone curve, LUT, etc.) with in-process decoder.
- **v3.1.151** — Ship BRAW plugin bundles in the patcher so BRAW works on
  fresh installs.
- **v3.1.150** — Serialize BRAW ReleaseClip through the work queue to fix a
  tear-down crash.
- **v3.1.149** — Native Blackmagic RAW playback in FCP via the BRAW SDK.
