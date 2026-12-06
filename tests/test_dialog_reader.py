#!/usr/bin/env python3
"""The pop-up reader in Sources/Bridge/SpliceKitDialogReader.m.

detect_dialog listed buttons depth-first with checkboxes split off and no index, while
click_dialog_button(index=) counted breadth-first with checkboxes included, so the same
number could press a different button. Both now go through one collector.
tests/objc/dialog_reader_test.m builds the reader against real NSAlerts and windows (never
shown) and checks: the numbering detect reports is the numbering a click resolves; an
alert reads its exact message, informative text, buttons in NSAlert's order with return
codes and default/cancel marks, suppression checkbox and accessory text view; text views,
tables and pop-up menus are read; SwiftUI content is reported as unreadable; an ambiguous
partial title is refused with the candidates; the blocking message and the one-line
summary carry the pop-up's text; a window that is not on screen can still be pictured.
"""

import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
HARNESS = REPO_ROOT / "tests" / "objc" / "dialog_reader_test.m"
SOURCE = REPO_ROOT / "Sources" / "Bridge" / "SpliceKitDialogReader.m"


class TestDialogReader(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not shutil.which("clang"):
            raise unittest.SkipTest("clang is not installed")
        cls.tmp = tempfile.mkdtemp(prefix="splicekit-dialog-reader-test-")
        cls.binary = os.path.join(cls.tmp, "dialog_reader_test")
        cmd = ["clang", "-fobjc-arc", "-fmodules", "-mmacosx-version-min=14.0",
               "-fmodules-cache-path=" + os.path.join(cls.tmp, "modules"),
               "-I", str(SOURCE.parent), str(HARNESS), str(SOURCE),
               "-framework", "AppKit", "-o", cls.binary]
        built = subprocess.run(cmd, capture_output=True, text=True, timeout=300)
        if built.returncode != 0:
            raise AssertionError("building the test harness failed:\n" + built.stderr[-4000:])

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(getattr(cls, "tmp", ""), ignore_errors=True)

    def test_reader(self):
        result = subprocess.run([self.binary, "check"], capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "ok")


class TestDialogSourcesUseTheReader(unittest.TestCase):
    """Every dialog.* handler finds pop-ups and buttons through the shared reader."""

    def test_handlers_use_shared_candidates_and_collector(self):
        text = (REPO_ROOT / "Sources" / "Bridge" / "SpliceKitServerDialogs.m").read_text()
        for gone in ("SpliceKit_findButtonsInView", "SpliceKit_findDialogWindow",
                     "SpliceKit_collectUIElements", "fellBackToDefault"):
            self.assertNotIn(gone, text)
        for handler in ("SpliceKit_handleDialogClick", "SpliceKit_handleDialogFill",
                        "SpliceKit_handleDialogCheckbox", "SpliceKit_handleDialogPopup",
                        "SpliceKit_handleDialogDismiss"):
            start = text.index(f"NSDictionary *{handler}(NSDictionary *params) {{")
            end = text.find("\nNSDictionary *SpliceKit_handleDialog", start + 1)
            body = text[start:end if end > 0 else len(text)]
            self.assertIn("SpliceKitDialog_candidateAtIndex", body, handler)
            self.assertIn("SpliceKit_dialogIndexParam(params[@\"dialogIndex\"])", body, handler)

    @staticmethod
    def _handler_body(text, handler):
        start = text.index(f"NSDictionary *{handler}(NSDictionary *params) {{")
        return text[start:text.index("\n}\n", start)]

    def test_buttons_are_pressed_after_the_main_thread_call_returns(self):
        # A button that opens another modal window (New… opens a Save panel) would run
        # that window's modal loop inside the bridge's main-thread call. Click and dismiss
        # both press through the shared two-halves helper, which schedules the press and
        # can call it off (SpliceKit_dialogPressSoon's token).
        text = (REPO_ROOT / "Sources" / "Bridge" / "SpliceKitServerDialogs.m").read_text()
        self.assertIn("CFRunLoopPerformBlock(main, kCFRunLoopCommonModes", text)
        self.assertIn('pressToken[@"cancelled"] = @YES', text)
        for handler in ("SpliceKit_handleDialogClick", "SpliceKit_handleDialogDismiss"):
            body = self._handler_body(text, handler)
            self.assertIn("SpliceKit_dialogBeginPress(", body, handler)
            self.assertIn("SpliceKit_dialogFinishPress(", body, handler)
            # Never closes a pop-up's window (a comment may say why).
            self.assertIsNone(re.search(r"\[\w+ performClose:", body), handler)

    def test_dismiss_refuses_an_unknown_action(self):
        # An unknown word must not fall through to pressing the default button.
        body = self._handler_body(
            (REPO_ROOT / "Sources" / "Bridge" / "SpliceKitServerDialogs.m").read_text(),
            "SpliceKit_handleDialogDismiss")
        self.assertIn("Unknown action", body)

    def test_dispatcher_refusal_and_note_carry_the_dialog(self):
        text = (REPO_ROOT / "Sources" / "Bridge" / "SpliceKitServer.m").read_text()
        self.assertIn("SpliceKitDialog_blockingMessage(blocking, method)", text)
        self.assertIn('@"dialog": blocking', text)
        self.assertIn('out[@"pendingDialog"]', text)
        # The busy-method refusal is kept.
        self.assertIn("SpliceKit_methodIsAllowedWhileBusy(method)", text)

    def test_create_actions_report_what_opened(self):
        # New Project and New Event are sheets the dialog tools answer; they used to be
        # reported as a save/open file panel that only cancel could close.
        text = (REPO_ROOT / "Sources" / "Bridge" / "SpliceKitServerTimelineActions.m").read_text()
        fn = text[text.index("NSDictionary *SpliceKit_annotateCreateActionFilePanelPending("):]
        fn = fn[:fn.index("\n}\n")]
        self.assertIn("SpliceKit_frontBlockingDialogOnMain()", fn)   # looks at what opened
        self.assertIn("SpliceKit_withPendingDialog(", fn)            # and reports it

    def test_reader_is_built(self):
        sources = (REPO_ROOT / "Sources" / "SOURCES.txt").read_text().split()
        self.assertIn("Bridge/SpliceKitDialogReader.m", sources)


if __name__ == "__main__":
    unittest.main()
