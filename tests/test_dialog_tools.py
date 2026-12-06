#!/usr/bin/env python3
"""The MCP side of Final Cut Pro's pop-ups.

- Any tool whose bridge call comes back with `pendingDialog` (the bridge adds it while an
  alert, sheet or modal window is up) starts with one NOTE line naming the pop-up's text
  and buttons; the next tool call starts clean.
- A call refused because a pop-up is open says what the pop-up says and lists its
  numbered buttons, instead of "showing a modal dialog (NSPanel)".
- detect_dialog heads its JSON with each pop-up's text and numbered buttons (default and
  cancel marked), and returns pictures with image=True.
- The action tools pass dialog_index as dialogIndex, and only when it is given.
"""
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_mcp_tool_annotations import load_server_module  # noqa: E402
from support.fake_bridge import FakeBridgeMixin  # noqa: E402

MESSAGE = '"_stab test v3" has background tasks that are not yet complete.'
INFO = "If you continue, these effects may be missing or have reduced quality:\nStabilization"
PENDING = {
    "type": "modal", "title": "", "message": MESSAGE, "informativeText": INFO,
    "buttons": ["Continue", "Cancel"], "dialogIndex": 0, "dialogCount": 1,
    "text": f'"{MESSAGE}" (If you continue, these effects may be missing or have reduced quality: '
            "Stabilization) — buttons: Continue, Cancel",
}
DIALOG = {
    "index": 0, "type": "modal", "message": MESSAGE, "informativeText": INFO,
    "text": f"{MESSAGE}\n{INFO}", "blocksEdits": True,
    "buttons": [
        {"index": 0, "title": "Continue", "isDefault": True, "isCancel": False, "enabled": True, "returnCode": 1000},
        {"index": 1, "title": "Cancel", "isDefault": False, "isCancel": True, "enabled": True, "returnCode": 1001},
    ],
}


def note_of(text: str) -> str:
    """The pop-up note in a tool's text: the "NOTE" field of a JSON answer, else the
    first line."""
    try:
        value = json.loads(text)
    except ValueError:
        return text.splitlines()[0]
    return value.get("NOTE", "") if isinstance(value, dict) else ""


class LockedCallStub:
    """Stands in for BridgeConnection._call_locked, so bridge.call itself (which records
    pendingDialog) still runs."""

    def __init__(self, responder):
        self.responder = responder
        self.calls = []

    def __call__(self, method, params, timeout=None):
        self.calls.append((method, params))
        return self.responder(method, params)


class PendingDialogNoteTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.module = load_server_module()

    def _stub(self, responder):
        stub = LockedCallStub(responder)
        original = self.module.bridge._call_locked
        self.module.bridge._call_locked = stub
        self.addCleanup(setattr, self.module.bridge, "_call_locked", original)
        return stub

    def test_read_tool_names_the_open_pop_up(self):
        self._stub(lambda m, p: {"seconds": 12.5, "pendingDialog": PENDING})
        text = self.module.get_playhead_position()
        answer = json.loads(text)   # still JSON: callers parse tool text
        self.assertEqual(list(answer)[0], "NOTE")
        first = answer["NOTE"]
        self.assertTrue(first.startswith("NOTE: Final Cut Pro is showing a pop-up"), first)
        self.assertIn("has background tasks that are not yet complete", first)
        self.assertIn("Stabilization", first)
        self.assertIn("buttons: Continue, Cancel", first)
        self.assertIn("detect_dialog()", first)
        self.assertEqual(answer["seconds"], 12.5)

    def test_no_note_without_a_pop_up_and_none_carried_over(self):
        answers = iter([{"seconds": 1.0, "pendingDialog": PENDING}, {"seconds": 2.0}])
        self._stub(lambda m, p: next(answers))
        self.assertIn("NOTE:", self.module.get_playhead_position())
        later = self.module.get_playhead_position()
        self.assertNotIn("NOTE:", later)
        self.assertNotIn("pop-up", later)

    def test_note_built_from_fields_when_bridge_sent_no_text(self):
        pending = {k: v for k, v in PENDING.items() if k != "text"}
        self._stub(lambda m, p: {"ok": True, "pendingDialog": pending})
        first = note_of(self.module.get_playhead_position())
        self.assertIn(MESSAGE, first)
        self.assertIn("buttons: Continue, Cancel", first)

    def test_note_says_how_many_are_open(self):
        self._stub(lambda m, p: {"ok": True, "pendingDialog": {**PENDING, "dialogCount": 2}})
        self.assertIn("(2 pop-ups are open)", self.module.get_playhead_position())

    def test_note_for_a_save_panel_says_only_cancel_works(self):
        pending = {"type": "sheet", "title": "Save", "message": "Save", "buttons": [], "isFilePanel": True,
                   "panelKind": "save", "nameField": "_stab test.mov", "dialogCount": 2,
                   "text": '"Save" — a save panel for "_stab test.mov": only cancelling it works from here '
                           "(dismiss_dialog()); saving or opening needs a person at the Mac"}
        self._stub(lambda m, p: {"ok": True, "pendingDialog": pending})
        first = note_of(self.module.get_playhead_position())
        self.assertIn("a save panel", first)
        self.assertIn("dismiss_dialog() cancels it", first)
        self.assertNotIn("click_dialog_button", first)

    def test_plain_text_gets_the_note_on_top_and_errors_keep_their_first_line(self):
        registry = sys.modules["splicekit_mcp.registry"]
        self._stub(lambda m, p: {"pendingDialog": PENDING})
        self.module.bridge.call("timeline.getState")
        text = registry._with_pending_dialog_note("get_timeline_clips", "Sequence: QA\nItems: 2")
        self.assertTrue(text.startswith("NOTE: Final Cut Pro is showing a pop-up"))
        err = registry._with_pending_dialog_note("trim_clip", "Error: no such clip")
        self.assertTrue(err.startswith("Error: no such clip"))
        self.assertIn("NOTE: Final Cut Pro is showing a pop-up", err)
        listing = registry._with_pending_dialog_note("browser_list_clips", '[{"name": "a"}]')
        self.assertEqual(json.loads(listing), [{"name": "a"}])

    def test_detect_dialog_gets_no_note(self):
        self._stub(lambda m, p: {"hasDialog": True, "dialogCount": 1, "dialogs": [DIALOG],
                                  "pendingDialog": PENDING})
        self.assertNotIn("NOTE:", self.module.detect_dialog())

    def test_timeline_action_dialog_pending_note_is_not_doubled(self):
        self._stub(lambda m, p: {"status": "ok", "dialogPending": True, "note": "a sheet is open",
                                  "pendingDialog": PENDING})
        text = self.module.timeline_action("createCompoundClip")
        self.assertIn("DIALOG PENDING", text)
        self.assertNotIn("NOTE: Final Cut Pro is showing a pop-up", text)

    def test_note_goes_on_the_text_of_an_image_result(self):
        registry = sys.modules["splicekit_mcp.registry"]
        self._stub(lambda m, p: {"pendingDialog": PENDING})
        self.module.bridge.call("viewer.capture")
        out = registry._with_pending_dialog_note("capture_viewer", ["Viewer captured", object()])
        self.assertTrue(out[0].startswith("NOTE: Final Cut Pro is showing a pop-up"))
        self.assertEqual(len(out), 2)

    def test_off_main_methods_do_not_clear_the_note(self):
        bridge_module = sys.modules["splicekit_mcp.bridge"]
        bridge_module.reset_pending_dialog()
        bridge_module._remember_pending_dialog("timeline.getState", {"pendingDialog": PENDING})
        bridge_module._remember_pending_dialog("bridge.alive", {"ok": True})
        self.assertEqual(bridge_module.pending_dialog(), PENDING)
        bridge_module._remember_pending_dialog("timeline.getState", {"ok": True})
        self.assertIsNone(bridge_module.pending_dialog())

    def test_refusal_carries_the_pop_ups_text_and_buttons(self):
        error = {
            "code": -32001, "dialogPending": True, "dialog": DIALOG,
            "message": (f"Final Cut Pro is showing a pop-up (modal): \"{MESSAGE}\" (If you continue, these "
                        "effects may be missing or have reduced quality: Stabilization) — buttons: Continue, "
                        "Cancel. 'timeline.action' cannot run until it is answered."),
        }
        self._stub(lambda m, p: {"error": error})
        text = self.module.timeline_edit_action("addMarker")
        self.assertTrue(text.startswith("Error: Final Cut Pro is showing a pop-up (modal)"), text[:200])
        self.assertIn("has background tasks that are not yet complete", text)
        self.assertIn("Stabilization", text)
        self.assertIn('0 "Continue" (default)', text)
        self.assertIn('1 "Cancel" (cancel)', text)
        self.assertNotIn("NSPanel", text)
        self.assertNotIn("{'", text)   # not a dict dump


    def test_a_plain_error_reads_as_its_message(self):
        self._stub(lambda m, p: {"error": {"code": -32000,
                                           "message": "No dialog found: Final Cut Pro is not showing a pop-up"}})
        text = self.module.click_dialog_button(index=1)
        self.assertTrue(text.startswith("Error: No dialog found"), text)
        self.assertNotIn("{", text)   # the message, not a dict dump


