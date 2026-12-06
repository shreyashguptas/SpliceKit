"""Tools: check the edit for mistakes from the timeline data, read a rendered frame as scopes,
and review a range of the edit (what it shows, says and sounds like)."""

import bisect
import json
import math
import os
import re
import shutil
import uuid

from ..images import _png_decode
from ..registry import READ, splicekit_tool
from ..bridge import BridgeConnection, _err, bridge
from .timeline_reads import _time_seconds


# ============================================================
# Shared helpers
# ============================================================

def _timecode(seconds, fps):
    """Non-drop-frame timecode counted from the timeline's start (HH:MM:SS:FF), or "" when
    the frame rate is unknown. A 23.976 / 29.97 timeline counts 24 / 30 frames a second,
    as non-drop-frame timecode does."""
    if not isinstance(seconds, (int, float)) or not isinstance(fps, (int, float)) or fps <= 0:
        return ""
    base = max(1, int(round(fps)))
    frame = int(max(0.0, seconds) * fps + 1e-6)     # the frame that contains the time
    ff = frame % base
    total = frame // base
    return f"{total // 3600:02d}:{(total // 60) % 60:02d}:{total % 60:02d}:{ff:02d}"


def _cls(item):
    return str(item.get("class", "")) if isinstance(item, dict) else ""


def _is_transition(item):
    return bool(item.get("isTransition")) or "Transition" in _cls(item)


def _is_gap(item):
    return bool(item.get("isGap")) or "Gap" in _cls(item)


def _item_range(item):
    """(start, end) timeline seconds of a getDetailedState item, or (None, None)."""
    start = _time_seconds(item, "startTime")
    end = _time_seconds(item, "endTime")
    if start is not None and end is None:
        dur = _time_seconds(item, "duration")
        end = start + dur if dur is not None else None
    return start, end


def _spine_ranges(items):
    """The spine items with their timeline range. getDetailedState reports startTime /
    endTime (effectiveRangeOfObject:); when it could not, the range is the running sum of
    the clip durations (transitions overlap their clips and add no time)."""
    out = []
    cursor = 0.0
    for item in items:
        if not isinstance(item, dict):
            continue
        start, end = _item_range(item)
        if start is None or end is None:
            dur = _time_seconds(item, "duration") or 0.0
            if _is_transition(item):
                start, end = cursor - dur / 2.0, cursor + dur / 2.0
            else:
                start, end = cursor, cursor + dur
        if not _is_transition(item):
            cursor = end
        out.append((item, start, end))
    return out


def _label(item):
    name = str(item.get("name") or "").strip() if isinstance(item, dict) else ""
    handle = item.get("handle", "?") if isinstance(item, dict) else "?"
    return f"'{name}' ({handle})" if name else f"({handle})"


def _merge_intervals(intervals):
    merged = []
    for s, e in sorted(intervals):
        if merged and s <= merged[-1][1] + 1e-6:
            merged[-1][1] = max(merged[-1][1], e)
        else:
            merged.append([s, e])
    return merged


def _covered(merged, start, end, eps=1e-3):
    return any(s <= start + eps and e >= end - eps for s, e in merged)


# ============================================================
# check_timeline
# ============================================================

_SEVERITY_ORDER = {"error": 0, "warning": 1, "info": 2}
_KIND_ORDER = ["missing_media", "flash_frame", "gap", "disabled_clip", "clipped_word", "hard_audio_cut"]
_WORD_TOLERANCE = 0.02      # a cut within 20 ms of a word edge is on the edge
_CLAMP_EPSILON = 0.0015     # the transcript cuts a word at a clip edge exactly (to the ms)


def _finding(kind, severity, start, end, message, fix, fps, handles=(), names=()):
    f = {"kind": kind, "severity": severity, "seconds": round(start, 3),
         "message": message, "fix": fix}
    if end is not None and end > start + 1e-9:
        f["endSeconds"] = round(end, 3)
    tc = _timecode(start, fps)
    if tc:
        f["timecode"] = tc
    if handles:
        f["handles"] = [h for h in handles if h]
    if names:
        f["names"] = [n for n in names if n is not None]
    return f


def _word_rate(neighbours):
    """Timeline seconds per source second from two words of the same clip (1 when unknown):
    a retimed clip places its words at its rate."""
    if len(neighbours) >= 2:
        a, b = neighbours[0], neighbours[1]
        ds = b["sourceMediaTime"] - a["sourceMediaTime"]
        if ds > 1e-3:
            rate = (b["startTime"] - a["startTime"]) / ds
            if 0.05 <= rate <= 20.0:
                return rate
    return 1.0


