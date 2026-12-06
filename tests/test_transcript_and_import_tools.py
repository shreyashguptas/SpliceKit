#!/usr/bin/env python3
"""Offline tests for the transcript paging and FCPXML-import-job tools.

Covers open_transcript's forwarding (file URL, primary_storyline_only), get_transcript's
paging / field parameters and rendering (skipped clips, progress, next page), and
import_fcpxml's job flow (path forwarding, polling until done, a job still running when
the wait ends) plus import_fcpxml_status.
"""
import json
import os
import sys
import tempfile
import unittest
from unittest import mock
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_mcp_tool_annotations import load_server_module  # noqa: E402
from support.fake_bridge import FakeBridgeMixin  # noqa: E402


class TranscriptAndImportToolTests(FakeBridgeMixin, unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.module = load_server_module()

    # ── open_transcript ───────────────────────────────────────────────────

    def test_open_transcript_forwards_file_url_and_primary_only(self):
        calls = self._install_bridge(lambda m, p: {"status": "ok"})
        self.module.open_transcript(file_url="file:///Users/me/a%20b.wav", force_retranscribe=True)
        self.module.open_transcript(primary_storyline_only=True)
        self.module.open_transcript()
        self.assertEqual(calls, [
            ("transcript.open", {"fileURL": "file:///Users/me/a%20b.wav", "forceRetranscribe": True}),
            ("transcript.open", {"primaryStorylineOnly": True}),
            ("transcript.open", {}),
        ])

    def _fake_clock(self):
        """time.monotonic advances only when the tool sleeps."""
        now = [0.0]
        return (mock.patch("time.monotonic", lambda: now[0]),
                mock.patch("time.sleep", lambda s: now.__setitem__(0, now[0] + s)))

    def test_open_transcript_wait_polls_until_ready(self):
        states = iter([{"status": "transcribing", "progress": {"completed": 0, "total": 1}},
                       {"status": "ready", "wordCount": 42, "silenceCount": 3}])

        def responder(method, params):
            if method == "transcript.open":
                return {"status": "ok", "message": "Transcription started.", "transcriptionStarted": True}
            return next(states)

        calls = self._install_bridge(responder)
        clock, sleep = self._fake_clock()
        with clock, sleep:
            out = self.module.open_transcript(wait=True)
        self.assertEqual([c[0] for c in calls], ["transcript.open", "transcript.getState", "transcript.getState"])
        self.assertEqual(calls[1][1]["limit"], 1)          # polls cheaply
        self.assertIn("Status: ready", out)
        self.assertIn("Words: 42", out)
        self.assertIn("get_transcript(path=...)", out)

    def test_open_transcript_wait_reports_error_and_timeout(self):
        self._install_bridge(lambda m, p: {"status": "ok"} if m == "transcript.open"
                             else {"status": "error", "errorMessage": "model missing"})
        clock, sleep = self._fake_clock()
        with clock, sleep:
            self.assertIn("Error: model missing", self.module.open_transcript(wait=True))

        self._install_bridge(lambda m, p: {"status": "ok"} if m == "transcript.open"
                             else {"status": "transcribing"})
        with clock, sleep:
            out = self.module.open_transcript(wait=True, timeout_seconds=20)
        self.assertIn("Still transcribing after 20s", out)
        self.assertIn("open_transcript(wait=True) waits again", out)

    def test_open_transcript_wait_gives_up_on_a_run_that_never_starts(self):
        self._install_bridge(lambda m, p: {"status": "ok"} if m == "transcript.open"
                             else {"status": "idle"})
        clock, sleep = self._fake_clock()
        with clock, sleep:
            out = self.module.open_transcript(wait=True, timeout_seconds=600)
        self.assertIn("No transcription is running", out)

    def test_open_transcript_without_wait_returns_at_once(self):
        calls = self._install_bridge(lambda m, p: {"status": "ok"})
        self.module.open_transcript()
        self.assertEqual([c[0] for c in calls], ["transcript.open"])

    # ── get_transcript ────────────────────────────────────────────────────

    def test_get_transcript_path_writes_every_word(self):
        state = {"status": "ready", "wordCount": 2, "silenceCount": 0,
                 "words": [{"index": 0, "text": "Hello", "startTime": 1.0, "endTime": 1.5},
                           {"index": 1, "text": "world", "startTime": 1.6, "endTime": 2.0}]}
        calls = self._install_bridge(lambda m, p: state)
        with tempfile.TemporaryDirectory() as tmp:
            text_path = os.path.join(tmp, "sub", "t.txt")
            out = self.module.get_transcript(path=text_path, offset=7, limit=1)
            self.assertNotIn("limit", calls[0][1])          # every word, not one page
            self.assertEqual(calls[0][1]["offset"], 0)
            self.assertIn(f"Wrote 2 words and 0 silences", out)
            self.assertIn(text_path, out)
            self.assertNotIn('"Hello"', out)                 # the words are in the file
            self.assertIn('"world"', Path(text_path).read_text())

            json_path = os.path.join(tmp, "t.json")
            self.module.get_transcript(path=json_path)
            self.assertEqual(json.loads(Path(json_path).read_text())["words"][1]["text"], "world")

            self.assertIn("is a folder", self.module.get_transcript(path=tmp))


    def test_get_transcript_forwards_paging_and_fields(self):
        calls = self._install_bridge(lambda m, p: {"status": "ready", "wordCount": 0})
        self.module.get_transcript(start_seconds=60, end_seconds=120, offset=5, limit=50,
                                   fields="text, startTime", words_only=True)
        self.assertEqual(calls, [("transcript.getState", {
            "offset": 5, "limit": 50, "startSeconds": 60.0, "endSeconds": 120.0,
            "fields": ["text", "startTime"], "wordsOnly": True,
            "includeSilences": False, "includeText": False,
        })])

    def test_get_transcript_default_is_one_page_without_panel_text(self):
        calls = self._install_bridge(lambda m, p: {"status": "ready", "wordCount": 0})
        self.module.get_transcript()
        self.assertEqual(calls[0][1], {"offset": 0, "limit": 1000,
                                       "includeSilences": True, "includeText": False})

    def test_get_transcript_renders_skipped_progress_and_next_page(self):
        state = {
            "status": "ready", "wordCount": 3, "silenceCount": 0, "silenceThreshold": 0.3,
            "source": {"mode": "timeline", "primaryStorylineOnly": True},
            "frameRate": None, "frameRateNote": "unknown (no timeline transcribed yet); timecodes use 24 fps",
            "skippedClips": [{"name": "SCREEN", "timelineStart": 5.0, "connected": True,
                              "reason": "no audio track"}],
            "words": [{"index": 0, "text": "Hello", "startTime": 1.0, "endTime": 1.5}],
            "wordsMatched": 3, "wordsOffset": 0, "wordsReturned": 1, "nextOffset": 1,
        }
        self._install_bridge(lambda m, p: state)
        out = self.module.get_transcript(limit=1, fields="text,startTime")
        self.assertIn("Source: timeline (primary storyline only)", out)
        self.assertIn("Frame rate: unknown", out)
        self.assertIn("5.00s [connected] SCREEN: no audio track", out)
        self.assertIn("text='Hello' startTime=1.000", out)
        self.assertIn("More words: get_transcript(offset=1, limit=1)", out)
        self.assertIn("PARTIAL: this answer lists words 0–0 of 3; next page: get_transcript(offset=1)", out)

    def test_get_transcript_progress_line(self):
        self._install_bridge(lambda m, p: {
            "status": "transcribing", "wordCount": 0,
            "progress": {"completed": 1, "total": 4, "fraction": 0.5,
                         "message": "Transcribing 2/4: b.mov...", "elapsedSeconds": 12.5}})
        out = self.module.get_transcript()
        self.assertIn("Progress: 1/4 files, 50% — Transcribing 2/4: b.mov... (12.5s elapsed)", out)

    def test_get_transcript_json_format(self):
        self._install_bridge(lambda m, p: {"status": "ready", "wordCount": 0})
        self.assertEqual(self.module.get_transcript(format="json"), '{"status":"ready","wordCount":0}')

    # ── import_fcpxml ─────────────────────────────────────────────────────

    def test_import_fcpxml_path_polls_job_until_done(self):
        states = iter([{"jobId": "j1", "state": "running"},
                       {"jobId": "j1", "state": "ok", "elapsedSeconds": 1.2,
                        "result": {"library": "/L.fcpbundle", "libraryChosenBy": "<library location> in the XML"}}])

        def responder(method, params):
            if method == "fcpxml.import":
                return {"status": "started", "jobId": "j1"}
            return next(states)

        calls = self._install_bridge(responder)
        with mock.patch.object(self.module.time, "sleep", lambda s: None):
            out = self.module.import_fcpxml(path="~/x.fcpxml", wait_seconds=30)
        self.assertEqual(calls[0], ("fcpxml.import", {"internal": True, "async": True, "path": "~/x.fcpxml"}))
        self.assertEqual([c[0] for c in calls[1:]], ["fcpxml.importStatus", "fcpxml.importStatus"])
        self.assertIn("Import job j1: ok after 1.2s", out)
        self.assertIn("library: /L.fcpbundle (chosen by <library location> in the XML)", out)

    def test_import_fcpxml_still_running_gives_job_id(self):
        def responder(method, params):
            if method == "fcpxml.import":
                return {"status": "started", "jobId": "j2"}
            return {"jobId": "j2", "state": "running", "elapsedSeconds": 3.0,
                    "windows": [{"title": "Import XML"}, {"title": "Final Cut Pro"}]}

        self._install_bridge(responder)
        out = self.module.import_fcpxml(xml="<fcpxml/>", wait_seconds=0)
        self.assertIn("Import job j2: running", out)
        self.assertIn("an import progress sheet is up", out)
        self.assertIn('import_fcpxml_status(job_id="j2")', out)

    def test_import_fcpxml_status_reports_error(self):
        self._install_bridge(lambda m, p: {"jobId": "j3", "state": "error",
                                           "importError": "Import error: The operation was cancelled."})
        out = self.module.import_fcpxml_status(job_id="j3")
        self.assertIn("Import job j3: error", out)
        self.assertIn("error: Import error: The operation was cancelled.", out)

    def test_import_warning_explains_media_that_starts_at_another_timecode(self):
        # Live, FCP 13 imported an asset-clip whose asset said start="0s" for a file whose
        # timecode starts at 01:00:00:00 as an empty project, with only this warning.
        xml = ('<?xml version="1.0"?><fcpxml version="1.11"><resources>'
               '<asset id="r2" name="tc" start="0s" duration="5s"/></resources>'
               '<event name="E"><project name="P"><sequence><spine>'
               '<asset-clip ref="r2" name="tc" start="0s" duration="5s"/>'
               '</spine></sequence></project></event></fcpxml>')
        warning = ("The dragged XML could not be imported. \u2014 Invalid edit with no respective "
                   "media. (/fcpxml[1]/event[1]/project[1]/sequence[1]/spine[1]/asset-clip[1])")
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "a.fcpxml")
            with open(path, "w") as f:
                f.write(xml)
            self._install_bridge(lambda m, p: {"jobId": "j4", "state": "ok", "path": path,
                                               "result": {"warnings": [warning]}})
            out = self.module.import_fcpxml_status(job_id="j4")
        self.assertIn("import warnings (1;", out)
        self.assertIn('Why: asset-clip "tc" (start=0s, duration=5s) uses asset r2 (start=0s', out)
        self.assertIn('start="3600s" for 01:00:00:00', out)
        # Without the file, the general reason; another warning gets none.
        self.assertIn("timecode does not start at 0",
                      self.module._explain_import_warning(warning, "/nonexistent.fcpxml"))
        self.assertEqual(self.module._explain_import_warning("Some other warning", ""), "")


    # ── import_media ──────────────────────────────────────────────────────

    def test_import_media_copies_by_default_and_links_on_request(self):
        calls = self._install_bridge(lambda m, p: {"status": "ok", "imported": []})
        self.module.import_media(path="/m/a.mov", event="E")
        self.module.import_media(paths=["/m/b.mov"], media="Link")
        self.assertEqual(calls[0], ("media.importFile", {"paths": ["/m/a.mov"], "media": "copy", "event": "E"}))
        self.assertEqual(calls[1][1]["media"], "link")
        self.assertIn('media must be "copy" or "link"', self.module.import_media(path="/m/c.mov", media="move"))
        self.assertEqual(len(calls), 2)

    def test_import_media_source_maps_copy_and_link_the_way_fcp_does(self):
        # Checked live on FCP 13: manageFileType 0 copies into the library, 1 leaves the
        # file in place (a symlink in Original Media). The old docs said the reverse.
        src = (Path(__file__).resolve().parents[1] / "Sources" / "Bridge" / "SpliceKitServerBrowser.m").read_text()
        self.assertIn('[media isEqualToString:@"copy"]) manageFileType = 0;', src)
        self.assertIn('[media isEqualToString:@"link"]) manageFileType = 1;', src)

    def test_capture_clip_frame_caps_render_timeout(self):
        calls = self._install_bridge(lambda m, p: {"status": "ok", "handle": "obj_1"})
        self.module.capture_clip_frame("obj_1", render_timeout=40)
        self.assertEqual(calls[0][1]["renderTimeout"], 15.0)
        self.assertEqual(calls[0][1]["timeout"], 40.0)


if __name__ == "__main__":
    unittest.main()
