"""Tools: motion and mix on a clip by handle — keyframes on its transform, opacity, crop
and volume; its audio fades, a flat volume, ducking music under speech, and the Audio
Enhancements. Bridge: keyframes.get / set / clear (Sources/Bridge/SpliceKitServerKeyframes.m),
audio.setFades, audio.setClipVolume, audio.duck, audio.setEnhancements
(Sources/Bridge/SpliceKitServerAudioMix.m)."""

import json

from ..registry import DESTRUCTIVE, READ, splicekit_tool
from ..bridge import _err, _error_text, bridge


PROPERTIES = ("positionX", "positionY", "scale", "scaleX", "scaleY", "rotation", "anchorX", "anchorY",
              "opacity", "cropLeft", "cropRight", "cropTop", "cropBottom", "volume")
_SHOWN_KEYFRAMES = 60


def _json_value(value, name: str, kinds: tuple):
    """Accept the value itself or its JSON text (some MCP clients send arrays as strings)."""
    if value is None or value == "":
        return None
    if isinstance(value, str):
        text = value.strip()
        if not text:
            return None
        try:
            value = json.loads(text)
        except json.JSONDecodeError as e:
            raise ValueError(f"{name} is not valid JSON: {e}")
    if not isinstance(value, kinds):
        raise ValueError(f"{name} must be {' or '.join(k.__name__ for k in kinds)}")
    return value


def _error(r) -> str:
    return f"Error: {_error_text(r.get('error', r)) if isinstance(r, dict) else r}"


def _num(v, places: int = 3) -> str:
    if isinstance(v, bool) or not isinstance(v, (int, float)):
        return "?"
    return f"{v:.{places}f}".rstrip("0").rstrip(".") if places else str(round(v))


def _clip_line(clip) -> str:
    if not isinstance(clip, dict):
        return ""
    return (f"Clip {clip.get('handle', '?')} {json.dumps(clip.get('name', ''), ensure_ascii=False)}"
            f" ({_num(clip.get('start'))}s - {_num(clip.get('end'))}s on the timeline)")


def _undo_line(r: dict) -> str:
    if not r.get("undoName"):
        return ""
    if r.get("undoRegistered") is False:
        return f'Undo: not grouped (Final Cut Pro refused to open "{r["undoName"]}"); check Edit > Undo.'
    return f'One undo step ("{r["undoName"]}"): history_action("undo") reverts it.'


def _property_lines(p: dict) -> list:
    unit = p.get("unit", "")
    keys = p.get("keyframes") or []
    if not keys:
        value = p.get("value")
        now = f" (value {_num(value)} {unit})" if value is not None else ""
        note = f" — {p['note']}" if p.get("note") else ""
        return [f"  {p.get('property')}: no keyframes{now}{note}"]
    lines = [f"  {p.get('property')} ({unit}): {len(keys)} keyframe{'s' if len(keys) != 1 else ''}"]
    for k in keys[:_SHOWN_KEYFRAMES]:
        outside = "  [outside the clip's visible range]" if k.get("outsideClip") else ""
        lines.append(f"    {_num(k.get('time'))}s  {_num(k.get('value'))}  {k.get('interpolation', '')}{outside}")
    if len(keys) > _SHOWN_KEYFRAMES:
        lines.append(f"    ... and {len(keys) - _SHOWN_KEYFRAMES} more")
    return lines


# ============================================================
# Keyframes
# ============================================================

