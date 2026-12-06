# Dialog Automation Guide

Detect, inspect, and interact with FCP dialogs, sheets, and alerts
programmatically for fully automated workflows.

---

## Table of Contents

1. [Overview](#overview)
2. [Detecting Dialogs](#detecting-dialogs)
3. [Clicking Buttons](#clicking-buttons)
4. [Filling Text Fields](#filling-text-fields)
5. [Toggling Checkboxes](#toggling-checkboxes)
6. [Selecting from Popups](#selecting-from-popups)
7. [Dismissing Dialogs](#dismissing-dialogs)
8. [Common Dialogs](#common-dialogs)
9. [Workflow Examples](#workflow-examples)

---

## Overview

Many FCP operations trigger dialogs that require user interaction — project
creation, export settings, media handle warnings, save confirmations, and more.
SpliceKit provides six tools for reading and answering them:

| Tool | Purpose |
|------|---------|
| `detect_dialog(image=False)` | Read every open pop-up: text, numbered buttons, fields, lists, a picture |
| `click_dialog_button(button / index)` | Press the button you chose |
| `fill_dialog_field(value, index)` | Enter text in a field |
| `toggle_dialog_checkbox(checkbox)` | Toggle a checkbox |
| `select_dialog_popup(select)` | Choose from a dropdown menu |
| `dismiss_dialog(action)` | Press the pop-up's Cancel (or its default) button |

Every action tool also takes `dialog_index`, to act on a pop-up other than the front one.
These tools work with every pop-up: modal windows (the Export panel), sheets and alerts. They all find pop-ups the same way, in the same order: the
app-modal window first (a sheet on it before it: the Save sheet that Next… opens on the
Export panel is the one waiting for an answer), then sheets (front window first, a sheet on
a sheet before the sheet under it), then alerts that are neither.

Only a window waiting for an answer is a pop-up. Final Cut Pro's tool windows (the Keyword
Editor, the Background Tasks window, HUDs, the Viewer's on-screen controls) are not:
`detect_dialog` lists them under `otherWindows`, and no dialog tool presses or closes them.

**SpliceKit does not answer pop-ups for you.** Read the pop-up and choose. The only
exceptions are FCP's "video properties not recognized" alert and the "Clips were trimmed to
create the transition" alert right after a SpliceKit transition call.

### You are told when a pop-up is open

While a modal window or sheet is up, Final Cut Pro waits in its modal loop. Then:

- **A call that changes the project is refused**, and the error says what the pop-up says
  and lists its numbered buttons:

  ```
  Error: Final Cut Pro is showing a pop-up (modal): ""_stab test v3" has background tasks
  that are not yet complete." (If you continue, these effects may be missing or have
  reduced quality: Stabilization) — buttons: Continue, Cancel. 'timeline.action' cannot
  run until it is answered: ...
  Buttons: 0 "Continue" (default); 1 "Cancel" (cancel)
  ```

  Running edits inside a modal loop crashed Final Cut Pro in its own undo handler, so this
  refusal stays.
- **Every other call still answers, and names the pop-up**: a NOTE line on top of text, a
  `"NOTE"` field first in a JSON answer (so it still parses), the note after the first
  line of an error:

  ```
  NOTE: Final Cut Pro is showing a pop-up: "..." — buttons: Continue, Cancel. It waits for
  an answer: detect_dialog() for details, then click_dialog_button() to answer it.
  ```

  The bridge adds the same as `pendingDialog` (message, informativeText, buttons) to every
  successful response, except `dialog.detect` and the `bridge.*`, `events.*`, `async.*` and
  `fcpxml.importStatus` methods, which answer off the main thread on purpose.

---

## Detecting Dialogs

```python
detect_dialog()             # text, buttons, fields, lists
detect_dialog(image=True)   # ...and a picture of each pop-up
```

For each pop-up:

- **index** — its `dialog_index` (0 = the front one)
- **type** — modal, sheet or alert; **blocksEdits** for a modal window or sheet
- **otherWindows** (beside the list) — FCP's open tool windows (Keyword Editor, Background
  Tasks, HUDs): named for context, never pressed or closed
- **message / informativeText** — an alert's exact text (read from its `NSAlert`: an alert
  window's delegate is the alert), else the first label; **text** — all readable text
- **buttons** — each with its **index** (the one `click_dialog_button(index=)` presses),
  title, enabled, **isDefault** (Return), **isCancel** (Escape) and, for an alert,
  **returnCode** (1000 = first button). An alert's buttons are numbered in NSAlert's own
  order: index 0 is its first, default button, wherever the layout draws it.
- **checkboxes** — checkboxes and radio buttons; an alert's "Don't ask again" is marked
  **isSuppressionButton**
- **popups**, **textFields**, **labels**
- **textViews** — long or scrolling text (`NSTextView`)
- **tables** — lists of files or effects (`NSTableView` / `NSOutlineView`): the rows on
  screen, and from the data source the rest, up to 100
- **alert** — messageText, informativeText, alertStyle, showsSuppressionButton,
  accessoryText. An alert made with the old `alertWithMessageText:defaultButton:...`
  factory (FCP still uses it) returns 1 for its default button and 0 for the alternate:
  `returnCode` is what `runModal` returns, whichever kind it is.
- **unreadable** — SwiftUI content, which SpliceKit cannot read as text: look at the image
- **imagePath** (with `image=True`) — the PNG, also returned inline by the MCP tool

The MCP tool heads the JSON with a summary you can act on: each pop-up's text, a list or
text view it shows (FCP names the affected clips or effects there), its checkboxes and its
numbered buttons. A titled window is named by its title:

```
[dialog_index 0] modal: “_stab test v4” has background tasks that are not yet complete.
  If you continue, these effects may be missing or have reduced quality:
  Stabilization
  buttons: 0 "Continue" (default); 1 "Cancel" (cancel)
[dialog_index 1] modal "Open Library": Which library do you want to import ... into?
  text: Select a library from the list of recent libraries. ...
  buttons: 0 "Choose" (default, disabled); 1 "Cancel" (cancel); 2 "Locate…"; 3 "New…"
```

The picture comes from the window server when it will give one (Screen Recording
permission for Final Cut Pro), else from drawing the pop-up's views onto its own background
colour; either way it shows the text and buttons as drawn.

When Final Cut Pro's main thread does not answer within 3 s (a long import's progress
sheet), `detect_dialog` answers from the window server instead: `mainThreadBusy: true`,
window titles, sizes and levels only, and with `image=True` a picture of each.

`view_tree=True` dumps each pop-up's raw view hierarchy, for one built from views SpliceKit
does not know.

---

## Clicking Buttons

```python
click_dialog_button(button="Continue")           # by title
click_dialog_button(index=1)                     # by the index detect_dialog lists
click_dialog_button(button="Cancel", dialog_index=1)   # on the second pop-up
```

A title matches exactly (case-insensitive) first. A partial title must match only one
button: `button="Delete"` on a pop-up with "Delete Render Files" and "Delete All" is refused
with both listed, instead of pressing the first. A checkbox or radio button named by its
exact title is clicked too.

The answer reports what was pressed (`clicked`, `index`, `returnCode` for an alert) and:

- **dialogClosed** — the pop-up's window closed after the click
- **documentChanged** — for a confirming button, the project changed (its undo state)

Continue on an export alert closes the alert and changes nothing in the project: that is
`dialogClosed: true, documentChanged: false`, a success. If the click opened another
pop-up, the answer's NOTE names it.

If the button was not pressed after all, the click is an error with `pressed: false`: the
pop-up had closed by the time the press came (answered at the Mac), or Final Cut Pro's main
thread did not get to it within 2 s, and the press was called off. It never lands later.

The button is pressed on Final Cut Pro's main thread just after the call has found it, not
inside that call. A button whose action opens another modal window (New… opens a Save
panel, Next… on the Export panel a Save sheet) runs that window's modal loop; pressed
inside the call, it held the bridge until the new window closed. Now the click returns
within about 2 s (`dialogClosed: false` and a note when the pop-up stays under the new
one), and `detect_dialog()` shows what opened.

---

## Filling Text Fields

```python
fill_dialog_field(value="My Project Name")      # the first field
fill_dialog_field(value="30", index=1)          # the second field
```

Use `detect_dialog()` first to see available text fields and their current values. A
secure field's value is never read back.

---

## Toggling Checkboxes

```python
toggle_dialog_checkbox(checkbox="Use custom settings")                  # toggle
toggle_dialog_checkbox(checkbox="Use custom settings", checked=True)    # set
toggle_dialog_checkbox(index=0, checked=False)                          # by index
```

An exact title wins; a partial title must match only one checkbox.

---

## Selecting from Popups

```python
select_dialog_popup(select="4K")
select_dialog_popup(select="24p", popup_index=1)   # the second pop-up menu
```

---

## Dismissing Dialogs

```python
dismiss_dialog()                     # press its Cancel button (isCancel)
dismiss_dialog(action="default")     # press its default (Return) button, if it has one
```

`dismiss_dialog()` presses only a real Cancel (Escape, or titled Cancel). A pop-up with
no Cancel button is left open (it is neither answered with its default button nor closed:
closing a modal window leaves its modal session running) and the error lists its buttons: choose one and press it with
`click_dialog_button`. ("Don't Save" is not a cancel: it discards changes.)

### What SpliceKit cannot answer

- **Save/Open file panels** run out of process: they can be cancelled, not confirmed. The
  NOTE line and `detect_dialog` say so ("a save panel for "_stab test": only cancelling it
  works from here") instead of listing no buttons. Use a tool that takes an explicit path
  instead (`batch_export(folder=...)`, `export_xml(path=...)`).
- **macOS's own prompts** (privacy permissions, "Final Cut Pro quit unexpectedly",
  Gatekeeper) belong to other processes and are invisible to the bridge.

---

## Common Dialogs

### New Project Sheet

`create_project()` opens it and its answer shows the sheet (confirmed live on Final Cut Pro
13.0): Project Name, In Event (a pop-up menu), Starting Timecode, and in the automatic
mode "Set based on first video clip properties"; buttons Cancel, OK, Use Custom Settings.

```python
create_project()
fill_dialog_field(value="My Edit v2")              # Project Name: the first field
select_dialog_popup(select="Interviews")           # In Event
click_dialog_button(button="OK")                   # or dismiss_dialog(): nothing is created
```

`create_event()` opens the New Event sheet the same way: Event Name, the Library pop-up
menu and a "Create New Project" checkbox (`toggle_dialog_checkbox`).

### Share/Export Panel

```python
share_project("Export File")       # the Export panel: a modal window
detect_dialog()                    # its settings and buttons
click_dialog_button(button="Next") # opens the Save sheet: only Cancel works from the bridge
```

### "Not Enough Media" Transition Warning

When applying a transition and clips don't have enough media handles:

```python
# Apply transition
apply_transition(name="Cross Dissolve")

# Check if the media handle warning appeared
dialog = detect_dialog()

# Option A: Use freeze frames (SpliceKit addition)
click_dialog_button(button="Use Freeze Frames")

# Option B: Let FCP ripple trim
click_dialog_button(button="OK")

# Option C: Cancel
click_dialog_button(button="Cancel")
```

### "Background tasks that are not yet complete"

Shown when you share or export a project while a background job it needs (Stabilization,
optical-flow retiming) is still running. It is Final Cut Pro's own alert (Flexo's
`FFTranscodeMissingOpticalFlow*` strings). `-[FFSequenceExporter
queueShareOperationsForBatches:addToTheater:]` shows it: it first puts up a "Preparing media
for share…" progress sheet and waits a while for the jobs, then, if they are still running,
runs the alert app-modally (`-[NSAlert runModal]`; it is not a sheet). Cancel cancels the
queued share; Continue queues it.

> **"<project>" has background tasks that are not yet complete.**
> If you continue, these effects may be missing or have reduced quality:
> Stabilization
> [Cancel] [Continue]

FCP queues the share after its Save panel, so with `share_project` the alert comes only
after someone saves at the Mac. `batch_export(folder=...)` queues the share itself, with no
panel, and meets the alert inside its own call: that call waits, and `detect_dialog` (which
answers from outside the main thread) reads the alert.

```python
batch_export(folder="~/Movies/out")      # waits while the alert is up
detect_dialog()                          # the message, the effects named, 0 "Continue" (default), 1 "Cancel"
click_dialog_button(button="Cancel")     # returnCode 0: the share is cancelled, nothing is written
# or
click_dialog_button(button="Continue")   # returnCode 1: the share is queued and the file written
```

Wait for the job (FCP's Background Tasks window) and share again for a full-quality export;
Continue exports without the unfinished effect, or with it at reduced quality.

Confirmed live on Final Cut Pro 13.0: the caller (the share path runs
`-[FFShareHelper _shareToDestination:isDefault:]` → `-[FFSequenceExporter
shareToDestination:parentWindow:]` → `queueShareOperationsForBatches:addToTheater:` →
`-[NSAlert runModal]`), both answers, and the refusal and NOTE line while it is up.

### Save Changes Dialog

```python
# When closing a library with unsaved changes
detect_dialog()
click_dialog_button(button="Save")      # save and close
# or
click_dialog_button(button="Don't Save") # discard changes
# or
click_dialog_button(button="Cancel")     # cancel closing
```

### Delete Confirmation

```python
detect_dialog()
click_dialog_button(button="Delete")
```

---

## Workflow Examples

### Automated Project Creation

```python
# Create project with specific settings
create_project()

# Detect the dialog
detect_dialog()

# Configure
fill_dialog_field(value="Interview Edit - April 2026")
toggle_dialog_checkbox(checkbox="Use custom settings", checked=True)
select_dialog_popup(select="4K")
select_dialog_popup(select="24p", popup_index=1)

# Confirm
click_dialog_button(button="OK")
```

### Automated Export Pipeline

```python
# Start export
share_project("Export File")

# The Export panel is a pop-up: read it, then press Next…
detect_dialog()
click_dialog_button(button="Next")
# Next… opens a Save sheet (dialog 0 now): a file panel, so only Cancel works from the
# bridge; the user saves at the Mac. For an export with no panel, use batch_export.
# The export's progress is in the Background Tasks window, listed under otherWindows.
```

### Safe Operation with Dialog Checking

For any operation that might trigger an unexpected dialog:

```python
# Perform an edit
timeline_action("blade")

# A pop-up it opened is named in the NOTE of the answer and of every later call.
# Read it, decide from its text and buttons, then press the button you chose:
dialog = detect_dialog()
click_dialog_button(index=1)        # the number detect_dialog gave that button
```

### Batch Operations with Dialog Handling

`batch_export(folder=...)` exports every clip with no Export panel. If FCP asks something
on the way (the "background tasks that are not yet complete" alert), the call reports the
pop-up; read it with `detect_dialog()` and answer it with `click_dialog_button`.

---

*Button titles match case-insensitively; an exact title wins, and a partial title that
matches more than one button is refused with the candidates. Always call
`detect_dialog()` first to see what the pop-up asks and which buttons it has.*