def _check_words(words, cuts, connected_audio, primary_only, fps, media_paths=None):
    """Clipped words at primary-storyline cuts, from the transcript's placed words.

    media_paths (handle -> source file, from the missing-media check) leaves out words
    from other media: a word of a connected voice-over is not cut by a cut between two
    clips of picture."""
    findings = []
    media_paths = media_paths or {}
    usable = [w for w in words if isinstance(w, dict)
              and isinstance(w.get("startTime"), (int, float)) and isinstance(w.get("endTime"), (int, float))]
    usable.sort(key=lambda w: w["startTime"])
    starts = [w["startTime"] for w in usable]
    longest = max((w["endTime"] - w["startTime"] for w in usable), default=0.0)
    for cut in cuts:
        t = cut["t"]
        left, right = cut["left"], cut["right"]
        lo_index = bisect.bisect_left(starts, t - longest - 0.001)
        hi_index = bisect.bisect_right(starts, t + _CLAMP_EPSILON)
        # The files the clips at this cut play (a gap plays none).
        cut_media = {p for p in (media_paths.get(left.get("handle")), media_paths.get(right.get("handle"))) if p}
        for wi in range(lo_index, hi_index):
            w = usable[wi]
            if media_paths and w.get("sourceMediaPath") and w["sourceMediaPath"] not in cut_media:
                continue    # another clip's word (a connected voice-over, say)
            text = str(w.get("text", "")).strip() or "?"
            # (1) The cut falls inside the word. The transcript only places a word across a
            # cut when the clip after it plays on the same media (nothing was removed).
            if w["startTime"] + _WORD_TOLERANCE < t < w["endTime"] - _WORD_TOLERANCE:
                same = left.get("name") and (left.get("name") or "") == (right.get("name") or "")
                over = [c for c in connected_audio if c[1] < t < c[2]]
                if same:
                    severity, why = "info", ("the same clip continues after the cut (a through edit?), so "
                                             "nothing of the word may be lost")
                elif over and not primary_only:
                    severity, why = "info", (f"the word may belong to connected clip {_label(over[0][0])}, "
                                             "which plays across the cut")
                else:
                    severity, why = "warning", "the word is split between two clips"
                findings.append(_finding(
                    "clipped_word", severity, t, None,
                    f"cut at {t:.3f}s falls inside the word \"{text}\" ({w['startTime']:.3f}–{w['endTime']:.3f}s, "
                    f"word {w.get('index', '?')}) between {_label(left)} and {_label(right)}: {why}",
                    f"put the cut on a word edge: trim_clip(\"{left.get('handle', '?')}\", edge=\"end\", "
                    f"to_seconds={w['startTime']:.3f}) ends the first clip before the word and "
                    f"trim_clip(\"{right.get('handle', '?')}\", edge=\"start\", delta_seconds={w['endTime'] - t:.3f}) "
                    f"starts the second after it (ripple trims; dry_run=True first); "
                    f"get_transcript(start_seconds={max(0.0, t - 2):.1f}, end_seconds={t + 2:.1f}) shows the "
                    f"words around it",
                    fps, (left.get("handle"), right.get("handle")), (left.get("name"), right.get("name"))))
                continue
            # (2) The word starts exactly on the cut: the transcript moved its start to the
            # clip's first frame because the cut removed its beginning. Its neighbours in the
            # same media say where it would start.
            if abs(w["startTime"] - t) > _CLAMP_EPSILON or not isinstance(w.get("sourceMediaTime"), (int, float)):
                continue
            path = w.get("sourceMediaPath")
            later = []
            for n in usable[wi + 1:]:
                if n["startTime"] >= cut["rightEnd"] or len(later) == 2:
                    break
                if (isinstance(n.get("sourceMediaTime"), (int, float)) and n["sourceMediaTime"] > w["sourceMediaTime"]
                        and (path is None or n.get("sourceMediaPath") == path)):
                    later.append(n)
            if not later:
                continue
            rate = _word_rate(later)
            expected = later[0]["startTime"] - (later[0]["sourceMediaTime"] - w["sourceMediaTime"]) * rate
            lost = t - expected
            if lost > _WORD_TOLERANCE:
                findings.append(_finding(
                    "clipped_word", "warning", t, None,
                    f"the cut at {t:.3f}s cuts off the start of \"{text}\" (word {w.get('index', '?')}): about "
                    f"{lost * 1000:.0f} ms of it is before the start of {_label(right)}",
                    f"trim_clip(\"{right.get('handle', '?')}\", edge=\"start\", delta_seconds={-lost - 0.02:.3f}) "
                    f"brings the word's start back (dry_run=True first)",
                    fps, (left.get("handle"), right.get("handle")), (left.get("name"), right.get("name"))))
    return findings


def _render_check(r):
    lines = [r["header"]]
    for note in r.get("notes", []):
        lines.append(f"NOTE: {note}")
    findings = r["findings"]
    counts = r["counts"]
    if not findings:
        lines.append("No problems found.")
        return "\n".join(lines)
    serious = sum(1 for f in findings if f["severity"] != "info")
    if not serious:
        lines.append(f"No problems found (no errors or warnings); {len(findings)} note(s) below.")
    lines.append("Summary:")
    for kind in _KIND_ORDER:
        c = counts.get(kind)
        if not c:
            continue
        parts = [f"{c[s]} {s}{'s' if c[s] != 1 and s != 'info' else ''}" for s in ("error", "warning", "info") if c.get(s)]
        lines.append(f"  {kind}: {sum(c.values())} ({', '.join(parts)})")
    lines.append("Findings (by time):")
    shown = findings[:r["maxFindings"]]
    for f in shown:
        when = f"{f['seconds']:.3f}s"
        if f.get("timecode"):
            when += f" {f['timecode']}"
        lines.append(f"  [{f['severity']}] {when}  {f['kind']}: {f['message']}")
        lines.append(f"      fix: {f['fix']}")
    if len(findings) > len(shown):
        lines.append(f"  ... {len(findings) - len(shown)} more (format=\"json\" lists them all)")
    return "\n".join(lines)


