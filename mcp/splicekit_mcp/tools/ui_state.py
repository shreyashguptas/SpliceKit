"""Tools: playhead position, dialogs, viewer zoom, SpliceKit options."""

from ..registry import DESTRUCTIVE, LOCAL_IDEMPOTENT, READ, splicekit_tool
from ..bridge import _call_or_error, _err, _error_text, _fmt, bridge
from ..images import _image_content


# ============================================================
# Playhead Position & Monitoring
# ============================================================
# Query current playhead position, frame rate, and play state.

@splicekit_tool("get_playhead_position", READ)
def get_playhead_position() -> str:
    """Get the current playhead position, timeline duration, frame rate, and playing state.

    Returns:
        seconds: Current playhead position in seconds
        duration: Total timeline duration
        frameRate: Timeline frame rate (e.g. 23.976, 29.97, 59.94)
        isPlaying: Whether playback is currently active

    Use this to monitor playhead position during playback or to know
    exact position before performing edits.
    """
    return _call_or_error("playback.getPosition")


# ============================================================
# Dialog Detection & Interaction
# ============================================================
# Final Cut Pro asks with alerts, sheets and modal windows (project settings, export,
# missing media...). These tools read them and press the answer the caller chose.

def _dialog_index_params(params: dict, dialog_index: int) -> dict:
    if dialog_index is not None and dialog_index >= 0:
        params["dialogIndex"] = dialog_index
    return params


def _dialog_headline(r: dict) -> str:
    """A few lines a reader can act on before the JSON: each pop-up's text and its
    numbered buttons, as click_dialog_button takes them."""
    dialogs = r.get("dialogs") or []
    if not r.get("hasDialog") or not dialogs:
        return "No pop-up is open." if not r.get("mainThreadBusy") else ""
    lines = []
    for d in dialogs:
        if not isinstance(d, dict):
            continue
        idx = d.get("index", "?")
        kind = d.get("type") or "window"
        message = str(d.get("message") or d.get("summary") or d.get("title") or "").strip()
        title = str(d.get("title") or "").strip()
        if title and title != message and title not in ("Window", "Untitled", "Panel"):
            kind = f'{kind} "{title}"'
        lines.append(f"[dialog_index {idx}] {kind}: {message}" if message else f"[dialog_index {idx}] {kind}")
        info = str(d.get("informativeText") or "").strip()
        if info:
            # FCP's alerts put blank lines before their lists; keep the lines, not the gaps.
            info_lines = [ln.rstrip() for ln in info.splitlines() if ln.strip()]
            lines.append("  " + "\n  ".join(info_lines))
        if d.get("isFilePanel") and not d.get("buttons"):
            kind = d.get("panelKind") or "file"
            name = d.get("nameField") or ""
            where = d.get("directoryPath") or ""
            lines.append(f"  a {kind} panel" + (f' for "{name}"' if name else "") + (f" in {where}" if where else "")
                         + ": it draws its controls in another process; dismiss_dialog() cancels it, "
                           "saving or opening needs a person at the Mac")
        buttons = []
        for b in d.get("buttons") or []:
            if not isinstance(b, dict):
                continue
            marks = [m for m, key in (("default", "isDefault"), ("cancel", "isCancel")) if b.get(key)]
            if b.get("enabled") is False:
                marks.append("disabled")
            buttons.append(f"{b.get('index')} \"{b.get('title')}\"" + (f" ({', '.join(marks)})" if marks else ""))
        # What else the answer may hang on: a list in a text view or table (FCP names the
        # affected clips or effects there), and checkboxes such as "Don't ask again".
        for tv in d.get("textViews") or []:
            text = str(tv.get("text") or "").strip() if isinstance(tv, dict) else ""
            if text:
                shown = text if len(text) <= 600 else text[:600] + " …"
                lines.append("  text: " + shown.replace("\n", "\n        "))
        for t in d.get("tables") or []:
            # A table's rows are strings; an outline view's are {"text", "level"}.
            rows = [("  " * int(x.get("level") or 0) + str(x.get("text") or "")) if isinstance(x, dict)
                    else str(x) for x in (t.get("rows") or [])] if isinstance(t, dict) else []
            if rows:
                more = f" (+{len(rows) - 12} more)" if len(rows) > 12 else ""
                lines.append("  list: " + "; ".join(rows[:12]) + more)
        boxes = [f"{c.get('index')} \"{c.get('title')}\" ({'on' if c.get('checked') else 'off'})"
                 for c in d.get("checkboxes") or [] if isinstance(c, dict)]
        if boxes:
            lines.append("  checkboxes: " + "; ".join(boxes))
        if buttons:
            lines.append("  buttons: " + "; ".join(buttons))
        if d.get("unreadable"):
            lines.append("  part of it is SwiftUI content that cannot be read as text: look at the image")
    return "\n".join(lines)


