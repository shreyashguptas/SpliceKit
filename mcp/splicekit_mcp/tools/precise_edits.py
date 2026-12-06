"""Tools: precise edits by handle -- roll, slip, slide, freeze frame, speed ramp,
compound clips and multicam angles.

Each edit is one undo step (or joins the step begin_edit opened) and, where it
changes clip ranges, takes dry_run to report the plan first. The trims go through
Final Cut Pro's own trim operation with its Roll / Slip / Slide commands, and are
checked against FCP's own limit (media handles, neighbouring clips) before anything
changes.
"""

from ..registry import DESTRUCTIVE, READ, splicekit_tool
from ..bridge import _err, _error_text, bridge
from .edit import _parse_handle_list, _trim_range_line


def _num(r, key, default=0.0):
    v = r.get(key, default) if isinstance(r, dict) else default
    return v if isinstance(v, (int, float)) else default


def _handles_text(h) -> str:
    """Media handles {head, tail} as text."""
    if not isinstance(h, dict):
        return ""
    return f"media handles: {_num(h, 'head'):.3f}s head, {_num(h, 'tail'):.3f}s tail"


def _undo_lines(r) -> list:
    if r.get("undoStepError"):
        return [f"  undo step '{r.get('undoStep', 'Edit')}' could not be closed cleanly: {r['undoStepError']} "
                "-- check Edit > Undo before relying on it"]
    if r.get("undoStep"):
        note = f" ({r['undoStepNote']})" if r.get("undoStepNote") else ""
        return [f"  undo step: {r['undoStep']}{note}"]
    if r.get("undoStepNote"):
        return [f"  undo step: none -- {r['undoStepNote']}"]
    return []


def _tail_lines(r) -> list:
    lines = []
    for key in ("error", "warning", "note", "lengthError"):
        if r.get(key):
            lines.append(f"  {key if key != 'lengthError' else 'length error'}: {r[key]}")
    if r.get("fcpLimitChecked") is False:
        lines.append("  note: Final Cut Pro's own limit check was not available; SpliceKit checked the media handles only")
    return lines


def _refusal(r) -> str | None:
    """A validation refusal (no status) renders as one error with what context came back."""
    if not (_err(r) and "status" not in r):
        return None
    lines = [f"Error: {_error_text(r.get('error', r))}"]
    for key, label in (("left", "left clip"), ("right", "right clip"), ("previous", "previous clip"),
                       ("next", "next clip")):
        side = r.get(key)
        if isinstance(side, dict):
            lines.append(f"  {label}: '{side.get('name', '')}' ({side.get('handle', '?')})"
                         + (f", {_handles_text(side.get('mediaHandles'))}" if side.get("mediaHandles") else ""))
    if r.get("mediaHandles"):
        lines.append(f"  {_handles_text(r['mediaHandles'])}")
    if "fcpAllowedDelta" in r:
        lines.append(f"  Final Cut Pro allows: {_num(r, 'fcpAllowedDelta'):+.3f}s")
    if r.get("before"):
        lines.append(_trim_range_line("current:", r["before"]))
    return "\n".join(lines)


def _delta_line(r) -> str:
    d = _num(r, "deltaSeconds")
    frames = f", {r['deltaFrames']} frame(s)" if "deltaFrames" in r else ""
    return f"  delta: {d:+.3f}s{frames}"


# ============================================================
# Roll / slip / slide
# ============================================================