@splicekit_tool("check_timeline", READ)
def check_timeline(start_seconds: float | None = None, end_seconds: float | None = None,
                   min_clip_frames: int = 3, check_words: bool = True, check_audio: bool = True,
                   check_media: bool = True, max_findings: int = 100, format: str = "text") -> str:
    """Find editing mistakes in the open project from the timeline data itself (no rendering,
    nothing changes): run it after each editing pass, before reporting the edit as done.

    It reads the timeline once (timeline.getDetailedState), the SpliceKit transcript once
    (when one is ready) and, with check_media, the source media file of each media clip
    (timeline.getClipInfo without a frame, at most 150 clips). It reports:
      - flash_frame: a clip or gap clip shorter than min_clip_frames frames (at the project's
        frame rate). On the primary storyline an error, a connected clip a warning.
      - gap: a gap clip in the primary storyline, with its length; at the very start or end of
        the timeline it says so. A gap fully covered by connected video (B-roll, a title) is
        only an info note.
      - disabled_clip: a clip turned off with Clip > Disable (FCP's enabled flag).
      - missing_media: a clip whose source media file is not on disk (FCP shows Missing File).
      - clipped_word (check_words, needs a ready transcript: open_transcript()): a cut on the
        primary storyline that falls inside a word (word start < cut < word end, 20 ms
        tolerance), and a word whose start the cut removed (the transcript places such a word
        from the clip's first frame; its neighbours in the same media show how much was lost).
        A word whose END a cut removed is cut at the edge by the transcript and cannot be told
        from one that ends there: listen, or get_audio_levels on the outgoing clip.
      - hard_audio_cut (check_audio, info): a straight cut between two primary-storyline clips
        that both carry audio, with no transition: a possible click. get_audio_levels(handle)
        measures the jump.
    Each finding has kind, severity (error / warning / info), timeline seconds and timecode
    (non-drop-frame, counted from the timeline's start), the clips (handles and names) and a
    fix naming the SpliceKit tool to use.

    Args:
        start_seconds / end_seconds: only report findings overlapping this timeline range.
        min_clip_frames: a clip shorter than this many frames is a flash frame (default 3).
        check_words: check the transcript's words against the cuts (default True).
        check_audio: report straight cuts between clips with audio (default True).
        check_media: check each media clip's source file on disk (default True).
        max_findings: how many findings the text lists (the summary counts all).
        format: "text" (default) or "json" (every finding, plus the counts).
    """
    fmt = str(format or "text").lower()
    min_frames = max(1, int(min_clip_frames or 1))
    lo = float(start_seconds) if start_seconds is not None else None
    hi = float(end_seconds) if end_seconds is not None else None
    if lo is not None and hi is not None and hi < lo:
        return "Error: end_seconds must not be before start_seconds"

    state = bridge.call("timeline.getDetailedState", limit=100000, include_connected=True,
                        include_markers=False, connected_limit=5000)
    if _err(state):
        return f"Error: {state.get('error', state)}"

    fps = state.get("frameRate")
    if not isinstance(fps, (int, float)) or fps <= 0:
        fd = _time_seconds(state, "frameDuration")
        fps = (1.0 / fd) if fd else None
    notes = []
    if not fps:
        fps = 24.0
        notes.append("the project's frame rate was not reported; frames are counted at 24 fps")
    duration = _time_seconds(state, "duration")

    def in_window(start, end):
        end = start if end is None else end
        if lo is not None and end < lo - 1e-6:
            return False
        if hi is not None and start > hi + 1e-6:
            return False
        return True

    findings = []
    spine = _spine_ranges(state.get("items") or [])
    if state.get("itemCount", len(spine)) > len(spine):
        notes.append(f"only {len(spine)} of {state.get('itemCount')} primary-storyline items were read")
    connected = [c for c in (state.get("connectedItems") or []) if isinstance(c, dict)]
    if state.get("connectedTruncated"):
        notes.append(f"the connected-clip list stopped at {len(connected)} clips")
    if state.get("connectedItemsError"):
        notes.append(f"connected clips not read: {state['connectedItemsError']}")

    # Connected video covering a gap (B-roll or a title over it) makes the gap deliberate.
    connected_ranges = []
    connected_video, connected_audio = [], []
    for c in connected:
        s, e = _item_range(c)
        if s is None or e is None:
            continue
        connected_ranges.append((c, s, e))
        if _is_transition(c) or _is_gap(c) or c.get("isConnectedStoryline") or c.get("enabled") is False:
            continue
        if c.get("hasVideo"):
            connected_video.append((s, e))
        if c.get("hasAudio"):
            connected_audio.append((c, s, e))
    covered = _merge_intervals(connected_video)

    # --- flash frames and gaps on the primary storyline ---
    pieces = []          # non-transition spine items, in order, for the cuts
    last_index = max((i for i, (it, _s, _e) in enumerate(spine) if not _is_transition(it)), default=-1)
    first_index = next((i for i, (it, _s, _e) in enumerate(spine) if not _is_transition(it)), -1)
    for i, (item, s, e) in enumerate(spine):
        if _is_transition(item):
            continue
        pieces.append((i, item, s, e))
        length = max(0.0, e - s)
        frames = length * fps
        gap = _is_gap(item)
        if frames < min_frames - 0.5 and in_window(s, e):
            what = "gap clip" if gap else "clip"
            findings.append(_finding(
                "flash_frame", "error", s, e,
                f"{what} {_label(item)} on the primary storyline is {int(round(frames))} frame(s) long "
                f"({length:.3f}s): a flash {'of black' if gap else 'frame'}",
                f"remove it: select_clips([\"{item.get('handle', '?')}\"]) then timeline_destructive_action(\"delete\"); "
                f"or lengthen it with trim_clip(\"{item.get('handle', '?')}\", edge=\"end\", delta_seconds=...)",
                fps, (item.get("handle"),), (item.get("name"),)))
            continue
        if gap and in_window(s, e):
            where = ""
            if i == first_index:
                where = "the timeline starts with "
            elif i == last_index:
                where = "the timeline ends with "
            if _covered(covered, s, e):
                severity, extra = "info", "; connected video covers all of it (B-roll or a title over a gap)"
            else:
                severity, extra = "warning", ": black and silent unless something is connected over it"
            findings.append(_finding(
                "gap", severity, s, e,
                f"{where}a gap of {length:.3f}s ({int(round(frames))} frames) on the primary storyline "
                f"{_label(item)}{extra}",
                f"close it: select_clips([\"{item.get('handle', '?')}\"]) then timeline_destructive_action(\"delete\") "
                f"(ripples later clips); or cover it with add_clip_to_timeline(..., edit=\"connect\", at_seconds={s:.3f})",
                fps, (item.get("handle"),), (item.get("name"),)))
        if item.get("enabled") is False and not gap and in_window(s, e):
            findings.append(_finding(
                "disabled_clip", "warning", s, e,
                f"{_label(item)} on the primary storyline is disabled (Clip > Disable): it neither shows nor plays",
                f"select_clips([\"{item.get('handle', '?')}\"]) then timeline_edit_action(\"disable\") turns it back on "
                f"(the same command toggles it); or delete it if it is not wanted",
                fps, (item.get("handle"),), (item.get("name"),)))

    # --- connected clips: flash frames and disabled clips ---
    for c, s, e in connected_ranges:
        if _is_transition(c) or _is_gap(c) or c.get("isConnectedStoryline") or not in_window(s, e):
            continue
        frames = max(0.0, e - s) * fps
        if frames < min_frames - 0.5:
            findings.append(_finding(
                "flash_frame", "warning", s, e,
                f"connected clip {_label(c)} on lane {c.get('effectiveLane', c.get('lane', '?'))} is "
                f"{int(round(frames))} frame(s) long ({max(0.0, e - s):.3f}s)",
                f"remove it: select_clips([\"{c.get('handle', '?')}\"]) then timeline_destructive_action(\"delete\"); "
                f"or lengthen it with trim_clip(\"{c.get('handle', '?')}\", edge=\"end\", delta_seconds=...)",
                fps, (c.get("handle"),), (c.get("name"),)))
        if c.get("enabled") is False:
            findings.append(_finding(
                "disabled_clip", "warning", s, e,
                f"connected clip {_label(c)} on lane {c.get('effectiveLane', c.get('lane', '?'))} is disabled "
                f"(Clip > Disable)",
                f"select_clips([\"{c.get('handle', '?')}\"]) then timeline_edit_action(\"disable\") turns it back on",
                fps, (c.get("handle"),), (c.get("name"),)))

    # --- cuts on the primary storyline ---
    cuts = []
    for k in range(1, len(pieces)):
        pi, prev, ps, pe = pieces[k - 1]
        ci, cur, cs, ce = pieces[k]
        transition = next((it for it, _s, _e in spine[pi + 1:ci] if _is_transition(it)), None)
        cuts.append({"t": cs, "left": prev, "right": cur, "rightEnd": ce, "transition": transition})

    if check_audio:
        for cut in cuts:
            left, right, t = cut["left"], cut["right"], cut["t"]
            if cut["transition"] is not None or _is_gap(left) or _is_gap(right):
                continue
            if not (left.get("hasAudio") and right.get("hasAudio")):
                continue
            if left.get("enabled") is False or right.get("enabled") is False or not in_window(t, t):
                continue
            same = left.get("name") and left.get("name") == right.get("name")
            findings.append(_finding(
                "hard_audio_cut", "info", t, None,
                f"straight cut from {_label(left)} to {_label(right)}, both with audio and no transition: "
                f"listen for a click" + (" (the same clip on both sides: a through edit plays on without one)"
                                         if same else ""),
                f"get_audio_levels(\"{left.get('handle', '?')}\") measures the jump; then "
                f"select_clips([\"{left.get('handle', '?')}\", \"{right.get('handle', '?')}\"]) and "
                f"timeline_edit_action(\"applyAudioFades\"), or direct_timeline_action(action=\"applyAudioFadesDirect\") "
                f"on one selected clip",
                fps, (left.get("handle"), right.get("handle")), (left.get("name"), right.get("name"))))

    # --- missing media (one clip-info read per media clip, no frame) ---
    media_line = "media: not checked"
    media_paths = {}    # handle -> source media file, for the clipped-word check
    if check_media:
        candidates = []
        for item, s, e in [(it, s, e) for (_i, it, s, e) in pieces] + connected_ranges:
            if _is_transition(item) or _is_gap(item) or item.get("isConnectedStoryline"):
                continue
            cls = _cls(item)
            if any(word in cls for word in ("Title", "Generator", "Caption")):
                continue
            if item.get("isCompound") or item.get("isReferenceClip") or item.get("isMulticamClip"):
                continue
            if not (item.get("hasVideo") or item.get("hasAudio")) or not item.get("handle"):
                continue
            if in_window(s, e):
                candidates.append((item, s, e))
        cap = 150
        checked = 0
        for item, s, e in candidates[:cap]:
            info = bridge.call("timeline.getClipInfo", handle=item["handle"], includeFrame=False,
                               includeTranscript=False, includeEffects=False, includeMarkers=False)
            checked += 1
            if _err(info):
                continue
            sm = info.get("sourceMedia")
            if isinstance(sm, dict) and sm.get("path"):
                media_paths[item["handle"]] = sm["path"]
            if isinstance(sm, dict) and sm.get("exists") is False:
                findings.append(_finding(
                    "missing_media", "error", s, e,
                    f"{_label(item)}: its source media file is not on disk ({sm.get('path') or sm.get('fileName') or '?'}); "
                    f"FCP shows Missing File and plays nothing there",
                    f"put the file back at that path or relink it in Final Cut Pro (File > Relink Files, "
                    f"execute_menu_command([\"File\", \"Relink Files…\"])); get_clip_info(\"{item['handle']}\") shows "
                    f"the path it expects",
                    fps, (item.get("handle"),), (item.get("name"),)))
            elif not isinstance(sm, dict) and info.get("kind") in ("video clip", "audio clip") \
                    and info.get("sourceMediaError"):
                findings.append(_finding(
                    "missing_media", "warning", s, e,
                    f"{_label(item)}: no source media file was found for this {info.get('kind')} "
                    f"({info['sourceMediaError']}); it may be offline",
                    f"get_clip_info(\"{item['handle']}\") shows what Final Cut Pro reports for it; relink it in "
                    f"Final Cut Pro (File > Relink Files)",
                    fps, (item.get("handle"),), (item.get("name"),)))
        media_line = f"media: {checked} clip file(s) checked"
        if len(candidates) > cap:
            notes.append(f"source media checked for the first {cap} of {len(candidates)} media clips; "
                         f"narrow start_seconds / end_seconds to check the rest")

    # --- clipped words (one transcript read) ---
    transcript_line = "transcript: not checked"
    if check_words:
        params = {"wordsOnly": True, "includeSkipped": False,
                  "fields": ["index", "text", "startTime", "endTime", "sourceMediaTime", "sourceMediaPath"]}
        if lo is not None:
            params["startSeconds"] = max(0.0, lo - 1.0)
        if hi is not None:
            params["endSeconds"] = hi + 1.0
        tr = bridge.call("transcript.getState", params)
        if _err(tr):
            transcript_line = "transcript: not read"
            notes.append(f"clipped words not checked: {tr.get('error', tr)}")
        elif tr.get("status") != "ready":
            transcript_line = f"transcript: {tr.get('status', 'none')}"
            if tr.get("status") == "transcribing":
                notes.append("clipped words not checked: the SpliceKit transcript is still being made "
                             "(check_timeline again when get_transcript() says ready)")
            else:
                notes.append(f"clipped words not checked: there is no ready SpliceKit transcript (status "
                             f"{tr.get('status', 'none')}; open_transcript() first, then check_timeline again)")
        elif isinstance(tr.get("source"), dict) and tr["source"].get("mode") == "file":
            transcript_line = "transcript: of a file, not the timeline"
            notes.append("clipped words not checked: the transcript is of a media file, not this timeline")
        else:
            words = tr.get("words") or []
            primary_only = bool((tr.get("source") or {}).get("primaryStorylineOnly"))
            transcript_line = f"transcript ready ({len(words)} words read)"
            word_cuts = [c for c in cuts if in_window(c["t"], c["t"])]
            findings.extend(_check_words(words, word_cuts, connected_audio, primary_only, fps, media_paths))

    findings.sort(key=lambda f: (f["seconds"], _SEVERITY_ORDER.get(f["severity"], 3),
                                 _KIND_ORDER.index(f["kind"]) if f["kind"] in _KIND_ORDER else 99))
    counts = {}
    for f in findings:
        counts.setdefault(f["kind"], {}).setdefault(f["severity"], 0)
        counts[f["kind"]][f["severity"]] += 1

    window = ""
    if lo is not None or hi is not None:
        window = f", range {lo if lo is not None else 0.0:.3f}s–{f'{hi:.3f}s' if hi is not None else 'end'}"
    header = (f"check_timeline: '{state.get('sequenceName', '?')}'"
              f"{f', {duration:.3f}s' if duration is not None else ''}, {fps:g} fps{window}; "
              f"{len(pieces)} primary-storyline items, {len(connected_ranges)} connected; "
              f"{transcript_line}; {media_line}")
    result = {"header": header, "sequenceName": state.get("sequenceName"), "frameRate": fps,
              "durationSeconds": duration, "notes": notes, "counts": counts, "findings": findings,
              "maxFindings": max(1, int(max_findings or 1))}
    if fmt == "json":
        result.pop("maxFindings")
        return json.dumps(result, indent=1)
    return _render_check(result)


