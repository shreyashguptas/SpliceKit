"""Tools: a clip's color (Color Wheels, Color Curves, Custom LUT), its Spatial Conform,
and the open project's format."""

from ..registry import DESTRUCTIVE, READ, splicekit_tool
from ..bridge import _call_or_error, _err, _error_text, _fmt, bridge
from .titles import _json_value

_WHEELS = ("master", "shadows", "midtones", "highlights")
_CURVES = ("luma", "red", "green", "blue")


def _report(r, what: str) -> str:
    """One line on what happened, then the bridge's answer as JSON."""
    if _err(r):
        return f"Error: {_error_text(r.get('error', r) if isinstance(r, dict) else r)}"
    status = r.get("status") if isinstance(r, dict) else None
    if status == "dry_run":
        head = "DRY RUN -- nothing was changed."
    elif status == "partial":
        head = f"{what}: PARTLY applied -- see notSet. One undo step reverts what was applied."
    else:
        undo = r.get("undoName") if isinstance(r, dict) else None
        head = f"{what}: done. One undo step" + (f' ("{undo}")' if undo else "") + ': history_action("undo").'
    return f"{head}\n\n{_fmt(r)}"


@splicekit_tool("set_color_wheels", DESTRUCTIVE, title="Set Color Wheels")
def set_color_wheels(handle: str, master: dict | str | None = None, shadows: dict | str | None = None,
                     midtones: dict | str | None = None, highlights: dict | str | None = None,
                     temperature: float | None = None, tint: float | None = None,
                     hue: float | None = None, saturation: float | None = None,
                     dry_run: bool = False) -> str:
    """Grade a timeline clip with Final Cut Pro's Color Wheels effect, by handle. The effect
    is added to the clip when it has none (otherwise its first Color Wheels is changed);
    adding it and setting it are one undo step ("Color Wheels"). Values you leave out keep
    what the clip has. Every value is checked before anything changes; a keyframed wheel or
    slider is refused (setting one value would erase its animation).

    Args:
        handle: a timeline clip's handle from get_timeline_clips().
        master, shadows, midtones, highlights: each an object with any of
            hue: the direction of the wheel's colour puck, degrees 0-360 (0 red, 120 green,
                 240 blue, as the wheel shows them);
            amount: how far the puck is pushed from the centre, 0-1 (0 = no colour cast);
                 hue does nothing while amount is 0;
            saturation: the wheel's saturation slider, -1..1, 0 unchanged;
            brightness: the wheel's brightness slider, -1..1, 0 unchanged.
            e.g. shadows={"hue": 210, "amount": 0.15}, highlights={"hue": 40, "amount": 0.1}.
        temperature: white balance in Kelvin, 2500-10000 (5000 is neutral).
        tint: green (-) to magenta (+), -50..50.
        hue: the effect's global Hue rotation, degrees 0-360.
        saturation: shortcut for master's saturation, -1..1.
        dry_run: report the clip's current wheels and the request; change nothing.

    Returns the values read back from Final Cut Pro after the change (`after`), in the same
    units, plus each wheel's raw stored fields.
    """
    params: dict = {"handle": handle}
    try:
        for name, value in zip(_WHEELS, (master, shadows, midtones, highlights)):
            parsed = _json_value(value, name, (dict,))
            if parsed is not None:
                params[name] = parsed
    except ValueError as e:
        return f"Error: {e}"
    for key, value in (("temperature", temperature), ("tint", tint), ("hue", hue), ("saturation", saturation)):
        if value is not None:
            params[key] = value
    if dry_run:
        params["dryRun"] = True
    elif len(params) == 1:
        return ("Error: nothing to set: pass master / shadows / midtones / highlights, "
                "temperature, tint, hue or saturation")
    return _report(bridge.call("color.setWheels", **params), f"Color Wheels on {handle}")


@splicekit_tool("set_color_curves", DESTRUCTIVE, title="Set Color Curves")
def set_color_curves(handle: str, luma: list | str | None = None, red: list | str | None = None,
                     green: list | str | None = None, blue: list | str | None = None,
                     dry_run: bool = False) -> str:
    """Shape a timeline clip's tone and colour with Final Cut Pro's Color Curves effect, by
    handle. The effect is added when the clip has none (otherwise its first Color Curves is
    changed); adding and setting are one undo step ("Color Curves"). A curve you leave out
    keeps what the clip has; a curve you pass replaces that curve's points.

    Args:
        handle: a timeline clip's handle from get_timeline_clips().
        luma, red, green, blue: control points [[x, y], ...], x = input level and y = output
            level, both 0-1, x strictly increasing. (0, 0) and (1, 1) are added when no point
            sits at x = 0 or x = 1. A gentle S-curve for contrast:
            luma=[[0, 0], [0.25, 0.2], [0.75, 0.8], [1, 1]]; lifted blacks: [[0, 0.06], [1, 1]].
        dry_run: report the clip's current curves and the request; change nothing.

    Returns the points read back from Final Cut Pro after the change (`after`).
    """
    params: dict = {"handle": handle}
    try:
        for name, value in zip(_CURVES, (luma, red, green, blue)):
            parsed = _json_value(value, name, (list,))
            if parsed is not None:
                params[name] = parsed
    except ValueError as e:
        return f"Error: {e}"
    if dry_run:
        params["dryRun"] = True
    elif len(params) == 1:
        return "Error: nothing to set: pass luma, red, green or blue as [[x, y], ...]"
    return _report(bridge.call("color.setCurves", **params), f"Color Curves on {handle}")