@splicekit_tool("roll_edit", DESTRUCTIVE)
def roll_edit(handle: str, edge: str, delta_seconds: float | None = None,
              to_seconds: float | None = None, dry_run: bool = False) -> str:
    """Roll one edit point by handle, to an exact time (FCP's Roll edit, Trim tool on an edit point).

    The edit point between the clip and its neighbour moves: one clip gets longer by
    exactly what the other loses, so the project's duration and every other clip stay
    where they are. Rolling a clip's "end" moves the edit to its next clip; "start"
    moves the edit to its previous clip.

    Args:
        handle: the clip's handle from get_timeline_clips() (e.g. "obj_12").
        edge: "start" (the edit with the previous clip) or "end" (with the next clip).
        delta_seconds: move the edit point by this many seconds (+ later, - earlier).
        to_seconds: or, the absolute timeline time the edit point should be at.
                    Give exactly one of delta_seconds / to_seconds.
        dry_run: True reports both clips' before/projected ranges and their media
                 handles, and checks Final Cut Pro's limit, without changing anything.

    Refused, with nothing changed: a move one of the two clips has no media for (the
    error gives each clip's media handles, head and tail seconds, and what FCP allows),
    an edit with no clip on the other side, a transition on the edit point, or a clip
    that would become shorter than one frame. Snapped to whole frames. One undo step
    ("Roll"); undo with history_action("undo").
    """
    edge_l = (edge or "").strip().lower()
    if edge_l not in ("start", "end"):
        return 'Error: edge must be "start" or "end"'
    if (delta_seconds is None) == (to_seconds is None):
        return "Error: give exactly one of delta_seconds or to_seconds"
    if not handle:
        return "Error: handle is required (get it from get_timeline_clips())"
    params = {"handle": handle, "edge": edge_l, "dryRun": bool(dry_run)}
    if delta_seconds is not None:
        params["deltaSeconds"] = float(delta_seconds)
    else:
        params["toSeconds"] = float(to_seconds)
    r = bridge.call("timeline.rollEdit", **params)
    refused = _refusal(r)
    if refused:
        return refused

    left, right = r.get("left") or {}, r.get("right") or {}
    head = (f"edit point between '{left.get('name', '?')}' ({left.get('handle', '?')}) and "
            f"'{right.get('name', '?')}' ({right.get('handle', '?')})")
    if r.get("dryRun"):
        lines = [f"DRY RUN -- roll of the {head}", _delta_line(r),
                 f"  edit point: {_num(r, 'editPointBefore'):.3f}s -> {_num(r, 'editPointProjected'):.3f}s"]
    else:
        status = r.get("status", "?")
        lines = [f"Roll {'OK' if status == 'ok' else 'FAILED'} -- {head}",
                 f"  requested: {_num(r, 'requestedDelta'):+.3f}s, applied: {_num(r, 'appliedDelta'):+.3f}s",
                 f"  edit point: {_num(r, 'editPointBefore'):.3f}s -> {_num(r, 'editPointAfter', _num(r, 'editPointBefore')):.3f}s"]
    for label, side in (("left ", left), ("right", right)):
        lines.append(_trim_range_line(f"{label} before:   ", side.get("before")))
        lines.append(_trim_range_line(f"{label} {'projected:' if r.get('dryRun') else 'after:    '}",
                                      side.get("projected") if r.get("dryRun") else side.get("after")))
        if side.get("mediaHandles"):
            lines.append(f"  {label} {_handles_text(side['mediaHandles'])}")
    lines += _tail_lines(r)
    if r.get("dryRun"):
        lines.append("  Roll edit: the two clips' total length stays the same; nothing else moves. Nothing was changed.")
    else:
        lines += _undo_lines(r)
    return "\n".join(lines)


@splicekit_tool("slip_clip", DESTRUCTIVE)
def slip_clip(handle: str, delta_seconds: float, dry_run: bool = False) -> str:
    """Slip a clip by handle: show a different part of its media in the same place (FCP's Slip edit).

    The clip keeps its position and duration on the timeline; its start and end
    points in the source media both move by delta_seconds. Positive shows later
    material (the source range moves later), negative shows earlier material.
    No other storyline clip moves; clips connected to this one stay attached to the
    same frames of its media, so they move by -delta_seconds on the timeline (as in
    Final Cut Pro's own Slip).

    Args:
        handle: the clip's handle from get_timeline_clips().
        delta_seconds: how far to move the source range, in seconds (+ later media).
        dry_run: True reports the source range before/projected and the media
                 handles, and checks Final Cut Pro's limit, without changing anything.

    Refused when the clip does not have that much media beyond its end (positive) or
    before its start (negative): the error gives the head and tail seconds available.
    Snapped to whole frames. One undo step ("Slip").
    """
    if not handle:
        return "Error: handle is required (get it from get_timeline_clips())"
    if delta_seconds is None:
        return "Error: delta_seconds is required"
    r = bridge.call("timeline.slipClip", handle=handle, deltaSeconds=float(delta_seconds), dryRun=bool(dry_run))
    refused = _refusal(r)
    if refused:
        return refused
    label = f"'{r.get('name', '')}' ({r.get('handle', handle)})"
    if r.get("dryRun"):
        lines = [f"DRY RUN -- slip of {label}", _delta_line(r) + " (+ shows later media)",
                 _trim_range_line("source before:   ", r.get("sourceBefore")),
                 _trim_range_line("source projected:", r.get("sourceProjected")),
                 _trim_range_line("timeline (stays):", r.get("timelineRange"))]
    else:
        status = r.get("status", "?")
        lines = [f"Slip {'OK' if status == 'ok' else 'FAILED'} -- {label}",
                 f"  requested: {_num(r, 'requestedDelta'):+.3f}s, applied: {_num(r, 'appliedDelta'):+.3f}s",
                 _trim_range_line("source before:", r.get("sourceBefore")),
                 _trim_range_line("source after: ", r.get("sourceAfter")),
                 _trim_range_line("timeline:     ", r.get("timelineRangeAfter") or r.get("timelineRange"))]
    if r.get("mediaHandles"):
        lines.append(f"  {_handles_text(r['mediaHandles'])} (before the slip)")
    lines += _tail_lines(r)
    lines += ["  Nothing was changed."] if r.get("dryRun") else _undo_lines(r)
    return "\n".join(lines)