# ============================================================
# analyze_frame: scopes as numbers
# ============================================================

SKIN_LINE_DEGREES = 123.0       # the vectorscope's skin-tone (I) line, in YUV (U = B-Y, V = R-Y)
SKIN_LINE_TOLERANCE = 10.0
_SATURATED_CHROMA = 0.05        # |UV| at or above this is a coloured (not grey) pixel
_MAX_SAMPLES = 250_000


def _frame_stats(width, height, rgb):
    """Scope numbers for a packed 8-bit RGB frame (every pixel, or an even grid of about
    250,000 of them for a larger frame)."""
    step = max(1, math.ceil(math.sqrt(width * height / _MAX_SAMPLES)))
    lut = [v / 255.0 for v in range(256)]
    lr = [0.2126 * v for v in lut]
    lg = [0.7152 * v for v in lut]
    lb = [0.0722 * v for v in lut]
    buckets = [0] * 10
    fine = [0] * 256
    n = clipped = crushed = 0
    sum_r = sum_g = sum_b = sum_y = sum_sat = 0.0
    saturated = skin = 0
    sum_u = sum_v = 0.0
    first = (rgb[0], rgb[1], rgb[2]) if len(rgb) >= 3 else (0, 0, 0)
    flat = True
    row_bytes = width * 3
    rad = math.pi / 180.0
    for y in range(0, height, step):
        base = y * row_bytes
        for x in range(0, width, step):
            o = base + x * 3
            r8, g8, b8 = rgb[o], rgb[o + 1], rgb[o + 2]
            if flat and (r8, g8, b8) != first:
                flat = False
            r, g, b = lut[r8], lut[g8], lut[b8]
            luma = lr[r8] + lg[g8] + lb[b8]
            n += 1
            sum_r += r
            sum_g += g
            sum_b += b
            sum_y += luma
            bi = int(luma * 10)
            buckets[9 if bi > 9 else bi] += 1
            fine[min(255, int(luma * 255 + 0.5))] += 1
            if luma >= 0.98:
                clipped += 1
            elif luma <= 0.02:
                crushed += 1
            mx = r if r > g else g
            mx = b if b > mx else mx
            if mx > 0:
                mn = r if r < g else g
                mn = b if b < mn else mn
                sum_sat += (mx - mn) / mx
            # Hue on the vectorscope, in analogue YUV (BT.601 weights): U = B-Y, V = R-Y scaled.
            y601 = 0.299 * r + 0.587 * g + 0.114 * b
            u = 0.492 * (b - y601)
            v = 0.877 * (r - y601)
            if u * u + v * v >= _SATURATED_CHROMA * _SATURATED_CHROMA:
                saturated += 1
                sum_u += u
                sum_v += v
                hue = math.atan2(v, u) / rad
                off = abs((hue - SKIN_LINE_DEGREES + 180.0) % 360.0 - 180.0)
                if off <= SKIN_LINE_TOLERANCE:
                    skin += 1
    if n == 0:
        raise ValueError("the frame has no pixels")
    half = (n + 1) // 2
    acc = 0
    median = 0.0
    for i, c in enumerate(fine):
        acc += c
        if acc >= half:
            median = i / 255.0
            break
    mean_r, mean_g, mean_b = sum_r / n, sum_g / n, sum_b / n
    stats = {
        "width": width, "height": height, "sampleStep": step, "samples": n,
        "luma": {
            "standard": "Rec.709 (0.2126 R + 0.7152 G + 0.0722 B on the encoded values), 0-1",
            "mean": round(sum_y / n, 4), "median": round(median, 4),
            "histogram": [round(100.0 * c / n, 2) for c in buckets],
            "clippedPercent": round(100.0 * clipped / n, 2),
            "crushedPercent": round(100.0 * crushed / n, 2),
        },
        "averageRGB": {"r": round(mean_r, 4), "g": round(mean_g, 4), "b": round(mean_b, 4),
                       "r8": round(mean_r * 255), "g8": round(mean_g * 255), "b8": round(mean_b * 255)},
        "rgbBalance": {"rMinusG": round(mean_r - mean_g, 4), "bMinusG": round(mean_b - mean_g, 4)},
        "saturationMean": round(sum_sat / n, 4),
        "skinLine": {
            "lineDegrees": SKIN_LINE_DEGREES, "toleranceDegrees": SKIN_LINE_TOLERANCE,
            "saturatedPercent": round(100.0 * saturated / n, 2),
            "onLinePercentOfSaturated": round(100.0 * skin / saturated, 2) if saturated else 0.0,
            "onLinePercentOfAll": round(100.0 * skin / n, 2),
        },
        "flat": flat,
    }
    if flat:
        stats["flatColor"] = list(first)
    if saturated:
        hue = (math.atan2(sum_v, sum_u) / rad) % 360.0
        stats["skinLine"]["dominantHueDegrees"] = round(hue, 1)
        stats["skinLine"]["dominantHueOffsetDegrees"] = round(abs((hue - SKIN_LINE_DEGREES + 180.0) % 360.0 - 180.0), 1)
    return stats


