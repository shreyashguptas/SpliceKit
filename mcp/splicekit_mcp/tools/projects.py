"""Tools: share, create project / event / library, open and rename projects, rename clips,
dual timeline."""

from ..registry import DESTRUCTIVE, LOCAL, LOCAL_IDEMPOTENT, READ, splicekit_tool
from ..bridge import _call_or_error


# ============================================================
# Share/Export
# ============================================================
# Triggers FCP's share destinations (Export File, YouTube, etc).

@splicekit_tool("share_project", DESTRUCTIVE)
def share_project(destination: str = "") -> str:
    """Share/export the project using a specific or the default destination.

    This starts the export and returns straight away with `dialogPending: true` and the
    destination it used. It does not finish the export: Final Cut Pro opens its Export
    sheet and waits for someone at the machine to answer it. The bridge can read that
    sheet with detect_dialog() and close it with dismiss_dialog(action="cancel"), but it
    cannot confirm a save panel, so nothing is written until a person clicks through.

    With no destination it uses whichever one Final Cut Pro marks "(default)" in
    File > Share, and tells you which that was.

    Args:
        destination: Share destination name exactly as File > Share lists it (e.g.
                     "Export File (default)…", "Apple Devices 1080p…", "Social
                     Platforms…"). A trailing ellipsis may be left off. Leave empty for
                     the default destination. On a miss the error lists every destination
                     the menu actually has; list_menus(menu="File") shows them too.
    """
    params = {}
    if destination:
        params["destination"] = destination
    return _call_or_error("share.export", **params)


# ============================================================
# Project/Library/Event Management
# ============================================================
# Create new projects, events, and libraries via FCP's internal APIs.

@splicekit_tool("create_project", DESTRUCTIVE)
def create_project() -> str:
    """Open Final Cut Pro's New Project sheet (File > New > Project).

    The sheet waits for an answer, and the answer says what it shows. Read it with
    detect_dialog(): Project Name, Starting Timecode, the In Event pop-up menu, the Video
    and Audio settings and the buttons (Cancel, OK, Use Custom Settings). Then
    fill_dialog_field(value="My Edit") names it, select_dialog_popup picks the event, and
    click_dialog_button("OK") creates it. dismiss_dialog() cancels it; nothing is created.
    Edits are refused while it is open; reads still answer.
    """
    return _call_or_error("project.create")


@splicekit_tool("create_event", DESTRUCTIVE)
def create_event() -> str:
    """Open Final Cut Pro's New Event sheet (File > New > Event).

    The sheet waits for an answer, and the answer says what it shows. Read it with
    detect_dialog(): Event Name, the Library pop-up menu, the "Create New Project"
    checkbox and the buttons. fill_dialog_field(value="Interviews") names it and
    click_dialog_button("OK") creates it. dismiss_dialog() cancels it; nothing is created.
    Edits are refused while it is open; reads still answer.
    """
    return _call_or_error("project.createEvent")


@splicekit_tool("create_library", DESTRUCTIVE)
def create_library() -> str:
    """Open Final Cut Pro's New Library panel (File > New > Library): a Save panel.

    A Save panel draws its controls in another process, so the bridge can read it
    (detect_dialog: its name and folder) and cancel it (dismiss_dialog()), but not save
    it: a person at the Mac names the library and clicks Save. Edits are refused while it
    is open; reads still answer. Nothing is created when it is cancelled.
    """
    return _call_or_error("project.createLibrary")


# ============================================================
# Open Project by Name
# ============================================================
# Find a sequence by name (and optionally event) and load it
# into the editor — no manual handle navigation required.

@splicekit_tool("open_project", LOCAL_IDEMPOTENT)
def open_project(name: str, event: str = "") -> str:
    """Open a project/sequence by name, loading it into the timeline editor.

    Searches all active libraries for a sequence matching the given name,
    and optionally filters by event name. Much faster than manually navigating
    the library -> sequences -> loadEditorForSequence: chain.

    An exact name always wins over a longer one that merely contains it. Final Cut Pro
    hands out "QA Timeline 1" when "QA Timeline" is already taken, so asking for
    "QA Timeline" opens that one and not the copy. Among several substring matches with
    no exact one, the first found wins — pass `event` to be sure which.

    A project with nothing in it cannot be found by name: Final Cut Pro reports an empty,
    unopened project as a clip rather than a project, so it is not a candidate here.

    Args:
        name: Project/sequence name to find. Matched case-insensitively; an exact match
              is preferred, otherwise a substring match.
              e.g. "My Project", "Edit v2", "Interview"
        event: Optional event name filter (case-insensitive substring match).
               e.g. "4-5-26", "Wedding", "Interview"

    Returns the matched project name, event, and library on success.
    If no match is found, returns a list of all available sequences.
    """
    params = {"name": name}
    if event:
        params["event"] = event
    return _call_or_error("project.open", **params)