@splicekit_tool("slide_clip", DESTRUCTIVE)
def slide_clip(handle: str, delta_seconds: float, dry_run: bool = False) -> str:
    """Slide a clip by handle between its neighbours (FCP's Slide edit, primary storyline).

    The clip keeps its content and duration and moves along the timeline by
    delta_seconds; the previous clip's end and the next clip's start adjust to fill
    the space, so the project's duration and every other clip stay where they are.

    Args:
        handle: a primary-storyline clip's handle from get_timeline_clips().
        delta_seconds: how far to move the clip (+ later, - earlier).
        dry_run: True reports the clip's and both neighbours' before/projected
                 ranges with their media handles, without changing anything.

    Refused when there is no clip on both sides, a transition touches the clip, the
    previous clip lacks media to get longer (sliding later) or the next clip does
    (sliding earlier), or a neighbour would become shorter than one frame; the error
    gives the neighbours' media handles. Snapped to whole frames. One undo step ("Slide").
    """
    if not handle:
        return "Error: handle is required (get it from get_timeline_clips())"
    if delta_seconds is None:
        return "Error: delta_seconds is required"
    r = bridge.call("timeline.slideClip", handle=handle, deltaSeconds=float(delta_seconds), dryRun=bool(dry_run))
    refused = _refusal(r)
    if refused:
        return refused
    label = f"'{r.get('name', '')}' ({r.get('handle', handle)})"
    dry = bool(r.get("dryRun"))
    if dry:
        lines = [f"DRY RUN -- slide of {label}", _delta_line(r),
                 _trim_range_line("clip before:   ", r.get("before")),
                 _trim_range_line("clip projected:", r.get("projected"))]
    else:
        status = r.get("status", "?")
        lines = [f"Slide {'OK' if status == 'ok' else 'FAILED'} -- {label}",
                 f"  requested: {_num(r, 'requestedDelta'):+.3f}s, applied: {_num(r, 'appliedDelta'):+.3f}s",
                 _trim_range_line("clip before:", r.get("before")),
                 _trim_range_line("clip after: ", r.get("after"))]
    for key in ("previous", "next"):
        side = r.get(key)
        if not isinstance(side, dict):
            continue
        rng = side.get("projected") if dry else side.get("after")
        lines.append(f"  {key}: '{side.get('name', '')}' ({side.get('handle', '?')})"
                     + (f", {_handles_text(side['mediaHandles'])}" if side.get("mediaHandles") else ""))
        lines.append(_trim_range_line("    before:", side.get("before")))
        lines.append(_trim_range_line("    projected:" if dry else "    after: ", rng))
    lines += _tail_lines(r)
    lines += ["  Nothing was changed."] if dry else _undo_lines(r)
    return "\n".join(lines)


# ============================================================
# Freeze frame, speed ramp
# ============================================================

