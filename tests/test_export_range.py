#!/usr/bin/env python3
"""export_range / export_status / batch_export's job, against a fake bridge.

export_range sends the range, kind and path to timeline.exportRange and then polls
timeline.exportStatus until the job ends or its wait runs out; export_status reports one
job, or every job when none is named. The bridge side is checked live (the files' lengths
match the range to the frame); here, what the tools send and how they report it, and that
the share module keeps the rules the live checks found.
"""
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_mcp_tool_annotations import load_server_module  # noqa: E402
from support.fake_bridge import FakeBridgeMixin  # noqa: E402

REPO = Path(__file__).resolve().parents[1]
SHARE = REPO / "Sources" / "Bridge" / "SpliceKitServerShare.m"


def _done(job="export-1", state="done", **extra):
    r = {"jobId": job, "kind": "audio", "state": state, "percentDone": 100 if state == "done" else 40,
         "start": 1.0, "end": 3.0, "operations": 1, "finished": 1 if state == "done" else 0,
         "files": [{"path": "/x/QA 1.00-3.00.wav", "exists": state == "done", "bytes": 384000,
                    "durationSeconds": 2.0}]}
    r.update(extra)
    return r


class ExportRangeToolTests(FakeBridgeMixin, unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.module = load_server_module()

    def _fake_clock(self):
        now = [0.0]
        return (mock.patch("time.monotonic", lambda: now[0]),
                mock.patch("time.sleep", lambda s: now.__setitem__(0, now[0] + s)))

    def test_sends_the_range_and_waits_until_done(self):
        states = iter([_done(state="running"), _done()])

        def responder(method, params):
            if method == "timeline.exportRange":
                return {"status": "queued", "jobId": "export-1", "start": 1.0, "end": 3.0,
                        "files": ["/x/QA 1.00-3.00.wav"]}
            return next(states)

        calls = self._install_bridge(responder)
        clock, sleep = self._fake_clock()
        with clock, sleep:
            out = self.module.export_range(1, 3, kind="Audio", path="/x/")
        self.assertEqual(calls[0], ("timeline.exportRange",
                                    {"start": 1.0, "end": 3.0, "kind": "audio", "path": "/x/"}))
        self.assertEqual([c[0] for c in calls[1:]], ["timeline.exportStatus"] * 2)
        self.assertEqual(calls[1][1], {"jobId": "export-1"})
        self.assertIn("Export export-1: done (100%)", out)
        self.assertIn("/x/QA 1.00-3.00.wav (384000 bytes, 2.000s)", out)

    def test_still_running_when_the_wait_ends(self):
        def responder(method, params):
            if method == "timeline.exportRange":
                return {"status": "queued", "jobId": "export-2", "files": []}
            return _done("export-2", state="running")

        self._install_bridge(responder)
        clock, sleep = self._fake_clock()
        with clock, sleep:
            out = self.module.export_range(0, 10, kind="video", wait_seconds=5)
        self.assertIn("Still running after 5s", out)
        self.assertIn('export_status("export-2")', out)
        self.assertIn("(not written yet)", out)

    def test_no_wait_returns_the_job(self):
        calls = self._install_bridge(lambda m, p: {"status": "queued", "jobId": "export-3",
                                                    "start": 0.0, "end": 1.0, "files": ["/x/a.wav"]})
        out = self.module.export_range(0, 1, wait_seconds=0)
        self.assertEqual([c[0] for c in calls], ["timeline.exportRange"])
        self.assertIn("Export export-3 queued", out)
        self.assertIn("/x/a.wav", out)

    def test_refuses_an_unknown_kind_without_calling(self):
        calls = self._install_bridge(lambda m, p: {})
        self.assertIn("kind must be", self.module.export_range(0, 1, kind="mp3"))
        self.assertEqual(calls, [])

    def test_bridge_error_and_failed_job(self):
        self._install_bridge(lambda m, p: {"error": "No sequence in timeline"})
        self.assertEqual(self.module.export_range(0, 1), "Error: No sequence in timeline")

        def responder(method, params):
            if method == "timeline.exportRange":
                return {"status": "queued", "jobId": "export-4", "files": []}
            return _done("export-4", state="failed", errors=["Disk full"])
        self._install_bridge(responder)
        clock, sleep = self._fake_clock()
        with clock, sleep:
            out = self.module.export_range(0, 1)
        self.assertIn("failed", out)
        self.assertIn("ERROR: Disk full", out)

    def test_export_status_one_job_and_all_jobs(self):
        calls = self._install_bridge(lambda m, p: _done() if p.get("jobId") else
                                     {"jobs": [_done("export-2"), _done("export-1")], "count": 2})
        self.assertIn("Export export-1: done", self.module.export_status("export-1"))
        listing = self.module.export_status()
        self.assertEqual(calls[-1], ("timeline.exportStatus", {}))
        self.assertLess(listing.index("export-2"), listing.index("export-1"))

        self._install_bridge(lambda m, p: {"jobs": [], "count": 0})
        self.assertEqual(self.module.export_status(), "No exports since Final Cut Pro started.")

    def test_batch_export_names_its_job(self):
        self._install_bridge(lambda m, p: {"status": "ok", "jobId": "export-9", "folder": "/x",
                                           "exported": 1, "total": 1, "clips": []})
        out = self.module.batch_export(folder="/x")
        self.assertIn('Job: export-9 -- export_status("export-9")', out)


class ShareModuleRules(unittest.TestCase):
    """What the live checks found, kept in the source."""

    @classmethod
    def setUpClass(cls):
        cls.text = SHARE.read_text()

    def test_out_mark_is_one_frame_before_the_end(self):
        # The out mark includes the frame under it: marking 1 s and 3 s exported 61 frames.
        self.assertIn("lastFrame = CMTimeSubtract(end, frame)", self.text)
        self.assertIn('SpliceKit_seekAndMark(timeline, lastFrame, @"setSelectionEnd:")', self.text)

    def test_finished_is_read_from_the_background_task(self):
        # FFBackgroundShareOperation is not an NSOperation; its bgTask is.
        self.assertIn('NSSelectorFromString(@"bgTask")', self.text)
        self.assertIn("task.isFinished", self.text)

    def test_user_destinations_are_copied_not_changed(self):
        body = self.text[self.text.index("static id SpliceKit_exportRangeDestination("):]
        body = body[:body.index("\n}\n")]
        self.assertIn("[base copy]", body)
        self.assertNotIn("defaultUserDestination", body)

    def test_opening_files_is_suppressed_only_inside_export_folders(self):
        # The old batch export suppressed every reveal / openURLs app-wide once a count
        # had gone up, and the count never came down when nothing was opened.
        self.assertNotIn("sBatchExportPendingCount", self.text)
        for fn in ("SpliceKit_share_openURL(", "SpliceKit_share_revealURLs(",
                   "SpliceKit_share_openURLConfig(", "SpliceKit_share_openURLs(",
                   "SpliceKit_share_openFile("):
            body = self.text[self.text.index("static ", self.text.index(fn) - 20):]
            body = body[:body.index("\n}\n")]
            self.assertRegex(body, r"SpliceKit_share(Path|URLs)AreBeingExported|SpliceKit_sharePathIsBeingExported", fn)

    def test_module_is_built(self):
        sources = (REPO / "Sources" / "SOURCES.txt").read_text().split()
        self.assertIn("Bridge/SpliceKitServerShare.m", sources)
        clip_info = (REPO / "Sources" / "Bridge" / "SpliceKitServerClipInfo.m").read_text()
        self.assertNotIn("SpliceKit_handleBatchExport", clip_info)


if __name__ == "__main__":
    unittest.main()