def _cast_reading(rg, bg):
    """A plain reading of the mean R-G / B-G balance, or "" for a neutral frame."""
    big = max(abs(rg), abs(bg))
    if big < 0.02:
        return ""
    strength = "slight" if big < 0.05 else ("clear" if big < 0.1 else "strong")
    if rg > 0.02 and bg > 0.02:
        hue = "magenta"
    elif rg < -0.02 and bg < -0.02:
        hue = "green"
    elif rg > 0.02 and bg < -0.02:
        hue = "warm (orange)"
    elif bg > 0.02 and rg < -0.02:
        hue = "cool (cyan-blue)"
    elif abs(bg) >= abs(rg):
        hue = "blue" if bg > 0 else "yellow"
    else:
        hue = "red" if rg > 0 else "cyan"
    return f"{strength} {hue} cast"


def _frame_reading(stats):
    luma = stats["luma"]
    mean = luma["mean"]
    if mean < 0.15:
        exposure = "very dark"
    elif mean < 0.3:
        exposure = "dark"
    elif mean < 0.42:
        exposure = "a little dark"
    elif mean <= 0.62:
        exposure = "balanced exposure"
    elif mean <= 0.75:
        exposure = "bright"
    else:
        exposure = "very bright"
    bits = [exposure]
    if luma["clippedPercent"] >= 0.5:
        bits.append(f"{luma['clippedPercent']:.1f}% highlights clipped")
    if luma["crushedPercent"] >= 0.5:
        bits.append(f"{luma['crushedPercent']:.1f}% blacks crushed")
    cast = _cast_reading(stats["rgbBalance"]["rMinusG"], stats["rgbBalance"]["bMinusG"])
    bits.append(cast or "neutral colour balance")
    sat = stats["saturationMean"]
    if sat < 0.08:
        bits.append("nearly colourless")
    elif sat > 0.55:
        bits.append("very saturated")
    lines = [", ".join(bits)]
    skin = stats["skinLine"]
    if skin["saturatedPercent"] >= 5.0:
        on = skin["onLinePercentOfSaturated"]
        if on >= 25.0:
            lines.append(f"{on:.0f}% of the coloured pixels sit on the skin-tone line (likely skin in frame)")
        elif "dominantHueOffsetDegrees" in skin and skin["dominantHueOffsetDegrees"] <= 25 and on >= 5.0:
            lines.append(f"the dominant hue is {skin['dominantHueOffsetDegrees']:.0f}° off the skin-tone line; "
                         f"{on:.0f}% of the coloured pixels are on it")
    if stats.get("flat"):
        r, g, b = stats.get("flatColor", [0, 0, 0])
        lines.append(f"the whole frame is one flat colour (RGB {r},{g},{b}): a black frame, a gap, or the clip "
                     f"draws nothing here")
    return lines