@splicekit_tool("set_keyframes", DESTRUCTIVE, title="Keyframe a clip property")
def set_keyframes(handle: str, property: str, keyframes: list | str, replace: bool = True,
                  dry_run: bool = False) -> str:
    """Animate one of a clip's Video or Audio inspector parameters over time, by handle —
    no selection, no playhead move. One undo step, "Keyframe <property>".

    Example — a slow push-in from 100% to 120% over 2 s on a clip at 10 s:
        set_keyframes("obj_12", "scale", [{"time": 10, "value": 100},
                                          {"time": 12, "value": 120, "interpolation": "smooth"}])

    Args:
        handle: the clip's handle from get_timeline_clips (spine or connected clip).
        property: what to animate, in the units the inspector shows:
            positionX, positionY, anchorX, anchorY — pixels (0,0 = frame centre);
            scale (both axes), scaleX, scaleY — percent (100 = original size);
            rotation — degrees;
            opacity — percent, 0-100;
            cropLeft, cropRight, cropTop, cropBottom — the Crop section's values;
            volume — dB (0 = unchanged, -96 = silent, at most +12).
        keyframes: [{"time": timeline seconds, "value": number, "interpolation": ...}],
            in timeline seconds as get_timeline_clips reports them. Each time is snapped
            to the project's frame grid and must lie inside the clip; two on the same
            frame keep the later one. interpolation shapes the move that LEAVES that
            keyframe: "linear" (default), "smooth" (ease in and out), "ease_in",
            "ease_out", or "hold" (stays at this value until the next keyframe, then
            jumps — written as a second keyframe one frame before the next).
        replace: True (default) removes the property's existing keyframes first, so the
            clip ends up with exactly these; False adds to them.
        dry_run: report the frame-snapped plan; change nothing.

    The answer reads the keyframes back from Final Cut Pro (get_keyframes does too).
    Position and anchor write the X, Y and Z of the point together, so keyframing
    positionX also puts a keyframe on Y at its current value.
    """
    try:
        keys = _json_value(keyframes, "keyframes", (list,))
    except ValueError as e:
        return f"Error: {e}"
    if not keys:
        return "Error: keyframes is empty: pass [{\"time\": seconds, \"value\": number}, ...]"
    params = {"handle": handle, "property": property, "keyframes": keys, "replace": bool(replace)}
    if dry_run:
        params["dryRun"] = True
    r = bridge.call("keyframes.set", **params)
    if _err(r):
        return _error(r)
    prop = r.get("property", property)
    unit = r.get("unit", "")
    planned = r.get("planned") or []
    if r.get("status") == "dry_run":
        lines = [f"DRY RUN — nothing changed. {_clip_line(r.get('clip'))}",
                 f"{prop} ({unit}): {len(planned)} keyframe(s)"
                 + (", replacing the existing ones" if r.get("replace", True) else ", added to the existing ones")]
        for k in planned:
            lines.append(f"  {_num(k.get('time'))}s  {_num(k.get('value'))}  {k.get('interpolation', 'linear')}")
        if r.get("note"):
            lines.append(r["note"])
        return "\n".join(lines)
    lines = [f"{'Keyframed' if r.get('status') == 'ok' else 'Keyframing ' + str(r.get('status', '?'))}: "
             f"{prop} on {_clip_line(r.get('clip'))}",
             f"  written {r.get('keyframesWritten', 0)} of {len(planned)}"
             + (f", {r['holdKeyframesAdded']} hold keyframe(s) added" if r.get("holdKeyframesAdded") else "")
             + (f", {r['keyframesRemoved']} existing removed" if r.get("keyframesRemoved") else "")]
    if r.get("failedTimes"):
        lines.append(f"  failed at: {', '.join(_num(t) + 's' for t in r['failedTimes'])}")
    if r.get("note"):
        lines.append(f"  {r['note']}")
    read_back = r.get("readBack") or []
    if read_back:
        lines.append("Read back:")
        for p in read_back:
            lines.extend(_property_lines(p))
    undo = _undo_line(r)
    if undo:
        lines.append(undo)
    return "\n".join(lines)


@splicekit_tool("get_keyframes", READ, title="Read a clip's keyframes")
def get_keyframes(handle: str, property: str = "") -> str:
    """Every keyframe on a clip, by handle: time (timeline seconds), value (the
    inspector's units: pixels, percent, degrees, dB) and interpolation (linear, smooth,
    ease_in, ease_out).

    Args:
        handle: the clip's handle from get_timeline_clips.
        property: one of positionX, positionY, scale, scaleX, scaleY, rotation, anchorX,
            anchorY, opacity, cropLeft, cropRight, cropTop, cropBottom, volume; empty for
            every property that has keyframes ("scale" reports scaleX and scaleY).
    """
    params = {"handle": handle}
    if property:
        params["property"] = property
    r = bridge.call("keyframes.get", **params)
    if _err(r):
        return _error(r)
    props = r.get("properties") or []
    lines = [_clip_line(r.get("clip"))]
    if not props:
        lines.append("  No keyframes on this clip." if not property else f"  {property}: no keyframes")
    for p in props:
        lines.extend(_property_lines(p))
    return "\n".join(line for line in lines if line)