@splicekit_tool("detect_dialog", READ)
def detect_dialog(view_tree: bool = False, image: bool = False):
    """Read every pop-up Final Cut Pro is showing: modal windows, sheets and alerts.

    Each dialog is listed with its `index` (dialog_index for the action tools; 0 is the
    front one: the deepest sheet on the modal window, else the modal window, else the
    deepest sheet of the front window) and:
    - message / informativeText: an alert's exact text, else its first label; text: all
      of its readable text (labels, text views, table rows)
    - buttons, each with an `index` -- the index click_dialog_button(index=) presses --
      title, enabled, isDefault (Return), isCancel (Escape) and, for an alert, returnCode
    - checkboxes and radio buttons (index, title, on/off/mixed; an alert's "Don't ask
      again" is marked isSuppressionButton), popups (items, selection), textFields,
      textViews (long or scrolling text), tables (visible rows of lists of files or effects)
    - unreadable: SwiftUI content SpliceKit cannot read as text (look at the image)
    - blocksEdits: true for a modal window or sheet; while one is open, calls that change
      the project are refused and every other answer carries a NOTE naming it

    Read the pop-up and choose the answer yourself; then click_dialog_button. Nothing is
    answered for you, with two exceptions: FCP's "video properties not recognized" alert,
    and the "Clips were trimmed to create the transition" alert right after
    apply_transition (Keep Transition).

    Only windows waiting for an answer are pop-ups: the app-modal window, sheets and alerts.
    Final Cut Pro's tool windows (the Keyword Editor, Background Tasks, HUDs, overlays such
    as the Viewer's on-screen controls) are listed under `otherWindows`; no dialog tool
    presses or closes them. When Final Cut Pro's
    main thread does not answer within 3 s (a long import's progress sheet), the answer
    comes from the window server instead: mainThreadBusy: true, titles and sizes only
    (image=True still pictures each window).

    Not visible to SpliceKit: macOS's own prompts (privacy permissions, "quit
    unexpectedly"), which belong to other processes.

    Args:
        view_tree: Also dump each dialog's raw view hierarchy (class, title, frame,
                   depth, and for buttons the cell shape). Use this when a sheet
                   reports no controls of the kind you expected. Capped at 2048 nodes.
        image: Also return a picture of each pop-up (PNG, saved to
               /tmp/splicekit_dialog_<index>.png and returned inline).
    """
    params = {}
    if view_tree:
        params["viewTree"] = True
    if image:
        params["image"] = True
    r = bridge.call("dialog.detect", **params)
    if _err(r):
        return f"Error: {_error_text(r.get('error', r))}"
    head = _dialog_headline(r) if isinstance(r, dict) else ""
    text = (head + "\n\n" if head else "") + _fmt(r)
    if not image:
        return text
    images = []
    for d in (r.get("dialogs") or []) if isinstance(r, dict) else []:
        if isinstance(d, dict) and d.get("imagePath"):
            img = _image_content(path=d["imagePath"])
            if img is not None:
                images.append(img)
    return [text, *images] if images else text


