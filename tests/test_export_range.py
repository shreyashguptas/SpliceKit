#!/usr/bin/env python3
"""export_range / export_status / batch_export's job, against a fake bridge.

export_range sends the range, kind and path to timeline.exportRange and then polls
timeline.exportStatus until the job ends or its wait runs out; export_status reports one
job, or every job when none is named. The bridge side is checked live (the files' lengths
match the range to the frame); here, what the tools send and how they report it, and that
the share module keeps the rules the live checks found.
"""
import os
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_mcp_tool_annotations import load_server_module  # noqa: E402
from support.fake_bridge import FakeBridgeMixin  # noqa: E402
from support.server_loader import set_package_global  # noqa: E402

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


def _measured(path, **kwargs):
    """A stand-in for loudness._measure_file: what the helper answers for a quiet mix."""
    _measured.paths.append(path)
    return {"mix": {"file": os.path.basename(path), "start": 0.0, "end": 2.0, "sampleRate": 48000,
                    "channels": 2, "integratedLUFS": -33.0, "truePeakDBTP": -33.0, "samplePeakDBFS": -33.0,
                    "truePeakAt": 0.0, "lra": None, "shortTermMax": None, "momentaryMax": -33.0,
                    "momentaryMaxAt": 0.3, "curve": [], "flags": {}},
            "settings": {"targetLUFS": kwargs.get("target_lufs", -14.0)}}


class RenderedRangeTests(FakeBridgeMixin, unittest.TestCase):
    """review_range and measure_loudness(from_timeline=True) render the range with
    export_range's pipeline, measure the WAV and remove it."""

    @classmethod
    def setUpClass(cls):
        cls.module = load_server_module()
        cls.lmod = cls.module._package_modules["splicekit_mcp.tools.loudness"]

    def setUp(self):
        _measured.paths = []
        self._orig = self.lmod._measure_file
        set_package_global(self.module, "_measure_file", _measured)
        self._orig_report = self.lmod._loudness_report
        set_package_global(self.module, "_loudness_report",
                           lambda data, detail: f"Loudness\nMix: {data['mix']['file']}\n  Integrated: -33.0 LUFS")

    def tearDown(self):
        set_package_global(self.module, "_measure_file", self._orig)
        set_package_global(self.module, "_loudness_report", self._orig_report)

    def _responder(self, written):
        def respond(method, params):
            if method == "timeline.exportRange":
                Path(params["path"]).write_bytes(b"RIFF")     # FCP writes the file
                written.append(params["path"])
                return {"status": "queued", "jobId": "export-7", "files": [params["path"]]}
            if method == "timeline.exportStatus":
                return {"jobId": "export-7", "state": "done", "percentDone": 100,
                        "files": [{"path": written[-1], "exists": True, "bytes": 4}]}
            if method == "timeline.getDetailedState":
                return {"sequenceName": "P", "frameRate": 30, "duration": {"seconds": 20.0},
                        "items": [{"class": "FFAnchoredCollection", "name": "A", "handle": "obj_1",
                                   "startTime": {"seconds": 0.0}, "endTime": {"seconds": 20.0},
                                   "hasVideo": True, "hasAudio": True}],
                        "connectedItems": []}
            if method == "transcript.getState":
                return {"status": "ready", "words": [
                    {"text": "hello", "startTime": 1.2, "endTime": 1.5},
                    {"text": "outside", "startTime": 9.0, "endTime": 9.4}]}
            if method == "timeline.getClipInfo":
                return {"sourceMedia": {"exists": True, "path": "/m/a.mov"}}
            return {"error": f"unexpected {method}"}
        return respond

    def test_measure_loudness_from_timeline_renders_measures_and_removes(self):
        written = []
        calls = self._install_bridge(self._responder(written))
        out = self.module.measure_loudness(from_timeline=True, start_seconds=0, end_seconds=2, target_lufs=-33)
        self.assertEqual(calls[0][0], "timeline.exportRange")
        self.assertEqual((calls[0][1]["start"], calls[0][1]["end"], calls[0][1]["kind"]), (0.0, 2.0, "audio"))
        self.assertEqual(_measured.paths, written)
        self.assertFalse(os.path.exists(os.path.dirname(written[0])))    # the temporary folder is gone
        self.assertIn("Timeline 0.000s - 2.000s, rendered by Final Cut Pro", out)
        self.assertIn("-33.0 LUFS", out)

    def test_measure_loudness_from_timeline_defaults_to_the_whole_project(self):
        written = []
        calls = self._install_bridge(self._responder(written))
        self.module.measure_loudness(from_timeline=True)
        export = next(p for m, p in calls if m == "timeline.exportRange")
        self.assertEqual((export["start"], export["end"]), (0.0, 20.0))
        self.assertIn("leave path", self.module.measure_loudness(path="/x.wav", from_timeline=True))

    def test_review_range_puts_the_pieces_together(self):
        written = []
        calls = self._install_bridge(self._responder(written))
        out = self.module.review_range(1.0, 3.0, frames=0)
        self.assertIn("Review of 'P' 1.000s - 3.000s", out)
        self.assertIn("lane 0: 'A' 0.000s - 20.000s (obj_1)", out)
        self.assertIn("Words (1): hello", out)           # only the words inside the range
        self.assertIn("Sound (the range rendered by Final Cut Pro; times count from 1.000s):", out)
        self.assertIn("Check: no problems found", out)
        self.assertFalse(os.path.exists(os.path.dirname(written[0])))
        self.assertNotIn("timeline.captureClipFrame", [m for m, _ in calls])

    def test_review_range_refuses_an_empty_range(self):
        calls = self._install_bridge(lambda m, p: {})
        self.assertIn("Error", self.module.review_range(5, 5))
        self.assertEqual(calls, [])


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