@splicekit_tool("freeze_frame", DESTRUCTIVE)
def freeze_frame(handle: str = "", at_seconds: float | None = None,
                 duration_seconds: float = 2.0, dry_run: bool = False) -> str:
    """Add a freeze frame of a clip at an exact time, with an exact length (FCP: Add Freeze Frame).

    The frame at at_seconds is held for duration_seconds: on the primary storyline
    the clip is cut there and the freeze frame inserted in place of that frame (the
    clip resumes on the next frame, as Final Cut Pro's own Add Freeze Frame does, so
    later clips ripple later by duration_seconds minus one frame);
    FCP adds it with its default length (Editing settings), which is then trimmed to
    duration_seconds. No selection or playhead move is needed.

    Args:
        handle: the clip's handle from get_timeline_clips(). Empty: the
                primary-storyline clip at at_seconds (or at the playhead).
        at_seconds: timeline time of the frame to hold, snapped down to a frame.
                    Omit to use the playhead (which must be over the clip).
        duration_seconds: length of the freeze frame (default 2.0), snapped to frames.
        dry_run: True checks the time and FCP's feasibility without adding anything.

    Returns the freeze frame's handle and range. One undo step ("Freeze Frame").
    For a hold that keeps playing the clip around it use
    direct_timeline_action("retimeHoldPreset", duration=...) instead.
    """
    if duration_seconds is None or duration_seconds <= 0:
        return "Error: duration_seconds must be > 0"
    if at_seconds is not None and at_seconds < 0:
        return "Error: at_seconds must be >= 0"
    params = {"durationSeconds": float(duration_seconds), "dryRun": bool(dry_run)}
    if handle:
        params["handle"] = handle
    if at_seconds is not None:
        params["atSeconds"] = float(at_seconds)
    r = bridge.call("timeline.freezeFrame", **params)
    refused = _refusal(r)
    if refused:
        return refused
    label = f"'{r.get('name', '')}' ({r.get('handle', handle or '?')})"
    if r.get("dryRun"):
        lines = [f"DRY RUN -- freeze frame of {label}",
                 f"  frame at: {_num(r, 'atSeconds'):.3f}s, length: {_num(r, 'durationSeconds'):.3f}s",
                 _trim_range_line("clip:", r.get("clipRange"))]
        if "fcpCanFreeze" in r:
            lines.append(f"  Final Cut Pro can freeze here: {'yes' if r['fcpCanFreeze'] else 'no'}")
        lines.append("  Nothing was changed.")
        return "\n".join(lines)
    status = r.get("status", "?")
    lines = [f"Freeze frame {'OK' if status == 'ok' else 'FAILED'} -- {label}",
             f"  frame at: {_num(r, 'atSeconds'):.3f}s, length asked: {_num(r, 'durationSeconds'):.3f}s"]
    if r.get("freezeHandle"):
        lines.append(f"  freeze frame: {r['freezeHandle']}")
    if r.get("freezeRange"):
        lines.append(_trim_range_line("range:", r["freezeRange"]))
    if "fcpDefaultDuration" in r:
        lines.append(f"  Final Cut Pro's default length was {_num(r, 'fcpDefaultDuration'):.3f}s")
    lines += _tail_lines(r)
    lines += _undo_lines(r)
    return "\n".join(lines)