@splicekit_tool("click_dialog_button", DESTRUCTIVE)
def click_dialog_button(button: str = "", index: int = -1, dialog_index: int = -1) -> str:
    """Press one button of a pop-up -- the one you chose after reading it.

    Args:
        button: Button title (case-insensitive). An exact title wins; a partial title
                must match only one button, or the call is refused with the candidates.
                e.g. "Continue", "Cancel", "Share", "Don't Save", "Use Freeze Frames".
                A checkbox or radio button named by its exact title is clicked too.
        index: The button's `index` as detect_dialog lists it (for an alert, 0 is its
               first, default button). -1 = use the title.
        dialog_index: Which pop-up (detect_dialog's `index`); -1 = the front one
               (index 0).

    The answer says what was pressed, whether the pop-up closed (dialogClosed) and, for
    a confirming button, whether the project changed (documentChanged). Continue on an
    export alert closes it without changing the project: that is a success. If another
    pop-up opened, the answer's NOTE names it. If the press could not happen (the pop-up
    closed first, or FCP's main thread did not get to it within 2 s), the answer is an
    error with pressed: false, and the press never happens later.

    Save/open file panels cannot be confirmed (Save/OK/Open) from the bridge;
    only Cancel is supported via click_dialog_button or dismiss_dialog(action=\"cancel\").

    This confirms whatever the dialog is asking. Some of those choices cannot be taken
    back: "Don't Save" discards unsaved changes, "Replace" overwrites a file, and the
    render-file and generated-file dialogs delete what they name. Read the pop-up with
    detect_dialog() before choosing. There is no undo for a dialog.
    """
    params = {}
    if button:
        params["button"] = button
    if index >= 0:
        params["index"] = index
    return _call_or_error("dialog.click", **_dialog_index_params(params, dialog_index))


@splicekit_tool("fill_dialog_field", DESTRUCTIVE)
def fill_dialog_field(value: str, index: int = 0, dialog_index: int = -1) -> str:
    """Fill a text field in a pop-up.

    Args:
        value: Text to enter in the field
        index: Field index (0-based, as detect_dialog lists textFields)
        dialog_index: Which pop-up (detect_dialog's `index`); -1 = the front one.

    Filling a field does not commit anything on its own, but it decides what the button
    you click next will act on — a name typed here is the name a Save panel will use.
    """
    return _call_or_error("dialog.fill", **_dialog_index_params({"value": value, "index": index}, dialog_index))


@splicekit_tool("toggle_dialog_checkbox", DESTRUCTIVE)
def toggle_dialog_checkbox(checkbox: str = "", index: int = -1, checked: bool = None,
                           dialog_index: int = -1) -> str:
    """Toggle or set a checkbox in a pop-up.

    Args:
        checkbox: Checkbox title (case-insensitive; an exact title wins, a partial one
                  must match only one checkbox)
        index: Checkbox index instead of a title, numbered as detect_dialog lists
               them. Use this for a checkbox whose title is empty. -1 means unused.
        checked: True to check, False to uncheck, None to toggle
        dialog_index: Which pop-up (detect_dialog's `index`); -1 = the front one.

    On a miss the error lists every checkbox the dialog actually has.

    A checkbox can change what the dialog's confirm button will do — "Delete render
    files" and "Include used clips only" among them — so read the dialog before setting
    one, and there is no undo once the dialog is confirmed.
    """
    if not checkbox and index < 0:
        return "Error: pass checkbox (a title) or index"
    params = {}
    if checkbox:
        params["checkbox"] = checkbox
    if index >= 0:
        params["index"] = index
    if checked is not None:
        params["checked"] = checked
    return _call_or_error("dialog.checkbox", **_dialog_index_params(params, dialog_index))


@splicekit_tool("select_dialog_popup", DESTRUCTIVE)
def select_dialog_popup(select: str, popup_index: int = 0, dialog_index: int = -1) -> str:
    """Select an item from a pop-up menu in a pop-up.

    Args:
        select: Item title to select
        popup_index: Which pop-up menu (0-based, as detect_dialog lists popups)
        dialog_index: Which pop-up window (detect_dialog's `index`); -1 = the front one.

    A popup can change what the dialog's confirm button will do — an export preset, a
    destination, a codec — so read the dialog before setting one, and there is no undo
    once the dialog is confirmed.
    """
    return _call_or_error("dialog.popup",
                          **_dialog_index_params({"select": select, "popupIndex": popup_index}, dialog_index))