def _render_frame(meta, stats, reading):
    luma = stats["luma"]
    rgb = stats["averageRGB"]
    bal = stats["rgbBalance"]
    skin = stats["skinLine"]
    lines = [meta["title"]]
    lines.append("Reading: " + reading[0] + ("" if reading[0].endswith(".") else "."))
    for extra in reading[1:]:
        lines.append("         " + extra + ".")
    sampled = (f"every pixel" if stats["sampleStep"] == 1
               else f"every {stats['sampleStep']}th pixel each way, {stats['samples']} samples")
    lines.append(f"Frame: {stats['width']}x{stats['height']} ({sampled})")
    lines.append(f"Luma (Rec.709, 0-1): mean {luma['mean']:.3f}, median {luma['median']:.3f}; "
                 f"clipped (>= 0.98) {luma['clippedPercent']:.2f}%, crushed (<= 0.02) {luma['crushedPercent']:.2f}%")
    lines.append("Luma histogram (% of pixels per tenth, dark -> bright):")
    for i, pct in enumerate(luma["histogram"]):
        bar = "#" * int(round(pct / 2.5))
        lines.append(f"  {i / 10:.1f}-{(i + 1) / 10:.1f} {pct:6.2f}% {bar}")
    lines.append(f"Average RGB (0-1): R {rgb['r']:.3f}  G {rgb['g']:.3f}  B {rgb['b']:.3f}  "
                 f"(8-bit {rgb['r8']}, {rgb['g8']}, {rgb['b8']})")
    lines.append(f"RGB balance: R-G {bal['rMinusG']:+.3f}, B-G {bal['bMinusG']:+.3f} "
                 f"(positive B-G = bluer than green, positive R-G = redder)")
    lines.append(f"Saturation (HSV, 0-1): mean {stats['saturationMean']:.3f}")
    line = (f"Skin-tone line ({skin['lineDegrees']:.0f}° in YUV, ±{skin['toleranceDegrees']:.0f}°): "
            f"{skin['onLinePercentOfSaturated']:.1f}% of the coloured pixels "
            f"(coloured: {skin['saturatedPercent']:.1f}% of the frame, chroma >= {_SATURATED_CHROMA})")
    if "dominantHueDegrees" in skin:
        line += (f"; dominant hue {skin['dominantHueDegrees']:.0f}°, "
                 f"{skin['dominantHueOffsetDegrees']:.0f}° from the line")
    lines.append(line)
    for note in meta.get("notes", []):
        lines.append(f"NOTE: {note}")
    return "\n".join(lines)