@splicekit_tool("speed_ramp", DESTRUCTIVE)
def speed_ramp(handle: str, from_rate: float, to_rate: float, steps: int = 5,
               ripple: bool = True, dry_run: bool = False) -> str:
    """Ramp a clip's speed from one exact rate to another, by handle (FCP: custom speed segments).

    The clip is divided into `steps` equal parts of its current content, each set to a
    constant speed stepping evenly from from_rate to to_rate (1.0 = 100%, 0.5 = 50%,
    2.0 = 200%); FCP adds its speed transitions between them. E.g. from_rate=1.0,
    to_rate=0.25, steps=4 plays 100%, 75%, 50%, 25%.

    Args:
        handle: the clip's handle from get_timeline_clips().
        from_rate: speed at the start, 0.02-20 (1.0 = normal).
        to_rate: speed at the end, 0.02-20.
        steps: number of constant-speed segments, 2-20 (default 5).
        ripple: True (default) the clip's length changes and later clips move, as
                FCP's Custom Speed with Ripple on; False keeps the clip's length.
        dry_run: True reports each step's rate, content and projected length.

    The clip must be at one constant speed first (reset a variable, reversed or held
    clip with timeline_destructive_action("retimeNormal")). For a ramp to or from a stop
    over the whole clip use direct_timeline_action("retimeSpeedRamp", to_zero=True); for
    one constant speed, direct_timeline_action("retimeSetRate", rate=...). One undo step
    ("Speed Ramp").
    """
    if not handle:
        return "Error: handle is required (get it from get_timeline_clips())"
    for label, v in (("from_rate", from_rate), ("to_rate", to_rate)):
        if v is None or not (0.02 <= float(v) <= 20):
            return f"Error: {label} must be between 0.02 and 20 (1.0 = 100% speed)"
    if steps is None or not (2 <= int(steps) <= 20):
        return "Error: steps must be between 2 and 20"
    r = bridge.call("timeline.speedRamp", handle=handle, fromRate=float(from_rate), toRate=float(to_rate),
                    steps=int(steps), ripple=bool(ripple), dryRun=bool(dry_run))
    refused = _refusal(r)
    if refused:
        return refused
    label = f"'{r.get('name', '')}' ({r.get('handle', handle)})"
    head = f"{_num(r, 'fromRate', from_rate) * 100:.0f}% -> {_num(r, 'toRate', to_rate) * 100:.0f}% in {r.get('steps', steps)} steps"
    if r.get("dryRun"):
        lines = [f"DRY RUN -- speed ramp of {label}: {head}"]
    else:
        status = r.get("status", "?")
        lines = [f"Speed ramp {'OK' if status == 'ok' else 'FAILED'} -- {label}: {head}"]
    if "currentRate" in r:
        lines.append(f"  current speed: {_num(r, 'currentRate') * 100:.0f}%")
    for step in r.get("plan") or []:
        if isinstance(step, dict):
            lines.append(f"  step {step.get('step', '?')}: {_num(step, 'rate') * 100:.1f}% "
                         f"for {_num(step, 'localDuration'):.3f}s of content -> {_num(step, 'projectedDuration'):.3f}s")
    if r.get("before"):
        lines.append(_trim_range_line("before:", r["before"]))
    if "projectedDuration" in r:
        lines.append(f"  projected length: {_num(r, 'projectedDuration'):.3f}s")
    if not r.get("dryRun"):
        if r.get("after"):
            lines.append(_trim_range_line("after: ", r["after"]))
        if "stepsApplied" in r:
            lines.append(f"  steps applied: {r['stepsApplied']}")
        if r.get("newHandle"):
            lines.append(f"  the ramped clip's handle is now {r['newHandle']}")
    lines += _tail_lines(r)
    lines += ["  Nothing was changed."] if r.get("dryRun") else _undo_lines(r)
    return "\n".join(lines)


# ============================================================
# Compound clips, multicam
# ============================================================

@splicekit_tool("create_compound_clip", DESTRUCTIVE)
def create_compound_clip(handles: list[str] | str, name: str = "") -> str:
    """Combine clips into one compound clip, by handle (FCP: File > New > Compound Clip).

    The clips (and the clips connected to them) are replaced on the timeline by one
    compound clip in the same place. No selection is needed.

    Args:
        handles: the clips' handles from get_timeline_clips(): a list, a JSON array
                 string, or a comma-separated string.
        name: the compound clip's name (default: FCP's "Compound Clip N").

    Returns the new compound clip's handle, name and range. One undo step
    ("Create Compound Clip"). Open one with select_clips([handle]) then
    timeline_edit_action("openClip"); break it apart with
    direct_timeline_action("breakApartClipItems", handles=[handle]). For a multicam
    clip from browser clips use timeline_edit_action("createMulticamClip").
    """
    try:
        handle_list = _parse_handle_list(handles)
    except ValueError as e:
        return f"Error: {e}"
    if not handle_list:
        return "Error: handles is required: the clips to combine (from get_timeline_clips())"
    params = {"handles": handle_list}
    if name and name.strip():
        params["name"] = name.strip()
    r = bridge.call("timeline.createCompoundClip", **params)
    if _err(r):
        lines = [f"Error: {_error_text(r.get('error', r))}"]
        for row in r.get("rejected") or []:
            if isinstance(row, dict):
                lines.append(f"  {row.get('handle', '?')}: {row.get('reason', '')}")
        return "\n".join(lines)
    rows = r.get("compoundClips") or []
    lines = [f"Compound clip created from {r.get('clipsCombined', len(handle_list))} clip(s)"]
    for row in rows:
        if not isinstance(row, dict):
            continue
        line = f"  '{row.get('name', '')}' ({row.get('handle', '?')})"
        rng = row.get("range")
        if isinstance(rng, dict):
            line += f" {_num(rng, 'start'):.3f}s - {_num(rng, 'end'):.3f}s"
        lines.append(line)
    lines += _tail_lines(r)
    lines += _undo_lines(r)
    return "\n".join(lines)


def _angle_name(a) -> str:
    if not isinstance(a, dict):
        return "?"
    return f"'{a.get('name', '')}'" + (f" [{a['angleID']}]" if a.get("angleID") else "")