@splicekit_tool("dismiss_dialog", DESTRUCTIVE)
def dismiss_dialog(action: str = "cancel", dialog_index: int = -1) -> str:
    """Dismiss a pop-up with its Cancel button (by default) or its default button.

    Args:
        action: "cancel" (default) - press the button marked isCancel (Escape / Cancel);
                for save/open panels, the panel's cancel:. A pop-up with no Cancel
                button is left open and the error lists its buttons: choose one and
                use click_dialog_button. Nothing else is pressed in its place.
                "default" / "ok" - press the default (Return) button; a pop-up without one
                is left open and the error lists its buttons. Not for save/open file
                panels; those cannot be confirmed from the bridge.
                Any other value is refused.
        dialog_index: Which pop-up (detect_dialog's `index`); -1 = the front one.
    """
    return _call_or_error("dialog.dismiss", **_dialog_index_params({"action": action}, dialog_index))


# ============================================================
# Viewer Zoom
# ============================================================
# Get/set the canvas zoom level. 0.0 = fit-to-window.

@splicekit_tool("get_viewer_zoom", READ)
def get_viewer_zoom() -> str:
    """Get the current viewer zoom level.

    Returns the zoom factor (0.0 = Fit, 1.0 = 100%, 2.0 = 200%, etc.),
    the reported zoom percentage, and whether the viewer is in Fit mode.
    """
    return _call_or_error("viewer.getZoom")


@splicekit_tool("set_viewer_zoom", LOCAL_IDEMPOTENT)
def set_viewer_zoom(zoom: float) -> str:
    """Set the viewer zoom level to any value.

    Args:
        zoom: Zoom factor. 0.0 = Fit to window, 0.5 = 50%, 1.0 = 100%,
              1.5 = 150%, 2.0 = 200%, etc. Any float value is accepted
              (not limited to FCP's preset percentages).
    """
    return _call_or_error("viewer.setZoom", zoom=zoom)


# ============================================================
# SpliceKit Options
# ============================================================
# Runtime configuration for SpliceKit's own behavioral tweaks.

@splicekit_tool("get_bridge_options", READ)
def get_bridge_options() -> str:
    """Get the current SpliceKit option settings.

    Returns the state of all configurable options
    (e.g. effectDragAsAdjustmentClip, viewerPinchZoom, videoOnlyKeepsAudioDisabled,
    suppressAutoImport, defaultSpatialConformType).
    """
    return _call_or_error("options.get")


@splicekit_tool("set_bridge_option", LOCAL_IDEMPOTENT)
def set_bridge_option(option: str, enabled: bool) -> str:
    """Toggle a boolean SpliceKit option.

    Args:
        option: Option name. Currently supported:
                "effectDragAsAdjustmentClip" - enable/disable dragging effects to empty timeline space to create adjustment clips
                "viewerPinchZoom" - enable/disable trackpad pinch-to-zoom on the viewer
                "videoOnlyKeepsAudioDisabled" - when Video-Only AV edit mode adds clips, keep audio+video but with audio disabled in inspector
                "suppressAutoImport" - stop FCP from auto-opening the Import Media window when a card, camera, or iOS device mounts
                "timelineOverviewBar" - show an inline miniature-timeline strip below the ruler that you can click/drag to jump
                "timelinePerformanceMode" - master toggle for all three timeline perf features below (atomic A/B switch)
                "timelineInteractionSuspend" - freeze filmstrip + anchored-clip updates during pinch/marquee/scrollbar drag
                "timelinePlayheadOverlay" - 120Hz cosmetic playhead overlay for smooth playback on ProMotion displays
                "tlkOptimizedReload" - enable Apple's hidden TLKOptimizedReload fast-path (A/B experiment)
                For "defaultSpatialConformType", use set_bridge_option_value() instead.
        enabled: True to enable, False to disable
    """
    return _call_or_error("options.set", option=option, enabled=enabled)


@splicekit_tool("set_bridge_option_value", LOCAL_IDEMPOTENT)
def set_bridge_option_value(option: str, value: str) -> str:
    """Set a string-valued SpliceKit option.

    Args:
        option: Option name. Currently supported:
                "defaultSpatialConformType" - override the default spatial conform type for newly added clips
        value: The value to set. For "defaultSpatialConformType":
               "fit"  - Fit (letterbox/pillarbox, FCP default)
               "fill" - Fill (scale to fill frame, crops edges)
               "none" - None (native resolution, no scaling)
    """
    return _call_or_error("options.set", option=option, value=value)
