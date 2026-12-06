"""Tools: EBU R128 loudness of audio files (the `loudness` helper, helpers/loudness.swift).

measure_loudness runs the helper directly from the MCP server, not through the bridge:
it reads files on disk, so it needs no Final Cut Pro. `_measure_file` is the entry point
for other tools (e.g. a timeline-range export that measures the file it rendered), and
`_loudness_report` renders its answer as text.
"""

import json
import math
import os
import shutil
import subprocess

from ..config import REPO_ROOT, _LOG
from ..registry import READ, splicekit_tool
from .audio_levels import _sparkline


LOUDNESS_HELPER = "loudness"
_TOOLS_DIR_ENV = "SPLICEKIT_TOOLS_DIR"
_CURVE_LO, _CURVE_HI = -50.0, -5.0      # sparkline span for loudness curves (LUFS)
_GAP_LO, _GAP_HI = 0.0, 30.0            # sparkline span for the voice/music gap (LU)
_LIST_LIMIT = 10                         # flagged ranges listed per kind in the summary


class LoudnessError(Exception):
    """The loudness helper is missing, failed, or answered something unreadable."""


def _helper_candidates():
    """Where the helper may be, in order: $SPLICEKIT_TOOLS_DIR, the checkout's build/ (make
    tools), then the installed copies (make deploy puts it in ~/Applications/SpliceKit/tools;
    ~/Library/Application Support/SpliceKit/tools is the other per-user tools folder)."""
    dirs = []
    env = os.environ.get(_TOOLS_DIR_ENV, "").strip()
    if env:
        dirs.append(os.path.expanduser(env))
    dirs += [
        os.path.join(REPO_ROOT, "build"),
        os.path.expanduser("~/Applications/SpliceKit/tools"),
        os.path.expanduser("~/Library/Application Support/SpliceKit/tools"),
    ]
    return [os.path.join(d, LOUDNESS_HELPER) for d in dirs]


def _find_loudness_helper():
    for path in _helper_candidates():
        if os.path.isfile(path) and os.access(path, os.X_OK):
            return path
    return None