def _clip_at_time(state, t):
    """The primary-storyline item playing at timeline time t (not a transition)."""
    spine = [(it, s, e) for it, s, e in _spine_ranges(state.get("items") or []) if not _is_transition(it)]
    if not spine:
        return None
    for it, s, e in spine:
        if s - 1e-6 <= t < e - 1e-6:
            return it
    return spine[-1][0] if t >= spine[-1][2] - 1e-6 else spine[0][0]


@splicekit_tool("analyze_frame", READ)
def analyze_frame(handle: str = "", time_seconds: float | None = None, format: str = "text") -> str:
    """Scopes as numbers: read one frame of the edit, as Final Cut Pro renders it, the way an
    editor reads the luma waveform, RGB parade and vectorscope.

    The frame is drawn by Final Cut Pro's own renderer (the capture_clip_frame path: effects,
    color correction, titles and B-roll over the clip included; the playhead does not move)
    and measured here:
      - luma (Rec.709, on the encoded values, 0-1): mean, median, a 10-bucket histogram
        (% of pixels per tenth), % clipped highlights (luma >= 0.98) and crushed blacks (<= 0.02);
      - average R, G, B and the balance R-G / B-G (a colour cast indicator: B-G > 0 bluer);
      - mean saturation (HSV);
      - the skin-tone line: the share of coloured pixels (YUV chroma >= 0.05) whose hue is
        within ±10° of the vectorscope's skin-tone line (123° in YUV, U = B-Y, V = R-Y), and
        the dominant hue's distance from it;
    plus a one- or two-line plain reading ("bright, 4.2% highlights clipped, slight blue cast").
    A frame of one flat colour (black, a gap) says so.

    Args:
        handle: a clip handle from get_timeline_clips(); the frame is at time_seconds inside it
            (clamped into the clip), or its midpoint.
        time_seconds: timeline seconds. Without a handle, the primary-storyline clip at that
            time is used. With neither, the playhead's time.
        format: "text" (default) or "json" (the numbers as JSON).
    Read-only. Raw RPC: timeline.captureClipFrame (source "render"), which writes the PNG this
    tool reads.
    """
    fmt = str(format or "text").lower()
    t = float(time_seconds) if time_seconds is not None else None
    notes = []
    if not handle:
        state = bridge.call("timeline.getDetailedState", limit=100000, include_connected=False,
                            include_markers=False)
        if _err(state):
            return f"Error: {state.get('error', state)}"
        if t is None:
            t = _time_seconds(state, "playheadTime") or 0.0
            notes.append(f"no handle or time given: the frame at the playhead ({t:.3f}s)")
        item = _clip_at_time(state, t)
        if item is None or not item.get("handle"):
            return "Error: the timeline has no clip on the primary storyline to render a frame from"
        handle = item["handle"]
        fps = state.get("frameRate")
    else:
        fps = None

    safe = re.sub(r"[^A-Za-z0-9_-]", "_", str(handle))
    # Final Cut Pro writes the frame here; it is read and removed straight away.
    path = f"/tmp/splicekit_analyze_frame_{safe}_{os.getpid()}_{uuid.uuid4().hex[:8]}.png"
    params = {"handle": handle, "source": "render", "frameMaxWidth": 64, "path": path, "renderTimeout": 5.0}
    if t is not None:
        params["frameTime"] = t
    r = bridge.call("timeline.captureClipFrame", params, timeout=max(BridgeConnection.READ_TIMEOUT, 30.0))
    if _err(r) and "status" not in r:
        return f"Error: {r.get('error', r)}"
    if r.get("status") != "ok":
        return f"Error: no frame was rendered: {r.get('failure') or r.get('error') or r.get('status', '?')}"
    png_path = r.get("path") or path
    try:
        with open(png_path, "rb") as fh:
            data = fh.read()
    except OSError as exc:
        return f"Error: the rendered frame could not be read from {png_path}: {exc}"
    finally:
        for leftover in {png_path, path}:
            try:
                os.remove(leftover)
            except OSError:
                pass
    try:
        width, height, rgb = _png_decode(data)
        stats = _frame_stats(width, height, rgb)
    except Exception as exc:  # ValueError, zlib.error
        return f"Error: the rendered frame at {png_path} could not be decoded: {exc}"

    if r.get("source") != "render":
        notes.append("the renderer gave no frame"
                     + (f" ({r['renderFailed']})" if r.get("renderFailed") else "")
                     + ": these numbers are of a screenshot of the Viewer")
    if r.get("frameTimeClamped"):
        notes.append("the time was outside the clip: the frame is the clip's nearest one")
    tt = r.get("timelineTime")
    when = f"{tt:.3f}s" if isinstance(tt, (int, float)) else "?"
    tc = _timecode(tt, fps) if fps else ""
    title = (f"Frame of '{r.get('name', '')}' ({r.get('handle', handle)}) at {when}"
             + (f" ({tc})" if tc else "")
             + (", drawn by Final Cut Pro's renderer" if r.get("source") == "render" else ""))
    reading = _frame_reading(stats)
    if fmt == "json":
        return json.dumps({"handle": r.get("handle", handle), "name": r.get("name"), "timelineSeconds": tt,
                           "timecode": tc or None, "source": r.get("source"),
                           "reading": reading, "notes": notes, **stats}, indent=1)
    return _render_frame({"title": title, "notes": notes}, stats, reading)


# ============================================================
# review_range: watch and listen to a range of the edit
# ============================================================

def _range_clips(state, start, end):
    """Clips of getDetailedState overlapping [start, end): (lane, name, handle, s, e)."""
    out = []
    for item, s, e in _spine_ranges(state.get("items") or []):
        if _is_transition(item) or s is None or e is None or e <= start or s >= end:
            continue
        out.append((0, "gap" if _is_gap(item) else item.get("name") or "?", item.get("handle"), s, e))
    for c in state.get("connectedItems") or []:
        s, e = _item_range(c)
        if s is None or e is None or e <= start or s >= end or c.get("isTransition"):
            continue
        out.append((c.get("effectiveLane", c.get("lane", "?")), c.get("name") or "?", c.get("handle"), s, e))
    out.sort(key=lambda r: (r[3], -r[0] if isinstance(r[0], int) else 0))
    return out