@splicekit_tool("rename_project", LOCAL_IDEMPOTENT)
def rename_project(name: str, new_name: str, event: str = "") -> str:
    """Rename a project, the way renaming it in the browser does: one undo step
    ("Rename Project"), so history_action("undo") puts the old name back.

    Args:
        name: the project's current name, found as open_project finds it (case-insensitive;
              an exact name wins over a longer one that contains it).
        new_name: the new name. Not blank, no "/" or ":". Refused when another project in
              the same event already has it (the answer says which event).
        event: optional event name filter, to pick between projects with similar names.

    Returns the old and new name, the event and the library. Renaming to the current name
    changes nothing (changed=false). Use rename_clip() for clips.
    """
    params = {"name": name, "newName": new_name}
    if event:
        params["event"] = event
    return _call_or_error("project.rename", **params)


@splicekit_tool("rename_clip", LOCAL_IDEMPOTENT)
def rename_clip(handle: str, new_name: str) -> str:
    """Rename a clip on the timeline or in the browser, by handle, as one undo step
    ("Rename Clip"). The name is FCP's clip name (the Info inspector's Name); the media file
    on disk keeps its name.

    Args:
        handle: from get_timeline_clips() or browser_list_clips(). A project's handle is
                refused: use rename_project().
        new_name: the new name. Not blank, no "/" or ":".
    """
    return _call_or_error("clip.rename", handle=handle, newName=new_name)


# ============================================================
# Dual Timeline
# ============================================================
# Floating secondary timeline window backed by a second
# PEEditorContainerModule. Commands route to the focused pane.
# Close hides the window (-orderOut:) and retains the container for the app session;
# open reuses the cached module instead of tearing it down.

@splicekit_tool("dual_timeline_status", READ)
def dual_timeline_status() -> str:
    """Inspect the primary/secondary timeline panes and current focused pane."""
    return _call_or_error("dualTimeline.status")


@splicekit_tool("dual_timeline_open", LOCAL)
def dual_timeline_open(source: str = "primary", focus: bool = False) -> str:
    """Open a floating secondary timeline window.

    Creates the secondary PEEditorContainerModule at most once per app run; closing
    hides the window without destroying the module. Re-open reuses the cached container.

    Args:
        source: Which pane to copy the sequence from.
                "primary" (default), "focused", or "secondary"
        focus: When true, move keyboard focus to the secondary timeline after opening.
               When false, restore focus back to the primary timeline after loading.
    """
    params = {"source": source, "focus": focus}
    return _call_or_error("dualTimeline.open", **params)


@splicekit_tool("dual_timeline_sync_root", LOCAL)
def dual_timeline_sync_root(source: str = "primary", focus: bool = False) -> str:
    """Clone the source pane's root into the secondary timeline."""
    params = {"source": source, "focus": focus}
    return _call_or_error("dualTimeline.syncRoot", **params)


@splicekit_tool("dual_timeline_open_selected_in_secondary", LOCAL)
def dual_timeline_open_selected_in_secondary(source: str = "primary", focus: bool = True) -> str:
    """Open the selection in the secondary timeline."""
    params = {"source": source, "focus": focus}
    return _call_or_error("dualTimeline.openSelectedInSecondary", **params)


@splicekit_tool("dual_timeline_focus", LOCAL)
def dual_timeline_focus(pane: str) -> str:
    """Focus a specific timeline pane so subsequent commands target it.

    Args:
        pane: "primary" or "secondary"
    """
    return _call_or_error("dualTimeline.focus", pane=pane)


@splicekit_tool("dual_timeline_close", LOCAL)
def dual_timeline_close(focus_primary: bool = True) -> str:
    """Hide the floating secondary timeline window (does not destroy the container).

    Args:
        focus_primary: When true, move focus back to the primary timeline after closing.
    """
    return _call_or_error("dualTimeline.close", focusPrimary=focus_primary)


@splicekit_tool("dual_timeline_toggle_panel", LOCAL)
def dual_timeline_toggle_panel(panel: str, pane: str = "secondary") -> str:
    """Toggle a container-local panel on a specific timeline pane.

    Supported panels:
        "browser", "timelineIndex", "audioMeters",
        "effectsBrowser", "transitionsBrowser"

    Args:
        panel: Panel identifier to toggle.
        pane: "primary" or "secondary". Defaults to "secondary".
    """
    return _call_or_error("dualTimeline.togglePanel", pane=pane, panel=panel)