def _finite(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


def _measure_file(path="", *, start_seconds=None, end_seconds=None, target_lufs=-14.0,
                  voice_path="", music_path="", min_voice_gap_lu=10.0, clip_dbtp=-1.0,
                  jump_lu=6.0, max_points=600, timeout=None):
    """Measure `path` (and/or the `voice_path` + `music_path` stems) with the loudness
    helper and return its JSON answer as a dict: "mix" for `path`, "voice" / "music" /
    "gap" for the stems, "settings". Raises LoudnessError. Paths must exist; no argument
    checking beyond what the helper does (the tool validates first)."""
    helper = _find_loudness_helper()
    if not helper:
        raise LoudnessError(
            "the loudness helper is not built. Build it with `make tools` (build/loudness) or "
            f"set {_TOOLS_DIR_ENV} to a folder holding it; `make deploy` installs it in "
            "~/Applications/SpliceKit/tools")
    args = [helper]
    if path:
        args.append(path)
    if voice_path or music_path:
        args += ["--voice", voice_path, "--music", music_path]
    if start_seconds is not None:
        args += ["--start", repr(float(start_seconds))]
    if end_seconds is not None:
        args += ["--end", repr(float(end_seconds))]
    args += ["--target", repr(float(target_lufs)), "--min-gap", repr(float(min_voice_gap_lu)),
             "--clip-dbtp", repr(float(clip_dbtp)), "--jump-lu", repr(float(jump_lu)),
             "--max-points", str(int(max_points))]
    if timeout is None:
        timeout = 600.0
    try:
        result = subprocess.run(args, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        raise LoudnessError(f"the loudness helper did not finish within {timeout:.0f} s") from None
    except OSError as exc:
        raise LoudnessError(f"could not run the loudness helper ({helper}): {exc}") from None
    if result.returncode != 0:
        lines = [l for l in result.stderr.splitlines() if l.strip()]
        errors = [l[len("Error:"):].strip() for l in lines if l.startswith("Error:")]
        why = "; ".join(errors) or "; ".join(lines) or f"exit status {result.returncode}"
        raise LoudnessError(why)
    try:
        data = json.loads(result.stdout)
    except ValueError as exc:
        raise LoudnessError(f"the loudness helper returned no JSON ({exc})") from None
    if not isinstance(data, dict):
        raise LoudnessError("the loudness helper returned something other than a JSON object")
    data["helper"] = helper
    notes = [l[len("note:"):].strip() for l in result.stderr.splitlines() if l.startswith("note:")]
    if notes:
        data["notes"] = notes
    return data


# ============================================================
# Text rendering
# ============================================================

def _n(value, fmt="{:.1f}", missing="n/a"):
    return fmt.format(value) if _finite(value) else missing


def _t(value):
    return f"{value:.2f} s" if _finite(value) else "?"


def _signed(value):
    return f"{value:+.1f}" if _finite(value) else "n/a"


def _more(total, shown):
    return f"; ... {total - shown} more (detail=\"full\" lists them all)" if total > shown else ""


def _file_lines(label, a, detail):
    """The measurement and the flags of one analysed file."""
    lines = []
    name = os.path.basename(a.get("filePath") or "") or "?"
    lines.append(f"{label}: {name}, {_n(a.get('analysisStart'), '{:.2f}')}-{_n(a.get('analysisEnd'), '{:.2f}')} s "
                 f"({_n(a.get('sampleRate'), '{:.0f}')} Hz, {a.get('channels', '?')} channel(s))")
    integrated = a.get("integratedLufs")
    target = a.get("target") or {}
    tline = f"  Integrated: {_n(integrated)} LUFS"
    if _finite(integrated) and _finite(target.get("deltaLu")):
        delta = target["deltaLu"]
        side = "above" if delta > 0 else "below"
        verdict = "OFF TARGET" if target.get("offTarget") else "on target"
        tline += (f"; target {_n(target.get('targetLufs'))} LUFS: {abs(delta):.1f} LU {side} "
                  f"({verdict}, tolerance {_n(target.get('toleranceLu'))} LU)")
    elif not _finite(integrated):
        tline += " (nothing above the -70 LUFS gate: silence, or too short for one 400 ms block)"
    lines.append(tline)
    lines.append(f"  True peak: {_n(a.get('truePeakDbtp'))} dBTP at {_t(a.get('truePeakAt'))} "
                 f"({a.get('truePeakOversampling', '?')}x oversampled); sample peak {_n(a.get('samplePeakDbfs'))} dBFS")
    lra = a.get("loudnessRangeLu")
    if _finite(lra):
        lines.append(f"  Loudness range (LRA): {lra:.1f} LU ({_n(a.get('loudnessRangeLowLufs'))} to "
                     f"{_n(a.get('loudnessRangeHighLufs'))} LUFS)")
    else:
        lines.append("  Loudness range (LRA): n/a (needs at least 3 s above the gate)")
    lines.append(f"  Short-term max: {_n(a.get('shortTermMaxLufs'))} LUFS (3 s centred on {_t(a.get('shortTermMaxAt'))}); "
                 f"momentary max: {_n(a.get('momentaryMaxLufs'))} LUFS (400 ms centred on {_t(a.get('momentaryMaxAt'))})")
    curve = a.get("curve") or {}
    values = curve.get("shortTermLufs") or []
    if values:
        lines.append(f"  Short-term curve ({_CURVE_LO:.0f}..{_CURVE_HI:.0f} LUFS, one column per "
                     f"{_n(curve.get('pointSeconds'), '{:g}')} s or more): {_sparkline(values, 100, _CURVE_LO, _CURVE_HI)}")

    flags = []
    clip = a.get("clipping") or {}
    ranges = clip.get("ranges") or []
    if ranges:
        limit = len(ranges) if detail == "full" else _LIST_LIMIT
        body = "; ".join(f"{_n(r.get('start'), '{:.2f}')}-{_n(r.get('end'), '{:.2f}')} s (max {_n(r.get('maxDbtp'))} dBTP)"
                         for r in ranges[:limit])
        flags.append(f"  - clipping: true peak above {_n(clip.get('thresholdDbtp'))} dBTP in {clip.get('count', len(ranges))} "
                     f"range(s): {body}{_more(clip.get('count', len(ranges)), min(limit, len(ranges)))}")
    jumps = a.get("levelJumps") or {}
    events = jumps.get("events") or []
    if events:
        limit = len(events) if detail == "full" else _LIST_LIMIT
        body = "; ".join(f"{_t(e.get('time'))} {_signed(e.get('changeLu'))} LU ({_n(e.get('beforeLufs'))} -> "
                         f"{_n(e.get('afterLufs'))} LUFS)" for e in events[:limit])
        flags.append(f"  - level jumps (short-term change over {_n(jumps.get('thresholdLu'))} LU within 400 ms; "
                     f"3 s before -> 3 s after): {body}{_more(jumps.get('count', len(events)), min(limit, len(events)))}")
    if target.get("offTarget"):
        delta = target.get("deltaLu")
        fix = f"change the mix by {-delta:+.1f} dB" if _finite(delta) else ""
        flags.append(f"  - whole mix off target: {_n(integrated)} LUFS vs {_n(target.get('targetLufs'))} LUFS ({fix})")
    lines.append("  Flags:" if flags else "  Flags: none")
    lines += flags
    return lines


def _gap_lines(data, detail):
    g = data.get("gap") or {}
    voice = data.get("voice") or {}
    music = data.get("music") or {}
    lines = [f"Voice vs music: {os.path.basename(voice.get('filePath') or '') or '?'} / "
             f"{os.path.basename(music.get('filePath') or '') or '?'}"]
    lines.append(f"  voice {_n(voice.get('integratedLufs'))} LUFS integrated (true peak {_n(voice.get('truePeakDbtp'))} dBTP); "
                 f"music {_n(music.get('integratedLufs'))} LUFS integrated (true peak {_n(music.get('truePeakDbtp'))} dBTP)")
    threshold = g.get("speechThresholdLufs")
    if not _finite(threshold):
        lines.append("  the voice stem has nothing above the -70 LUFS gate: no speech to compare")
        return lines
    lines.append(f"  speech: voice momentary (400 ms) at or above {threshold:.1f} LUFS ({g.get('speechThresholdFrom', '')}) "
                 f"for {_n(g.get('voiceActiveSeconds'))} s of {_n(voice.get('analysedSeconds'))} s")
    if not _finite(g.get("minGapLu")):
        lines.append("  no speech above the threshold, so no gap to report")
        return lines
    lines.append(f"  gap (voice minus music over the speech in a 3 s window, LU): min {g['minGapLu']:.1f} at {_t(g.get('minGapAt'))}, "
                 f"median {_n(g.get('medianGapLu'))}")
    curve = g.get("curve") or {}
    gaps = [v if _finite(v) else _GAP_LO for v in (curve.get("gapLu") or [])]
    if gaps:
        lines.append(f"  gap curve ({_GAP_LO:.0f}..{_GAP_HI:.0f} LU, lowest per column; floor where no speech): "
                     f"{_sparkline(gaps, 100, _GAP_LO, _GAP_HI)}")
    ranges = g.get("lowGapRanges") or []
    if ranges:
        limit = len(ranges) if detail == "full" else _LIST_LIMIT
        body = "; ".join(f"{_n(r.get('start'), '{:.2f}')}-{_n(r.get('end'), '{:.2f}')} s (min {_n(r.get('minGapLu'))} LU "
                         f"at {_t(r.get('at'))}: voice {_n(r.get('voiceLufs'))}, music {_n(r.get('musicLufs'))} LUFS)"
                         for r in ranges[:limit])
        lines.append(f"  - music too close to the voice (gap under {_n(g.get('minGapThresholdLu'))} LU) for "
                     f"{_n(g.get('lowGapSeconds'))} s in {g.get('lowGapCount', len(ranges))} range(s): {body}"
                     f"{_more(g.get('lowGapCount', len(ranges)), min(limit, len(ranges)))}")
    else:
        lines.append(f"  - music never within {_n(g.get('minGapThresholdLu'))} LU of the voice while it speaks")
    return lines


def _loudness_report(data, detail="summary"):
    """The helper's answer (from _measure_file) as text; detail="full" appends the curves
    and every flagged range as JSON."""
    lines = ["Loudness (EBU R128 / ITU-R BS.1770-4; LUFS = LKFS)"]
    if isinstance(data.get("mix"), dict):
        lines += _file_lines("Mix", data["mix"], detail)
    if isinstance(data.get("gap"), dict):
        lines += _gap_lines(data, detail)
    for n in data.get("notes") or []:
        lines.append(f"note: {n}")
    if detail == "full":
        full = {}
        for key in ("mix", "voice", "music"):
            a = data.get(key)
            if isinstance(a, dict):
                full[key] = {k: a.get(k) for k in ("curve", "clipping", "levelJumps", "target")}
        if isinstance(data.get("gap"), dict):
            full["gap"] = data["gap"]
        lines.append("Curves and flags (JSON; curve times are window centres in file seconds, -70 = below the gate):")
        lines.append(json.dumps(full, separators=(",", ":")))
    return "\n".join(lines)


# ============================================================
# The tool
# ============================================================

@splicekit_tool("measure_loudness", READ)
def measure_loudness(path: str = "", start_seconds: float | None = None, end_seconds: float | None = None,
                     target_lufs: float = -14.0, voice_path: str = "", music_path: str = "",
                     min_voice_gap_lu: float = 10.0, detail: str = "summary",
                     from_timeline: bool = False) -> str:
    """EBU R128 loudness of an audio or media file on disk (an exported mix, a role stem, a
    WAV), per ITU-R BS.1770-4: integrated loudness (LUFS, gated at -70 LUFS and 10 LU below),
    loudness range (LRA, EBU Tech 3342), short-term (3 s) and momentary (400 ms) maxima,
    true peak (dBTP, 4x oversampled) and sample peak, and a short-term loudness curve.

    Flags what to fix in the mix: clipping (true peak above -1 dBTP, with time ranges),
    level jumps (the short-term loudness moving more than 6 LU within 400 ms, e.g. at a cut:
    time, the 3 s before and the 3 s after; not where the quieter side is below -50 LUFS, the
    start or end of sound) and the integrated loudness against `target_lufs` (-14 LUFS is
    YouTube's normalization level; -23 is EBU R128 broadcast, -16 a common podcast level).

    With `voice_path` and `music_path` (two stems of the same range, e.g. the dialogue and
    music roles exported separately) it also reports the voice-minus-music gap in LU over
    time wherever the voice speaks (its 400 ms momentary loudness within 15 LU of its own
    integrated loudness), each stem measured over the speech in the 3 s around that moment
    (pauses count for neither): the minimum, the median and the ranges where the music comes
    within `min_voice_gap_lu` of the voice ("music too close").
    `path` may then be "" to measure only the stems.

    With from_timeline=True it measures the open timeline instead: start_seconds /
    end_seconds are timeline seconds (default: the whole project), rendered with
    export_range's pipeline (every effect, volume change and the mix) to a temporary WAV
    that is removed afterwards. Times in the answer then count from start_seconds. Without
    it, the file is measured as it is on disk and Final Cut Pro is not involved.
    A mono file is one channel (as BS.1770 and ffmpeg's ebur128 read it), so it reads 3 LU
    below the same signal on both channels of a stereo file.

    Args:
        path: the file to measure (any format AVFoundation decodes: WAV, AIFF, M4A, MP3, MOV,
              MP4...). "" when only the stems are measured.
        start_seconds / end_seconds: measure only this range of the file(s), in file seconds.
        target_lufs: integrated-loudness target (default -14); off target beyond 1 LU.
        voice_path / music_path: the two stems for the voice/music gap (both or neither).
        min_voice_gap_lu: a gap under this many LU is flagged (default 10).
        detail: "summary" (default) or "full" (adds the curves and every flagged range as JSON).
        from_timeline: measure the open timeline's mix over start_seconds..end_seconds
              (path, voice_path and music_path must be empty).
    """
    if detail not in ("summary", "full"):
        return "Error: detail must be \"summary\" or \"full\""
    for name, value in (("start_seconds", start_seconds), ("end_seconds", end_seconds)):
        if value is not None and not _finite(value):
            return f"Error: {name} must be a finite number of seconds"
    if start_seconds is not None and start_seconds < 0:
        return "Error: start_seconds must not be negative"
    if start_seconds is not None and end_seconds is not None and end_seconds <= start_seconds:
        return "Error: end_seconds must be greater than start_seconds"
    if not _finite(target_lufs) or not -70.0 <= target_lufs <= 0.0:
        return "Error: target_lufs must be a number between -70 and 0 (e.g. -14 for YouTube, -23 for EBU R128)"
    if not _finite(min_voice_gap_lu) or not 0.0 <= min_voice_gap_lu <= 60.0:
        return "Error: min_voice_gap_lu must be a number between 0 and 60"
    if from_timeline:
        if (path or "").strip() or (voice_path or "").strip() or (music_path or "").strip():
            return "Error: from_timeline measures the timeline; leave path, voice_path and music_path empty"
        return _measure_timeline(start_seconds, end_seconds, target_lufs, detail)
    path = os.path.expanduser(path.strip()) if isinstance(path, str) else ""
    voice_path = os.path.expanduser(voice_path.strip()) if isinstance(voice_path, str) else ""
    music_path = os.path.expanduser(music_path.strip()) if isinstance(music_path, str) else ""
    if bool(voice_path) != bool(music_path):
        return "Error: pass voice_path and music_path together (two stems of the same range), or neither"
    if not path and not voice_path:
        return "Error: path is empty; pass the audio file to measure (or voice_path and music_path)"
    for name, value in (("path", path), ("voice_path", voice_path), ("music_path", music_path)):
        if value and not os.path.isfile(value):
            return f"Error: {name}: no such file: {value}"
    try:
        data = _measure_file(path, start_seconds=start_seconds, end_seconds=end_seconds,
                             target_lufs=target_lufs, voice_path=voice_path, music_path=music_path,
                             min_voice_gap_lu=min_voice_gap_lu)
    except LoudnessError as exc:
        return f"Error: {exc}"
    try:
        return _loudness_report(data, detail)
    except Exception as exc:  # a rendering bug must never discard a finished measurement
        _LOG.exception("measure_loudness: text rendering failed")
        return f"(summary not rendered: {type(exc).__name__}: {exc}; raw answer follows)\n{json.dumps(data)}"


def _measure_timeline(start_seconds, end_seconds, target_lufs, detail):
    """measure_loudness(from_timeline=True): render the range, measure it, remove it."""
    from .timeline_reads import RangeRenderError, _project_duration, _render_range_audio
    start = float(start_seconds) if start_seconds is not None else 0.0
    end = float(end_seconds) if end_seconds is not None else _project_duration()
    if end is None:
        return "Error: the project's length could not be read; pass end_seconds"
    if end <= start:
        return "Error: end_seconds must be greater than start_seconds"
    try:
        wav, folder, _status = _render_range_audio(start, end)
    except RangeRenderError as exc:
        return f"Error: the timeline range could not be rendered: {exc}"
    try:
        data = _measure_file(wav, target_lufs=target_lufs)
        text = _loudness_report(data, detail)
    except LoudnessError as exc:
        return f"Error: {exc}"
    finally:
        shutil.rmtree(folder, ignore_errors=True)
    return (f"Timeline {start:.3f}s - {end:.3f}s, rendered by Final Cut Pro "
            f"(times below count from {start:.3f}s)\n" + text)
