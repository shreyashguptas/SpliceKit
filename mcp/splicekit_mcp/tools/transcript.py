"""Tools: transcript-based editing."""

import json
import os
import time

from ..registry import DESTRUCTIVE, LOCAL, LOCAL_IDEMPOTENT, READ, splicekit_tool
from ..bridge import _call_or_error, _err, bridge


# ============================================================
# Transcript-Based Editing
# ============================================================
# Text-based editing: transcribe clips, then edit the video by
# editing the text. Delete words to remove video segments,
# drag words to reorder clips.

@splicekit_tool("open_transcript", LOCAL)
def open_transcript(file_url: str = "", force_retranscribe: bool = False,
                    primary_storyline_only: bool = None, show: bool = False,
                    alignment: str = None, verbatim: bool = None,
                    wait: bool = False, timeout_seconds: float = 600) -> str:
    """Transcribe the timeline (or a file) for text-based editing.

    The Transcript Editor itself stays closed, so the user's edit is never interrupted:
    the user opens it from its toolbar button, where it docks inside Final Cut Pro's main
    window beside the Viewer. Pass show=True only when the user asks to see it.

    If no file_url is provided, transcribes all clips on the current timeline.
    If file_url is provided, transcribes that specific audio/video file.

    By default, if a persisted transcript exists it will be restored without
    re-running analysis. Set force_retranscribe=True to discard the cache
    and run a fresh transcription (a run still in progress is stopped).

    Args:
        file_url: a media file to transcribe instead of the timeline: a plain path
            ("/Users/me/a b.wav"), "~/..." or a file:// URL ("file:///Users/me/a%20b.wav").
            A file that does not exist is refused at once. File mode needs no project open.
        force_retranscribe: discard the cached transcript and transcribe again.
        primary_storyline_only: timeline mode: True transcribes only the primary storyline
            (connected clips such as B-roll and music are left out), False includes them.
            Omit to keep the current setting (default: include). Clips turned down to
            -60 dB or lower (muted, e.g. -96 dB) are always left out.
        show: also open the Transcript Editor in FCP's main window (default False).
        alignment: "refine" (the default) moves every word's start and end onto where the
            speech starts and stops in the audio after the engine runs (no speech model;
            the engines' own times were measured up to 0.3 s off, so cuts clipped words),
            with a 20 ms guard so a cut never clips a consonant. It also finds voice with
            no words (a restart or word the engine dropped), which get_transcript lists
            as warnings. "none" keeps the engine's times. Omit to keep the current
            setting; asking for one the transcript was not made with transcribes again.
        verbatim: word for word: Whisper is prompted to keep "um", "uh", restarts and
            repeats ("you can… as soon as you put") instead of tidying them into a clean
            sentence (a second, prompted pass: about twice as long), and Parakeet keeps
            its raw tokens. Whisper and Parakeet only. Omit to
            keep the current setting (default False); a change transcribes again.
        wait: return only when the transcript is ready (or failed), with its status, word
            count and any skipped clips, instead of returning at once. Default False.
        timeout_seconds: with wait, the longest to wait (default 600, at most 3600). When
            the time runs out the answer says the run is still going and gives its
            progress; open_transcript(wait=True) again keeps waiting (it does not restart
            a run in progress).

    Clips that cannot be transcribed (no audio track, e.g. a screen recording; media on
    an unmounted volume; a file the transcriber cannot decode) are skipped and listed by
    get_transcript() with the reason, instead of failing the whole run.

    The Transcript Editor allows text-based editing:
    - Clicking a word jumps the playhead to that time
    - Deleting words removes those segments from the timeline
    - Dragging words reorders clips on the timeline

    Without wait, transcription is async: get_transcript() gives progress and results.
    """
    params = {}
    if file_url:
        params["fileURL"] = file_url
    if force_retranscribe:
        params["forceRetranscribe"] = True
    if primary_storyline_only is not None:
        params["primaryStorylineOnly"] = bool(primary_storyline_only)
    if show:
        params["show"] = True
    if alignment is not None and str(alignment).strip():
        mode = str(alignment).strip().lower()
        if mode not in ("refine", "none"):
            return f'Error: alignment must be "refine" or "none", not {alignment!r}'
        params["alignment"] = mode
    if verbatim is not None:
        params["verbatim"] = bool(verbatim)
    if not wait:
        return _call_or_error("transcript.open", **params)
    r = bridge.call("transcript.open", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _wait_for_transcript(r, timeout_seconds)


# How long a run may stay "idle" after open_transcript before the wait gives up on it:
# the panel moves to "transcribing" as soon as the run starts.
_TRANSCRIPT_IDLE_GRACE = 10.0


def _wait_for_transcript(opened: dict, timeout_seconds: float) -> str:
    """Poll transcript.getState until the run is ready or failed, or the time is up."""
    timeout = max(1.0, min(3600.0, float(timeout_seconds or 600)))
    started = time.monotonic()
    # The bridge's "Use transcript.getState to check progress." is what this wait does.
    message = (opened.get("message") or "Transcript opened.").replace(
        " Use transcript.getState to check progress.", "")
    interval = 0.5
    while True:
        state = bridge.call("transcript.getState", wordsOnly=True, limit=1, offset=0,
                            includeSilences=False, includeText=False)
        if _err(state):
            return f"{message}\nError while waiting: {state.get('error', state)}"
        status = state.get("status")
        waited = time.monotonic() - started
        if status in ("ready", "error"):
            lines = [message, f"Waited {waited:.1f}s."] + _transcript_header_lines(state)
            detail = state.get("errorMessage") or state.get("error")
            if status == "error":
                lines.append(f"Error: {detail or 'transcription failed; the bridge gave no reason.'}")
            else:
                lines.append("Read the words with get_transcript() (paged), or "
                             "get_transcript(path=...) to write them all to a file.")
            return "\n".join(lines)
        if status == "idle" and waited >= _TRANSCRIPT_IDLE_GRACE:
            return "\n".join([message, f"No transcription is running after {waited:.0f}s "
                               "(status idle): nothing was transcribed. Is a project open, "
                               "with clips that have audio?"] + _transcript_header_lines(state))
        if waited >= timeout:
            return "\n".join([message, f"Still {status or 'transcribing'} after {waited:.0f}s "
                               "(the wait ran out; the run goes on). "
                               "open_transcript(wait=True) waits again; get_transcript() "
                               "shows progress."] + _transcript_header_lines(state))
        time.sleep(min(interval, max(0.05, timeout - waited)))
        interval = min(interval * 1.5, 3.0)


def _alignment_lines(r: dict) -> list:
    """Word-edge refinement, verbatim mode and the voice-with-no-words warnings."""
    lines = []
    a = r.get("alignment") if isinstance(r.get("alignment"), dict) else None
    if a:
        mode = a.get("mode", "refine")
        if mode == "refine" and a.get("applied"):
            detail = f"{a.get('wordsAligned', 0)} words checked, {a.get('wordsMoved', 0)} moved"
            if a.get("medianAdjustedMs") is not None:
                detail += f", median move {a['medianAdjustedMs']} ms, largest {a.get('maxAdjustedMs', 0)} ms"
            lines.append(f"Alignment: refine (word edges moved onto the speech in the audio; {detail})")
        elif mode == "refine":
            lines.append("Alignment: refine (not applied)")
        else:
            lines.append("Alignment: none (the engine's word times)")
        if a.get("note"):
            lines.append(f"Alignment note: {a['note']}")
        if a.get("verbatimNote"):
            lines.append(f"Verbatim note: {a['verbatimNote']}")
    if r.get("verbatim"):
        lines.append("Verbatim: on (restarts, repeats and fillers kept)")
    spans = r.get("speechWithoutWords") or []
    if spans:
        lines.append(f"Speech without words ({len(spans)}; check these before cutting nearby):")
        for s_ in spans[:40]:
            lines.append("  Warning: " + (s_.get("warning") or
                         f"voice with no words at {float(s_.get('startTime') or 0):.1f}–"
                         f"{float(s_.get('endTime') or 0):.1f} s — a restart or word may be missing"))
        if len(spans) > 40:
            lines.append(f"  ... and {len(spans) - 40} more")
    return lines


def _transcript_header_lines(r: dict) -> list:
    """Status lines shared by every form of get_transcript."""
    lines = [f"Status: {r.get('status', 'unknown')}"]
    src = r.get("source") if isinstance(r.get("source"), dict) else {}
    if src.get("mode") == "file":
        lines.append(f"Source: file {src.get('path', '?')}")
    elif src:
        lines.append("Source: timeline" + (" (primary storyline only)" if src.get("primaryStorylineOnly") else ""))
    engine = r.get("engine")
    if engine:
        model = r.get("whisperModel") or r.get("parakeetModel")
        lines.append(f"Engine: {engine}" + (f" {model}" if model else ""))
    if r.get("engineNotice"):
        lines.append(f"Engine fallback: {r['engineNotice']}")
    lines.extend(_alignment_lines(r))
    lines.append(f"Words: {r.get('wordCount', 0)}")
    if r.get("wordsNotOnTimeline"):
        lines.append(f"Transcribed words not on the timeline now (cut, or their clip removed; "
                     f"back if their media is, e.g. after an undo): {r['wordsNotOnTimeline']}")
    lines.append(f"Silences: {r.get('silenceCount', 0)}")
    lines.append(f"Silence threshold: {r.get('silenceThreshold', 0.3):.1f}s")
    if r.get("frameRate") is None and r.get("frameRateNote"):
        lines.append(f"Frame rate: {r['frameRateNote']}")

    if r.get('gapBuckets'):
        gb = r['gapBuckets']
        buckets = ' | '.join(f">={k}: {gb[k]}" for k in sorted(gb.keys()))
        lines.append(f"Gap histogram: {buckets}")

    if r.get('progress'):
        p = r['progress']
        line = f"Progress: {p.get('completed', 0)}/{p.get('total', 0)} files"
        if p.get("fraction") is not None:
            line += f", {float(p.get('fraction') or 0) * 100:.0f}%"
        if p.get("message"):
            line += f" — {p['message']}"
        if p.get("elapsedSeconds") is not None:
            line += f" ({p['elapsedSeconds']}s elapsed)"
        lines.append(line)

    skipped = r.get("skippedClips") or []
    if skipped:
        lines.append(f"Skipped clips ({len(skipped)}; not in the transcript):")
        for c in skipped[:40]:
            where = f"{float(c.get('timelineStart') or 0):.2f}s"
            lane = "connected" if c.get("connected") else "primary"
            name = c.get("name") or os.path.basename(str(c.get("file") or "")) or "?"
            lines.append(f"  {where} [{lane}] {name}: {c.get('reason', '?')}")
        if len(skipped) > 40:
            lines.append(f"  ... and {len(skipped) - 40} more")
    return lines


@splicekit_tool("get_transcript", READ)
def get_transcript(start_seconds: float = None, end_seconds: float = None,
                   offset: int = 0, limit: int = 1000, fields: str = "",
                   words_only: bool = False, include_silences: bool = True,
                   include_text: bool = False, format: str = "text", path: str = "") -> str:
    """Get the transcript: status, words with timestamps and speakers, and silences.

    A long timeline's full state is hundreds of thousands of characters, more than an
    MCP answer can carry, so this returns one page of words at a time, or, with path,
    writes every word to a file and answers with a short summary.

    Args:
        start_seconds / end_seconds: only words and silences overlapping this timeline
            window (seconds). Omit both for the whole transcript.
        offset: skip this many words of the (windowed) list; the answer ends with the
            offset of the next page while there are more.
        limit: at most this many words (default 1000; 0 = no limit).
        fields: comma-separated word keys to return, e.g. "text,startTime,endTime"
            (index,text,startTime,endTime,duration,confidence,speaker). Default all.
        words_only: words and counts only (no silences, gap histogram or panel text).
        include_silences: list the pauses in the window (default True).
        include_text: also return the panel's rendered text (segment headers, silence
            markers) in full, for the whole transcript. Default False.
        format: "text" (default, one line per word) or "json" (the bridge's answer as
            compact JSON, for parsing).
        path: write the whole transcript (every word in the window, all pages; offset and
            limit are ignored) to this file instead of answering with it: a plain path or
            "~/...", folders created as needed. A path ending in .json is written as JSON
            whatever format says. The answer is the status lines, the counts and the path.

    Status: idle / transcribing / ready / error. While transcribing, the progress line
    gives files done, percent, the transcriber's current step and the elapsed time, and
    any words listed are the previous run's: they are about to be replaced, so
    delete_transcript_words / move_transcript_words / delete_transcript_silences refuse
    until the status is ready.
    "Skipped clips" lists what the last run left out and why (no audio track, muted,
    unreadable). Raw RPC: transcript.getState with wordsOnly, fields, startSeconds,
    endSeconds, offset, limit, includeSilences, includeText, includeGapBuckets.
    """
    if path:
        offset, limit = 0, 0
        if str(path).lower().endswith(".json"):
            format = "json"
    params = {"offset": max(0, int(offset or 0))}
    if limit and int(limit) > 0:
        params["limit"] = int(limit)
    if start_seconds is not None:
        params["startSeconds"] = float(start_seconds)
    if end_seconds is not None:
        params["endSeconds"] = float(end_seconds)
    field_list = [f.strip() for f in str(fields or "").split(",") if f.strip()]
    if field_list:
        params["fields"] = field_list
    if words_only:
        params["wordsOnly"] = True
    params["includeSilences"] = bool(include_silences) and not words_only
    params["includeText"] = bool(include_text) and not words_only
    r = bridge.call("transcript.getState", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    if str(format).lower() == "json":
        if path:
            return _write_transcript_file(path, json.dumps(r, indent=1, ensure_ascii=False), r)
        return json.dumps(r, separators=(",", ":"), ensure_ascii=False)

    lines = _transcript_header_lines(r)
    # Say up front when this is not the whole list: get_transcript() used to return
    # every word, and a caller that stops reading after the header must not take a
    # first page for the full transcript.
    page = r.get('words') or []
    if r.get("nextOffset") is not None and page:
        first = r.get("wordsOffset", 0)
        lines.insert(2, f"PARTIAL: this answer lists words {first}–{first + len(page) - 1} of "
                        f"{r.get('wordsMatched', r.get('wordCount', '?'))}; next page: "
                        f"get_transcript(offset={r['nextOffset']}), or limit=0 for all")

    if r.get('text'):
        lines.append(f"\nTranscript:\n{r['text']}")

    if r.get('silences'):
        lines.append(f"\nSilences ({len(r['silences'])} pauses"
                     + (" in the window" if (start_seconds is not None or end_seconds is not None) else "") + "):")
        for s_ in r['silences']:
            lines.append(f"  {s_.get('startTimecode', '?')} - {s_.get('endTimecode', '?')} "
                         f"({s_['duration']:.1f}s) after word [{s_.get('afterWordIndex', '?')}]")

    words = r.get('words') or []
    if words:
        matched = r.get("wordsMatched", len(words))
        first = r.get("wordsOffset", 0)
        lines.append(f"\nWord list ({len(words)} words, {first}–{first + len(words) - 1} of {matched}"
                     + (" in the window" if (start_seconds is not None or end_seconds is not None) else "") + "):")
        for w in words:
            if field_list:
                lines.append("  " + " ".join(
                    f"{k}={w[k]!r}" if isinstance(w.get(k), str)
                    else f"{k}={w[k]:.3f}" if isinstance(w.get(k), float)
                    else f"{k}={w.get(k)}" for k in field_list if k in w))
                continue
            conf = (w.get('confidence') or 0) * 100
            speaker = w.get('speaker', 'Unknown')
            lines.append(f"  [{w['index']:3d}] {w['startTime']:7.2f}s - {w['endTime']:7.2f}s "
                         f"({conf:3.0f}%) [{speaker}] \"{w['text']}\"")
        if r.get("nextOffset") is not None:
            lines.append(f"\nMore words: get_transcript(offset={r['nextOffset']}"
                         + (f", start_seconds={start_seconds}" if start_seconds is not None else "")
                         + (f", end_seconds={end_seconds}" if end_seconds is not None else "")
                         + (f", limit={limit}" if limit else "") + ")")

    # The bridge reports the failure reason in `errorMessage` (see
    # SpliceKitTranscriptPanel getState). Reading only `error` meant every failed
    # transcription came back as a bare "Status: error" with no explanation,
    # which is indistinguishable from the feature being broken.
    detail = r.get('errorMessage') or r.get('error')
    if detail:
        lines.append(f"\nError: {detail}")
    elif r.get('status') == 'error':
        lines.append("\nError: transcription failed, but the bridge reported no reason. "
                     "Check the SpliceKit log panel in Final Cut Pro for [Transcript] lines.")

    if path:
        return _write_transcript_file(path, "\n".join(lines) + "\n", r)
    return "\n".join(lines)


def _write_transcript_file(path: str, content: str, r: dict) -> str:
    """Write a whole transcript to path; answer with the status lines and where it went."""
    target = os.path.abspath(os.path.expanduser(str(path)))
    if os.path.isdir(target):
        return f"Error: {target} is a folder; give a file path, e.g. {os.path.join(target, 'transcript.json')}"
    try:
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with open(target, "w", encoding="utf-8") as fh:
            fh.write(content)
    except OSError as exc:
        return f"Error: could not write {target}: {exc}"
    words = r.get("words") or []
    lines = _transcript_header_lines(r)
    lines.append(f"Wrote {len(words)} words and {len(r.get('silences') or [])} silences "
                 f"({len(content.encode('utf-8'))} bytes) to {target}")
    detail = r.get("errorMessage") or r.get("error")
    if detail:
        lines.append(f"Error: {detail}")
    return "\n".join(lines)


@splicekit_tool("delete_transcript_words", DESTRUCTIVE)
def delete_transcript_words(start_index: int, count: int, pad_ms: float = 0,
                            snap: str = "none") -> str:
    """Delete words from the transcript, which removes the corresponding video segments.

    This performs a ripple delete on the timeline:
    1. Blades at the start time of the first word
    2. Blades at the end time of the last word
    3. Selects and deletes the segment between the blades

    Args:
        start_index: Index of the first word to delete (from get_transcript word list)
        count: Number of consecutive words to delete
        pad_ms: keep at least this much audio (milliseconds) after the word before and
            before the word after: the cut moves inward when they are closer, so a word
            time that is slightly off never clips a neighbour. 0 (default) cuts exactly at
            the words' edges, as before. 30-60 is a good margin.
        snap: "silence" moves each cut to the quietest point within ±pad_ms of its edge
            (±150 ms when pad_ms is 0): the middle of the pause between the words, from the
            word times and the detected silences, never into a kept word. "none" (default)
            leaves the edges where the words are. The answer's "cut" gives the times used.

    The timeline gap closes automatically (ripple delete).
    Use timeline_action("undo") to reverse. The transcript then lists the words where the
    timeline plays them. When the timeline changed after the transcript was last read (an
    undo, an edit in Final Cut Pro), the edit is refused with nothing cut: read
    get_transcript() again and use the new word numbers.
    """
    params = {"startIndex": start_index, "count": count}
    if pad_ms:
        if float(pad_ms) < 0:
            return "Error: pad_ms must be 0 or more"
        params["padMs"] = float(pad_ms)
    snap_mode = str(snap or "none").strip().lower()
    if snap_mode not in ("none", "silence"):
        return f'Error: snap must be "silence" or "none", not {snap!r}'
    if snap_mode != "none":
        params["snap"] = snap_mode
    return _call_or_error("transcript.deleteWords", **params)


@splicekit_tool("move_transcript_words", DESTRUCTIVE)
def move_transcript_words(start_index: int, count: int, dest_index: int) -> str:
    """Move words in the transcript to a new position, which reorders clips on the timeline.

    This performs a cut-and-paste on the timeline:
    1. Blades at source start/end to isolate the segment
    2. Cuts the segment
    3. Moves playhead to the destination position
    4. Pastes the segment

    Args:
        start_index: Index of the first word to move
        count: Number of consecutive words to move
        dest_index: Target position in the word list (the words will be inserted before this index)

    Use timeline_action("undo") to reverse. The transcript then lists the words where the
    timeline plays them. When the timeline changed after the transcript was last read (an
    undo, an edit in Final Cut Pro), the edit is refused with nothing cut: read
    get_transcript() again and use the new word numbers.
    """
    return _call_or_error("transcript.moveWords", startIndex=start_index, count=count,
                          destIndex=dest_index)


@splicekit_tool("close_transcript", LOCAL_IDEMPOTENT, title="Close Transcript Panel")
def close_transcript() -> str:
    """Close the transcript panel."""
    r = bridge.call("transcript.close")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return "Transcript panel closed."


@splicekit_tool("search_transcript", READ)
def search_transcript(query: str) -> str:
    """Search the transcript for text or special keywords.

    Args:
        query: Search text to find in the transcript.
               Special keywords: "pauses" or "silences" to find all detected pauses.

    Returns matching words or silences with timestamps.
    Also updates the UI to highlight matches.
    """
    r = bridge.call("transcript.search", query=query)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    lines = [f"Query: {r.get('query', query)}"]
    lines.append(f"Results: {r.get('resultCount', 0)}")

    results = r.get("results", [])
    for res in results:
        if res.get("type") == "silence":
            lines.append(f"  [Pause] {res['startTime']:.2f}s - {res['endTime']:.2f}s ({res['duration']:.1f}s)")
        else:
            lines.append(f"  [{res.get('index', '?'):3d}] {res['startTime']:.2f}s - {res['endTime']:.2f}s "
                         f"({res.get('confidence', 0)*100:.0f}%) \"{res.get('text', '')}\"")

    return "\n".join(lines)


@splicekit_tool("delete_transcript_silences", DESTRUCTIVE)
def delete_transcript_silences(min_duration: float = 0.0) -> str:
    """Delete all detected silences/pauses from the timeline.

    This performs batch ripple-deletes on all silence gaps, removing dead air
    from the video. Silences are deleted from end to start to maintain accuracy.

    Args:
        min_duration: Minimum silence duration in seconds to delete. Default 0 = all silences.
                      Use 0.5 to only delete pauses longer than half a second, etc.

    Use timeline_action("undo") repeatedly to reverse.
    """
    r = bridge.call("transcript.deleteSilences", minDuration=min_duration)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    lines = [f"Status: {r.get('status', 'unknown')}"]
    lines.append(f"Deleted: {r.get('deletedCount', 0)}/{r.get('totalSilences', 0)} silences")
    if r.get("lastError"):
        lines.append(f"Last error: {r['lastError']}")

    return "\n".join(lines)


@splicekit_tool("set_transcript_speaker", LOCAL)
def set_transcript_speaker(start_index: int, count: int, speaker: str) -> str:
    """Assign a speaker name to a range of words in the transcript.

    Args:
        start_index: Index of the first word to label
        count: Number of consecutive words to label
        speaker: Speaker name (e.g., "Host", "Guest", "Speaker 1")

    This updates the speaker labels in the transcript display.
    """
    return _call_or_error("transcript.setSpeaker", speaker=speaker, startIndex=start_index,
                          count=count)


@splicekit_tool("set_silence_threshold", LOCAL_IDEMPOTENT)
def set_silence_threshold(threshold: float) -> str:
    """Set the minimum gap duration (seconds) to detect as a silence/pause.

    Args:
        threshold: Duration in seconds. Default is 0.3 (300ms).
                   Lower values detect shorter pauses, higher values only long ones.

    Takes effect immediately — silences are recomputed from existing word
    timings without re-transcription. Returns the updated silence count.
    """
    return _call_or_error("transcript.setSilenceThreshold", threshold=threshold)