@splicekit_tool("review_range", READ)
def review_range(start_seconds: float, end_seconds: float, frames: int = 3,
                 target_lufs: float = -14.0, check: bool = True) -> str:
    """Watch and listen to a range of the open timeline as a viewer would get it, in one call:
    the clips in it, the words said there (the SpliceKit transcript), what frames look like
    (analyze_frame's reading of frames Final Cut Pro renders, evenly spaced), how it sounds
    (the range rendered to a WAV by Final Cut Pro, then measured: loudness, true peak, level
    jumps; measure_loudness) and what check_timeline finds there. Use it after an edit to
    see whether the result is right before moving on.

    Nothing on the timeline changes: the playhead is put back and the rendered WAV removed.

    Args:
        start_seconds: Range start on the timeline, in seconds.
        end_seconds: Range end on the timeline, in seconds.
        frames: How many frames to read (0-12, default 3), spread evenly through the range.
        target_lufs: Loudness target for the mix (-14 YouTube, -16 podcast, -23 broadcast).
        check: Also run check_timeline on the range (flash frames, gaps, clipped words...).
    """
    from .loudness import LoudnessError, _loudness_report, _measure_file
    from .timeline_reads import RangeRenderError, _render_range_audio

    start, end = float(start_seconds), float(end_seconds)
    if not (math.isfinite(start) and math.isfinite(end)) or start < 0 or end <= start:
        return "Error: give a range with 0 <= start_seconds < end_seconds"
    frames = max(0, min(12, int(frames)))
    state = bridge.call("timeline.getDetailedState", limit=100000, include_connected=True,
                        include_markers=False, connected_limit=5000)
    if _err(state):
        return f"Error: {state.get('error', state)}"
    fps = state.get("frameRate") if isinstance(state.get("frameRate"), (int, float)) else None
    duration = _time_seconds(state, "duration")
    if duration is not None and start >= duration:
        return f"Error: the range starts at {start:.3f}s, after the project ends ({duration:.3f}s)"
    if duration is not None:
        end = min(end, duration)

    lines = [f"Review of '{state.get('sequenceName', '?')}' {start:.3f}s - {end:.3f}s "
             f"({end - start:.3f}s" + (f", {_timecode(start, fps)} - {_timecode(end, fps)}" if fps else "") + ")"]

    lines.append("Clips (lane 0 = primary storyline):")
    clips = _range_clips(state, start, end)
    for lane, name, handle, s, e in clips[:40]:
        lines.append(f"  lane {lane}: '{name}' {s:.3f}s - {e:.3f}s" + (f" ({handle})" if handle else ""))
    if len(clips) > 40:
        lines.append(f"  ... and {len(clips) - 40} more")
    if not clips:
        lines.append("  (none)")

    tr = bridge.call("transcript.getState", {"wordsOnly": True, "includeSkipped": False,
                                             "fields": ["text", "startTime", "endTime"],
                                             "startSeconds": start, "endSeconds": end})
    if _err(tr):
        lines.append(f"Words: not read ({tr.get('error', tr)})")
    elif tr.get("status") != "ready":
        lines.append(f"Words: no ready transcript (status {tr.get('status', 'none')}); "
                     f"open_transcript(wait=True) makes one")
    else:
        words = [w for w in tr.get("words") or [] if isinstance(w.get("startTime"), (int, float))
                 and start <= w["startTime"] < end]
        said = " ".join(str(w.get("text", "")).strip() for w in words[:400])
        more = f" ... (+{len(words) - 400} words)" if len(words) > 400 else ""
        lines.append(f"Words ({len(words)}): " + (said + more if words else "(nothing said)"))

    if frames:
        lines.append("Frames (Final Cut Pro's render):")
        step = (end - start) / (frames + 1)
        for k in range(1, frames + 1):
            t = start + step * k
            raw = analyze_frame(time_seconds=t, format="json")
            try:
                fr = json.loads(raw)
            except ValueError:
                lines.append(f"  {t:.3f}s: {raw}")
                continue
            rgb = fr.get("averageRGB") or {}
            luma = fr.get("luma") or {}
            reading = fr.get("reading", "")
            reading = "; ".join(reading) if isinstance(reading, list) else str(reading)
            lines.append(f"  {t:.3f}s '{fr.get('name') or '?'}': {reading} "
                         f"(luma {luma.get('mean', 0):.2f}, average RGB "
                         f"{round(255 * rgb.get('r', 0))}/{round(255 * rgb.get('g', 0))}/{round(255 * rgb.get('b', 0))})")

    try:
        wav, folder, _status = _render_range_audio(start, end)
    except RangeRenderError as exc:
        lines.append(f"Sound: not rendered: {exc}")
    else:
        try:
            report = _loudness_report(_measure_file(wav, target_lufs=target_lufs), "summary")
            lines.append(f"Sound (the range rendered by Final Cut Pro; times count from {start:.3f}s):")
            lines.extend("  " + ln for ln in report.splitlines()[1:])
        except LoudnessError as exc:
            lines.append(f"Sound: not measured: {exc}")
        finally:
            shutil.rmtree(folder, ignore_errors=True)

    if check:
        found = check_timeline(start_seconds=start, end_seconds=end, format="json")
        try:
            r = json.loads(found)
        except ValueError:
            lines.append(f"Check: {found}")
        else:
            fs = r.get("findings", [])
            lines.append(f"Check ({len(fs)} finding(s)):" if fs else "Check: no problems found")
            for f in fs[:20]:
                lines.append(f"  [{f['severity']}] {f['seconds']:.3f}s {f['kind']}: {f['message']}")
            if len(fs) > 20:
                lines.append(f"  ... check_timeline(start_seconds={start}, end_seconds={end}) lists all {len(fs)}")
    return "\n".join(lines)