@splicekit_tool("clear_keyframes", DESTRUCTIVE, title="Clear a clip's keyframes")
def clear_keyframes(handle: str, property: str) -> str:
    """Remove the keyframes of one property (or "all") on a clip, by handle. The
    parameter keeps one value from then on. One undo step ("Clear <property> Keyframes").

    Args:
        handle: the clip's handle from get_timeline_clips.
        property: one of positionX, positionY, scale, scaleX, scaleY, rotation, anchorX,
            anchorY, opacity, cropLeft, cropRight, cropTop, cropBottom, volume — or "all".
    """
    r = bridge.call("keyframes.clear", handle=handle, property=property)
    if _err(r):
        return _error(r)
    removed = r.get("keyframesRemoved", 0)
    lines = [f"Cleared {removed} keyframe{'s' if removed != 1 else ''} ({r.get('property', property)}) on "
             f"{_clip_line(r.get('clip'))}"]
    for c in r.get("cleared") or []:
        lines.append(f"  {c.get('property')}: {c.get('keyframesRemoved', 0)} removed" + ("" if c.get("ok", True) else " (FAILED)"))
    after = r.get("after") or []
    if after:
        lines.append("Now:")
        for p in after:
            lines.extend(_property_lines(p))
    if r.get("note") and not removed:
        lines.append(r["note"])
    undo = _undo_line(r)
    if undo:
        lines.append(undo)
    return "\n".join(lines)


# ============================================================
# Audio: volume, fades, ducking, enhancements
# ============================================================

@splicekit_tool("set_clip_volume", DESTRUCTIVE, title="Set a clip's volume")
def set_clip_volume(handle: str, db: float, dry_run: bool = False) -> str:
    """Set a clip's volume to one flat level in dB, by handle — the Audio inspector's
    Volume. Its volume keyframes are removed, so the level is the same for the whole
    clip. One undo step ("Set Volume").

    For a relative change of the selection use direct_timeline_action("changeAudioVolume");
    for a fader on a channel handle, mixer_set_volume; to animate the level, set_keyframes
    with property "volume".

    Args:
        handle: the clip's handle from get_timeline_clips.
        db: the level in dB: 0 = as recorded, -6 = half amplitude, -96 or lower = silent,
            at most +12.
        dry_run: report the current and requested levels; change nothing.
    """
    params = {"handle": handle, "db": db}
    if dry_run:
        params["dryRun"] = True
    r = bridge.call("audio.setClipVolume", **params)
    if _err(r):
        return _error(r)
    name = json.dumps(r.get("name", ""), ensure_ascii=False)
    if r.get("status") == "dry_run":
        return (f"DRY RUN — nothing changed. {r.get('handle', handle)} {name}: {_num(r.get('beforeDb'), 2)} dB -> "
                f"{_num(r.get('requestedDb'), 2)} dB" + (f"\n{r['note']}" if r.get("note") else ""))
    lines = [f"Volume {'set' if r.get('status') == 'ok' else str(r.get('status', '?'))}: {r.get('handle', handle)} {name} "
             f"{_num(r.get('beforeDb'), 2)} dB -> {_num(r.get('afterDb'), 2)} dB"]
    if r.get("keyframesRemoved"):
        lines.append(f"  {r['keyframesRemoved']} volume keyframe(s) removed")
    undo = _undo_line(r)
    if undo:
        lines.append(undo)
    return "\n".join(lines)


@splicekit_tool("set_audio_fades", DESTRUCTIVE, title="Set a clip's audio fades")
def set_audio_fades(handle: str, fade_in_seconds: float | None = None, fade_out_seconds: float | None = None,
                    dry_run: bool = False) -> str:
    """Set the audio fade-in and/or fade-out of a clip, by handle — the fade handles at
    the ends of its audio, as Modify > Adjust Audio Fades sets them. One undo step
    ("Audio Fades").

    Args:
        handle: the clip's handle from get_timeline_clips.
        fade_in_seconds: fade-in length; 0 removes the fade-in; leave out to keep it.
        fade_out_seconds: fade-out length; 0 removes the fade-out; leave out to keep it.
            Together they must fit in the clip.
        dry_run: report the current fades; change nothing.
    """
    params = {"handle": handle}
    if fade_in_seconds is not None:
        params["fadeIn"] = fade_in_seconds
    if fade_out_seconds is not None:
        params["fadeOut"] = fade_out_seconds
    if len(params) == 1:
        return "Error: pass fade_in_seconds and/or fade_out_seconds (0 removes that fade)"
    if dry_run:
        params["dryRun"] = True
    r = bridge.call("audio.setFades", **params)
    if _err(r):
        return _error(r)
    before = r.get("before") or {}
    name = json.dumps(r.get("name", ""), ensure_ascii=False)
    if r.get("status") == "dry_run":
        return (f"DRY RUN — nothing changed. {r.get('handle', handle)} {name}: fade in {_num(before.get('fadeIn'))}s, "
                f"fade out {_num(before.get('fadeOut'))}s now (clip {_num(r.get('clipDuration'))}s)")
    after = r.get("after") or {}
    lines = [f"Audio fades {'set' if r.get('status') == 'ok' else str(r.get('status', '?'))}: {r.get('handle', handle)} {name}",
             f"  fade in  {_num(before.get('fadeIn'))}s -> {_num(after.get('fadeIn'))}s",
             f"  fade out {_num(before.get('fadeOut'))}s -> {_num(after.get('fadeOut'))}s"]
    for e in r.get("errors") or []:
        lines.append(f"  error: {e}")
    undo = _undo_line(r)
    if undo:
        lines.append(undo)
    return "\n".join(lines)