class DialogToolTests(FakeBridgeMixin, unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.module = load_server_module()

    def test_detect_headline_numbers_buttons(self):
        self._install_bridge({"hasDialog": True, "dialogCount": 1, "dialogs": [DIALOG]})
        text = self.module.detect_dialog()
        head = text.split("\n\n", 1)[0]
        self.assertIn(f"[dialog_index 0] modal: {MESSAGE}", head)
        self.assertIn("Stabilization", head)
        self.assertIn('0 "Continue" (default); 1 "Cancel" (cancel)', head)

    def test_detect_headline_has_the_list_and_checkboxes(self):
        dialog = {**DIALOG,
                  "textViews": [{"index": 0, "text": "Clip A.mov\nClip B.mov"}],
                  "tables": [{"rows": ["Stabilization", "Optical Flow"]},
                             {"kind": "outline", "rows": [{"text": "Event A", "level": 0},
                                                          {"text": "Clip 1", "level": 1}]}],
                  "checkboxes": [{"index": 0, "title": "Don't ask again", "checked": False}]}
        self._install_bridge({"hasDialog": True, "dialogCount": 1, "dialogs": [dialog]})
        head = self.module.detect_dialog().split("\n\n", 1)[0]
        self.assertIn("text: Clip A.mov", head)
        self.assertIn("Clip B.mov", head)
        self.assertIn("list: Stabilization; Optical Flow", head)
        self.assertIn("list: Event A;   Clip 1", head)
        self.assertNotIn("'level'", head)
        self.assertIn('checkboxes: 0 "Don\'t ask again" (off)', head)

    def test_detect_headline_names_a_titled_window(self):
        dialog = {**DIALOG, "type": "sheet", "title": "Export File", "message": "Export File",
                  "informativeText": ""}
        panel = {**DIALOG, "index": 1, "title": "Open Library", "message": "Which library?",
                 "informativeText": ""}
        self._install_bridge({"hasDialog": True, "dialogCount": 2, "dialogs": [dialog, panel]})
        head = self.module.detect_dialog().split("\n\n", 1)[0]
        self.assertIn("[dialog_index 0] sheet: Export File", head)
        self.assertIn('[dialog_index 1] modal "Open Library": Which library?', head)

    def test_detect_headline_drops_blank_lines_and_explains_file_panels(self):
        alert = {**DIALOG, "informativeText": "If you continue, these effects may be missing: \n\nStabilization"}
        panel = {"index": 1, "type": "sheet", "title": "Save", "message": "", "buttons": [],
                 "isFilePanel": True, "panelKind": "save", "nameField": "out.mov",
                 "directoryPath": "/Users/x/Movies"}
        self._install_bridge({"hasDialog": True, "dialogCount": 2, "dialogs": [alert, panel]})
        head = self.module.detect_dialog().split("\n\n", 1)[0]
        self.assertIn("may be missing:\n  Stabilization", head)
        self.assertIn('a save panel for "out.mov" in /Users/x/Movies', head)
        self.assertIn("dismiss_dialog() cancels it", head)

    def test_detect_without_a_pop_up(self):
        self._install_bridge({"hasDialog": False, "dialogCount": 0, "dialogs": []})
        self.assertTrue(self.module.detect_dialog().startswith("No pop-up is open."))

    def test_detect_image_returns_pictures(self):
        png = tempfile.NamedTemporaryFile(suffix=".png", delete=False)
        png.write(b"\x89PNG\r\n\x1a\n" + b"\0" * 32)
        png.close()
        self.addCleanup(os.unlink, png.name)
        calls = self._install_bridge({"hasDialog": True, "dialogCount": 1,
                                      "dialogs": [{**DIALOG, "imagePath": png.name}]})
        out = self.module.detect_dialog(image=True)
        self.assertEqual(calls[-1], ("dialog.detect", {"image": True}))
        if isinstance(out, list):   # the image helper exists in this SDK stand-in
            self.assertEqual(len(out), 2)
            self.assertIn("Continue", out[0])
        else:
            self.assertIn("Continue", out)

    def test_detect_image_is_unannotated_so_it_can_return_images(self):
        import inspect
        fn = sys.modules["splicekit_mcp.tools.ui_state"].detect_dialog
        self.assertIs(inspect.signature(fn).return_annotation, inspect.Signature.empty)

    def test_action_tools_pass_dialog_index_only_when_given(self):
        calls = self._install_bridge({"status": "ok"})
        self.module.click_dialog_button(button="Continue")
        self.module.click_dialog_button(index=1, dialog_index=2)
        self.module.dismiss_dialog()
        self.module.dismiss_dialog(action="cancel", dialog_index=1)
        self.module.fill_dialog_field("Name", dialog_index=0)
        self.module.toggle_dialog_checkbox(index=0, dialog_index=1)
        self.module.select_dialog_popup("HEVC", dialog_index=1)
        self.assertEqual(calls, [
            ("dialog.click", {"button": "Continue"}),
            ("dialog.click", {"index": 1, "dialogIndex": 2}),
            ("dialog.dismiss", {"action": "cancel"}),
            ("dialog.dismiss", {"action": "cancel", "dialogIndex": 1}),
            ("dialog.fill", {"value": "Name", "index": 0, "dialogIndex": 0}),
            ("dialog.checkbox", {"index": 0, "dialogIndex": 1}),
            ("dialog.popup", {"select": "HEVC", "popupIndex": 0, "dialogIndex": 1}),
        ])


if __name__ == "__main__":
    unittest.main()