@splicekit_tool("list_multicam_angles", READ)
def list_multicam_angles(handle: str) -> str:
    """List a multicam clip's angles and which are active, by handle.

    Args:
        handle: the multicam clip's handle from get_timeline_clips().

    Returns each angle's number (1-based, the order in the Angle Viewer), its angle ID
    and name, and the active video and audio angles. Pass any of these to
    set_multicam_angle(). Read-only.
    """
    if not handle:
        return "Error: handle is required (get it from get_timeline_clips())"
    r = bridge.call("timeline.listMulticamAngles", handle=handle)
    if _err(r):
        return f"Error: {_error_text(r.get('error', r))}"
    angles = r.get("angles") or []
    lines = [f"Multicam clip '{r.get('name', '')}' ({r.get('handle', handle)}): "
             f"{r.get('angleCount', len(angles))} angle(s)"]
    for a in angles:
        if isinstance(a, dict):
            lines.append(f"  {a.get('index', '?')}. {_angle_name(a)}")
    active = r.get("active") or {}
    if isinstance(active, dict) and (active.get("video") or active.get("audio")):
        lines.append(f"  active video: {_angle_name(active.get('video')) if active.get('video') else 'none'}")
        audio = active.get("audio") or []
        lines.append("  active audio: " + (", ".join(_angle_name(a) for a in audio) if audio else "none"))
    return "\n".join(lines)


@splicekit_tool("set_multicam_angle", DESTRUCTIVE)
def set_multicam_angle(handle: str, angle: str | int, at_seconds: float | None = None,
                       video: bool = True, audio: bool = True) -> str:
    """Switch a multicam clip's active angle, by handle (FCP: Switch / Cut and Switch).

    Without at_seconds the whole clip switches to the angle. With at_seconds the clip
    is cut there and the part from that time on switches (FCP's Cut and Switch); at
    the clip's own start the whole clip switches.

    Args:
        handle: the multicam clip's handle from get_timeline_clips().
        angle: the angle's name, its angle ID, or its 1-based number, as
               list_multicam_angles() reports them.
        at_seconds: timeline time to cut and switch at (inside the clip).
        video: switch the video angle (default True).
        audio: switch the audio angle (default True). video=False switches audio only.

    Returns the active angles before and after, read back from the clip, and the
    handle of the switched clip (a new one after a cut). One undo step.
    """
    if not handle:
        return "Error: handle is required (get it from get_timeline_clips())"
    if angle is None or (isinstance(angle, str) and not angle.strip()):
        return "Error: angle is required: a name, angle ID or 1-based number from list_multicam_angles()"
    if not video and not audio:
        return "Error: video and audio are both False; switch at least one"
    if isinstance(angle, bool):
        return "Error: angle must be a name, angle ID or 1-based number"
    params = {"handle": handle, "angle": angle.strip() if isinstance(angle, str) else int(angle),
              "video": bool(video), "audio": bool(audio)}
    if at_seconds is not None:
        params["atSeconds"] = float(at_seconds)
    r = bridge.call("timeline.setMulticamAngle", **params)
    if _err(r):
        lines = [f"Error: {_error_text(r.get('error', r))}"]
        if r.get("angles"):
            lines.append("  angles: " + ", ".join(
                f"{a.get('index', '?')}. {_angle_name(a)}" for a in r["angles"] if isinstance(a, dict)))
        return "\n".join(lines)
    what = " + ".join(p for p, on in (("video", video), ("audio", audio)) if on)
    lines = [f"Switched {what} to {_angle_name(r.get('angle'))} -- ({r.get('handle', handle)})"]
    if r.get("bladed"):
        lines.append(f"  cut at {_num(r, 'atSeconds'):.3f}s; the part after it switched")
    if r.get("switchedHandle"):
        lines.append(f"  switched clip: {r['switchedHandle']}")
    for key in ("before", "after"):
        state = r.get(key)
        if isinstance(state, dict):
            audio_list = state.get("audio") or []
            lines.append(f"  {key}: video {_angle_name(state.get('video')) if state.get('video') else 'none'}, "
                         f"audio {', '.join(_angle_name(a) for a in audio_list) if audio_list else 'none'}")
    if "verified" in r:
        lines.append(f"  verified: {'yes' if r['verified'] else 'no'}")
    lines += _tail_lines(r)
    return "\n".join(lines)