@splicekit_tool("apply_lut", DESTRUCTIVE, title="Apply a LUT")
def apply_lut(handle: str, lut_path: str, input_space: str = "", output_space: str = "",
              dry_run: bool = False) -> str:
    """Apply a LUT file to a timeline clip with Final Cut Pro's Custom LUT effect, by handle.
    The effect is added when the clip has none (otherwise its first Custom LUT is changed);
    one undo step ("Custom LUT").

    Final Cut Pro reads LUTs only from its Custom LUTs folder
    (~/Library/Application Support/ProApps/Custom LUTs), as its own "Choose Custom LUT..."
    does: a file elsewhere is copied there first (that copy stays; undo does not remove it).
    A different file of the same name already there is refused: rename yours.

    Args:
        handle: a timeline clip's handle from get_timeline_clips().
        lut_path: the LUT file (.cube, .mga, .m3d, .3dl, .look, .icc).
        input_space: the effect's Convert input menu, by option text (e.g. "Rec. 709",
            "Rec. 2020 PQ"); empty leaves it. A name the menu lacks is refused, with the
            options, before anything changes; the answer lists them too (inputOptions).
        output_space: the Convert output menu, the same way.
        dry_run: check the file and menus, and report the clip's current LUT; change nothing.
    """
    if not lut_path:
        return "Error: lut_path is required (a .cube or other LUT file)"
    params: dict = {"handle": handle, "path": lut_path}
    if input_space:
        params["inputSpace"] = input_space
    if output_space:
        params["outputSpace"] = output_space
    if dry_run:
        params["dryRun"] = True
    return _report(bridge.call("color.applyLUT", **params), f"Custom LUT on {handle}")


@splicekit_tool("set_spatial_conform", DESTRUCTIVE, title="Set Spatial Conform")
def set_spatial_conform(handle: str, mode: str = "fit", dry_run: bool = False) -> str:
    """Set a timeline clip's Spatial Conform (Video inspector > Spatial Conform > Type), by
    handle: how a clip whose shape differs from the project's fills the frame. One undo step.

    Args:
        handle: a timeline clip's handle from get_timeline_clips().
        mode: "fit" (whole picture visible, bars where the shapes differ), "fill" (frame
            filled, the picture's edges cropped; e.g. 16:9 footage in a 9:16 project), or
            "none" (native pixel size, no scaling).
        dry_run: report the current type; change nothing.
    """
    mode = (mode or "").strip().lower()
    if mode not in ("fit", "fill", "none"):
        return "Error: mode must be fit, fill or none"
    params: dict = {"handle": handle, "mode": mode}
    if dry_run:
        params["dryRun"] = True
    return _report(bridge.call("clip.setSpatialConform", **params), f"Spatial Conform on {handle}")


@splicekit_tool("get_project_format", READ, title="Get Project Format")
def get_project_format() -> str:
    """The open project's video format: width and height in pixels, orientation, frame rate,
    color space, render format, audio sample rate, and isEmpty (a project's frame rate can
    change only while it is empty)."""
    return _call_or_error("project.getFormat")


@splicekit_tool("set_project_format", DESTRUCTIVE, title="Set Project Format")
def set_project_format(width: int, height: int, frame_rate: str | float | None = None,
                       dry_run: bool = False) -> str:
    """Change the open project's resolution (Project Properties > Format), e.g.
    set_project_format(1080, 1920) for vertical HD or (1080, 1080) for square. One undo step.
    Clips keep their own size and follow their Spatial Conform (set_spatial_conform).

    Args:
        width, height: pixels, even numbers, 16-16384.
        frame_rate: "23.98", "24", "25", "29.97", "30", "50", "59.94", "60" (and 47.95, 48,
            100, 119.88, 120). Final Cut Pro allows a new frame rate only while the project
            has nothing in it, so a change of rate on a project with clips is refused; the
            same rate as now is accepted. Leave it out to keep the rate.
        dry_run: report the current format and what would change; change nothing.
    """
    params: dict = {"width": width, "height": height}
    if frame_rate not in (None, ""):
        params["frameRate"] = frame_rate
    if dry_run:
        params["dryRun"] = True
    return _report(bridge.call("project.setFormat", **params), "Project format")