@splicekit_tool("duck_audio", DESTRUCTIVE, title="Duck music under speech")
def duck_audio(target_handles: list | str | None = None, target_role: str = "music",
               under: str = "dialogue", amount_db: float = -12.0, fade_seconds: float = 0.3,
               padding_seconds: float = 0.15, under_handles: list | str | None = None,
               source: str = "auto", threshold_db: float = -40.0, min_gap_seconds: float = 0.5,
               speech_ranges: list | str | None = None, dry_run: bool = False) -> str:
    """Lower music (or any clips) while someone speaks, with volume keyframes on those
    clips: a ramp down of fade_seconds before each stretch of speech, held through it,
    and a ramp back up after. The whole duck is one undo step ("Duck Audio").

    Where the speech is: speech_ranges when given; else the timeline transcript's words
    inside the speech clips when a transcript is ready (open_transcript); else the speech
    clips' own audio levels (slices louder than threshold_db). Speech closer together
    than min_gap_seconds (or two fades) stays ducked between.

    Args:
        target_handles: the clips to lower (handles from get_timeline_clips). Empty: every
            clip whose audio role starts with target_role.
        target_role: audio role of the clips to lower when target_handles is empty
            (default "music").
        under: audio role of the speech clips (default "dialogue").
        amount_db: how far to lower, negative dB (default -12). Each clip is lowered from
            its own current level, so existing volume moves are kept.
        fade_seconds: ramp length down and up (default 0.3).
        padding_seconds: added before and after each stretch of speech (default 0.15).
        under_handles: the speech clips by handle, instead of by role.
        source: "auto", "transcript" or "levels" (see above).
        threshold_db: RMS level that counts as speech with the levels source (default -40).
        min_gap_seconds: shorter pauses stay ducked (default 0.5).
        speech_ranges: [[start, end], ...] in timeline seconds, instead of detecting speech.
        dry_run: report the speech ranges and the keyframes each clip would get; change nothing.
    """
    try:
        targets = _json_value(target_handles, "target_handles", (list,)) or []
        speakers = _json_value(under_handles, "under_handles", (list,)) or []
        ranges = _json_value(speech_ranges, "speech_ranges", (list,))
    except ValueError as e:
        return f"Error: {e}"
    params = {"amountDb": amount_db, "fadeSeconds": fade_seconds, "paddingSeconds": padding_seconds,
              "minGapSeconds": min_gap_seconds, "thresholdDb": threshold_db, "source": source,
              "underRole": under, "targetRole": target_role}
    if targets:
        params["targetHandles"] = targets
    if speakers:
        params["underHandles"] = speakers
    if ranges is not None:
        params["speechRanges"] = ranges
    if dry_run:
        params["dryRun"] = True
    r = bridge.call("audio.duck", params, timeout=600.0)
    if _err(r):
        return _error(r)
    ranges_out = r.get("speechRanges") or []
    count = r.get("speechRangeCount", len(ranges_out))
    head = "DRY RUN — nothing changed. " if r.get("status") == "dry_run" else ""
    lines = [f"{head}Speech from {r.get('speechSource', '?')}: {count} range{'s' if count != 1 else ''}"
             + (f" (speech clips: {', '.join(r['speechClips'])})" if r.get("speechClips") else "")]
    for s, e in [x for x in ranges_out if isinstance(x, list) and len(x) == 2][:20]:
        lines.append(f"  {_num(s)}s - {_num(e)}s")
    if count > 20:
        lines.append(f"  ... and {count - 20} more")
    for t in r.get("targets") or []:
        keys = t.get("keyframes") or []
        written = f", {t['keyframesWritten']} written" if "keyframesWritten" in t else ""
        line = (f"Target {t.get('handle')} {json.dumps(t.get('name', ''), ensure_ascii=False)}"
                f" [{t.get('role', '')}]: {len(t.get('duckedRanges') or [])} ducked range(s), {len(keys)} keyframe(s){written}")
        if t.get("error"):
            line += f" — error: {t['error']}"
        lines.append(line)
        for k in keys[:12]:
            lines.append(f"    {_num(k.get('time'))}s  {_num(k.get('db'), 2)} dB  ({k.get('kind', '')})")
        if len(keys) > 12:
            lines.append(f"    ... and {len(keys) - 12} more")
    for n in (r.get("notes") or []) + ([r["note"]] if r.get("note") else []):
        lines.append(n)
    undo = _undo_line(r)
    if undo:
        lines.append(undo)
    return "\n".join(lines)


def _enh_line(label: str, state: dict) -> str:
    if not isinstance(state, dict):
        return f"  {label}: ?"
    on = "on" if state.get("enabled") else "off"
    detail = []
    if state.get("amount") is not None:
        detail.append(f"amount {state['amount']}%")
    if state.get("uniformity") is not None:
        detail.append(f"uniformity {state['uniformity']}%")
    if state.get("frequency"):
        detail.append(str(state["frequency"]))
    return f"  {label}: {on}" + (f" ({', '.join(detail)})" if detail else "")


def _enh_block(state: dict) -> list:
    if not isinstance(state, dict):
        return []
    lines = [_enh_line("Loudness", state.get("loudness")), _enh_line("Noise removal", state.get("noiseRemoval")),
             _enh_line("Voice isolation", state.get("voiceIsolation")), _enh_line("Hum removal", state.get("humRemoval"))]
    if state.get("analyzing"):
        lines.append("  (Final Cut Pro is analysing the audio)")
    return lines


@splicekit_tool("set_audio_enhancements", DESTRUCTIVE, title="Set a clip's audio enhancements")
def set_audio_enhancements(handle: str, loudness: float | str | bool | None = None,
                           loudness_uniformity: float | None = None,
                           noise_removal: float | str | bool | None = None,
                           voice_isolation: float | str | bool | None = None,
                           hum_removal: str | None = None, dry_run: bool = False) -> str:
    """Read or set a clip's Audio Enhancements (the Audio inspector's section), by handle.
    With nothing to change it reports the current settings. One undo step
    ("Audio Enhancements").

    Each cleanup takes a percent 0-100 (on, at that amount), true / "on" (on, amount
    kept) or "off". Leave one out to keep it as it is.

    Args:
        handle: the clip's handle from get_timeline_clips.
        loudness: Loudness Amount, percent.
        loudness_uniformity: Loudness Uniformity, percent (turns loudness on).
        noise_removal: Noise Removal amount, percent.
        voice_isolation: Voice Isolation amount, percent.
        hum_removal: "off", "50Hz" or "60Hz".
        dry_run: report the current settings and what would be set; change nothing.

    Turning on a cleanup the clip has not been analysed for starts Final Cut Pro's
    analysis first, as the inspector does; the answer says so.
    """
    params = {"handle": handle}
    for key, value in (("loudness", loudness), ("loudnessUniformity", loudness_uniformity),
                       ("noiseRemoval", noise_removal), ("voiceIsolation", voice_isolation),
                       ("humRemoval", hum_removal)):
        if value is not None and value != "":
            params[key] = value
    if dry_run:
        params["dryRun"] = True
    r = bridge.call("audio.setEnhancements", **params)
    if _err(r):
        return _error(r)
    name = json.dumps(r.get("name", ""), ensure_ascii=False)
    status = r.get("status")
    if "after" not in r:
        head = "DRY RUN — nothing changed. " if status == "dry_run" else ""
        lines = [f"{head}Audio Enhancements of {r.get('handle', handle)} {name}:"] + _enh_block(r.get("before"))
        requested = r.get("requested")
        if isinstance(requested, dict) and requested:
            lines.append("Would set:")
            for key, label in (("loudness", "Loudness"), ("noiseRemoval", "Noise removal"),
                               ("voiceIsolation", "Voice isolation")):
                ask = requested.get(key)
                if isinstance(ask, dict):
                    amount = f" ({ask['percent']}%)" if ask.get("percent") is not None else ""
                    lines.append(f"  {label}: {'on' if ask.get('enabled') else 'off'}{amount}")
            if requested.get("loudnessUniformity") is not None:
                lines.append(f"  Loudness uniformity: {requested['loudnessUniformity']}%")
            if requested.get("humRemoval"):
                lines.append(f"  Hum removal: {requested['humRemoval']}")
        return "\n".join(lines)
    lines = [f"Audio Enhancements {'set' if status == 'ok' else str(status)}: {r.get('handle', handle)} {name}",
             "Before:"] + _enh_block(r.get("before")) + ["After:"] + _enh_block(r.get("after"))
    if r.get("analysisStarted"):
        lines.append("Final Cut Pro started analysing the clip's audio for the cleanup.")
    for e in r.get("errors") or []:
        lines.append(f"  error: {e}")
    undo = _undo_line(r)
    if undo:
        lines.append(undo)
    return "\n".join(lines)
