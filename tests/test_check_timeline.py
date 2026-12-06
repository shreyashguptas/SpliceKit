#!/usr/bin/env python3
"""Offline tests for check_timeline: a timeline with one of each mistake planted is checked
against bridge answers shaped like timeline.getDetailedState (SpliceKitServerTimelineRead.m),
transcript.getState (SpliceKitTranscriptPanel getStateWithOptions:) and timeline.getClipInfo
(SpliceKitServerClipInfo.m). Every planted mistake is found, and nothing else is flagged."""
import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_mcp_tool_annotations import load_server_module  # noqa: E402
from support.fake_bridge import FakeBridgeMixin  # noqa: E402
from support.payloads import clip_info_response, cmtime  # noqa: E402

FPS = 24.0
FLASH_END = 14.0 + 2 / FPS      # a two-frame clip
GAP_END = FLASH_END + 2.0


def spine_item(index, name, handle, start, end, cls="FFAnchoredMediaComponent", video=True, audio=True,
               **extra):
    item = {
        "index": index, "class": cls, "name": name, "duration": cmtime(end - start, 2400), "lane": 0,
        "mediaType": 1, "selected": False, "handle": handle,
        "startTime": cmtime(start, 2400), "endTime": cmtime(end, 2400),
        "hasVideo": video, "hasAudio": audio,
    }
    if "Gap" not in cls and "Transition" not in cls:
        item["enabled"] = True
    item.update(extra)
    return item


def gap(index, handle, start, end):
    return spine_item(index, "Gap", handle, start, end, cls="FFAnchoredGapGeneratorComponent",
                      video=False, audio=False)


def connected(name, handle, start, end, lane, parent_index, cls="FFAnchoredMediaComponent", video=True,
              audio=False, **extra):
    item = {
        "class": cls, "name": name, "duration": cmtime(end - start, 2400), "lane": lane,
        "effectiveLane": lane, "mediaType": 1, "selected": False, "handle": handle,
        "parentHandle": "obj_parent", "parentIndex": parent_index, "depth": 0, "relation": "anchored",
        "hasVideo": video, "hasAudio": audio, "isConnectedStoryline": False, "isGap": False,
        "isTransition": False, "enabled": True,
        "startTime": cmtime(start, 2400), "endTime": cmtime(end, 2400), "timeSource": "effectiveRange",
    }
    item.update(extra)
    return item


def state(items, connected_items=()):
    end = max((i["endTime"]["seconds"] for i in items), default=0.0)
    return {
        "sequenceName": "Check Edit", "sequenceClass": "FFAnchoredSequence",
        "playheadTime": cmtime(0.0), "duration": cmtime(end, 2400),
        "frameDuration": {"value": 100, "timescale": 2400, "seconds": 1 / FPS}, "frameRate": FPS,
        "itemCount": len(items), "selectedCount": 0, "items": list(items),
        "connectedItems": list(connected_items), "connectedCount": len(connected_items),
    }


def planted_state():
    """One of each mistake: a gap at the start, a cut inside a word (A|B, both with audio:
    also a hard audio cut), a two-frame flash clip, an uncovered gap, a cut that removed the
    start of a word (gap|C), C's media file missing, a disabled clip D behind a transition,
    and a one-frame connected title."""
    items = [
        gap(0, "obj_g0", 0.0, 2.0),
        spine_item(1, "Interview A", "obj_a", 2.0, 8.0),
        spine_item(2, "Interview B", "obj_b", 8.0, 14.0),
        spine_item(3, "Flash", "obj_f", 14.0, FLASH_END, audio=False),
        gap(4, "obj_g1", FLASH_END, GAP_END),
        spine_item(5, "Interview C", "obj_c", GAP_END, 20.0),
        spine_item(6, "Cross Dissolve", "obj_t", 19.5, 20.5, cls="FFAnchoredTransition", video=True, audio=True),
        spine_item(7, "Interview D", "obj_d", 20.0, 26.0, enabled=False),
    ]
    conn = [
        connected("Lower Third", "obj_title", 22.0, 22.0 + 1 / FPS, 1, 7, cls="FFAnchoredTitle"),
        connected("Music Bed", "obj_music", 9.0, 26.0, -1, 2, video=False, audio=True),
    ]
    return state(items, conn)


def words_response(words, status="ready", primary_only=False):
    """transcript.getState with wordsOnly and fields: status, counts, source, the words."""
    return {
        "status": status, "visible": False, "wordCount": len(words), "silenceCount": 0,
        "silenceThreshold": 0.3, "frameRate": FPS, "source": {"mode": "timeline", **(
            {"primaryStorylineOnly": True} if primary_only else {})},
        "engine": "parakeet", "parakeetModel": "v3", "speakerDetectionAvailable": False,
        "speakerDetectionEnabled": False, "words": words,
    }


# The file support.payloads.clip_info_response gives every clip.
CLIP_MEDIA = "/Volumes/Media/interview_a.mov"


def word(index, text, start, end, source, path=CLIP_MEDIA):
    return {"index": index, "text": text, "startTime": round(start, 3), "endTime": round(end, 3),
            "sourceMediaTime": source, "sourceMediaPath": path}


PLANTED_WORDS = [
    word(0, "so", 2.5, 2.7, 100.5),
    word(1, "hello", 7.9, 8.2, 105.9),            # the cut at 8.0 falls inside it
    word(2, "there", 8.4, 8.7, 200.4),
    # C starts at 16.083 (after the gap); its first word was cut: placed from the clip's
    # first frame (16.083) while its neighbour says it starts at 15.9.
    # C's file is the one its clip info names (the missing /Volumes/Gone/c.mov).
    word(3, "really", GAP_END, 16.3, 310.0, path="/Volumes/Gone/c.mov"),
    word(4, "matters", 16.5, 16.9, 310.6, path="/Volumes/Gone/c.mov"),
    word(5, "now", 17.0, 17.3, 311.1, path="/Volumes/Gone/c.mov"),
]


class CheckTimelineTests(FakeBridgeMixin, unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.module = load_server_module()
        cls.tools = {tool["name"]: tool for tool in cls.module.mcp.tools}

    def _responder(self, st, words=None, missing=("obj_c",), transcript_status="ready", primary_only=False):
        def respond(method, params):
            if method == "timeline.getDetailedState":
                return st
            if method == "transcript.getState":
                return words_response(words or [], status=transcript_status, primary_only=primary_only)
            if method == "timeline.getClipInfo":
                r = clip_info_response(params)
                r.pop("frame", None)
                if params["handle"] in missing:
                    r["sourceMedia"] = dict(r["sourceMedia"], exists=False, path="/Volumes/Gone/c.mov")
                return r
            return {"error": f"unexpected {method}"}
        return respond

    def _findings(self, **kwargs):
        out = self.module.check_timeline(format="json", **kwargs)
        return json.loads(out)

    def test_registered_read_only(self):
        self.assertIn("check_timeline", self.tools)
        self.assertIn("check_timeline", self.module.READ_ONLY_TOOLS)

    def test_every_planted_mistake_is_found_and_nothing_else(self):
        calls = self._install_bridge(self._responder(planted_state(), PLANTED_WORDS))
        r = self._findings()
        got = sorted((f["kind"], f["severity"], round(f["seconds"], 2)) for f in r["findings"])
        expected = sorted([
            ("gap", "warning", 0.0),
            ("clipped_word", "warning", 8.0),
            ("hard_audio_cut", "info", 8.0),
            ("flash_frame", "error", 14.0),
            ("gap", "warning", round(FLASH_END, 2)),
            ("clipped_word", "warning", round(GAP_END, 2)),
            ("missing_media", "error", round(GAP_END, 2)),
            ("disabled_clip", "warning", 20.0),
            ("flash_frame", "warning", 22.0),
        ])
        self.assertEqual(got, expected, json.dumps(r["findings"], indent=1))

        # One timeline read, one transcript read, then one clip-info read per media clip.
        methods = [m for m, _ in calls]
        self.assertEqual(methods.count("timeline.getDetailedState"), 1)
        self.assertEqual(methods.count("transcript.getState"), 1)
        detailed = next(p for m, p in calls if m == "timeline.getDetailedState")
        self.assertEqual(detailed["include_markers"], False)
        self.assertGreaterEqual(detailed["limit"], 10000)
        tparams = next(p for m, p in calls if m == "transcript.getState")
        self.assertTrue(tparams["wordsOnly"])
        self.assertIn("sourceMediaTime", tparams["fields"])
        info_handles = sorted(p["handle"] for m, p in calls if m == "timeline.getClipInfo")
        self.assertEqual(info_handles, ["obj_a", "obj_b", "obj_c", "obj_d", "obj_f", "obj_music"])
        for m, p in calls:
            if m == "timeline.getClipInfo":
                self.assertFalse(p["includeFrame"])

        by = {(f["kind"], round(f["seconds"], 2)): f for f in r["findings"]}
        flash = by[("flash_frame", 14.0)]
        self.assertIn("2 frame(s)", flash["message"])
        self.assertEqual(flash["handles"], ["obj_f"])
        self.assertEqual(flash["timecode"], "00:00:14:00")
        self.assertIn("timeline_destructive_action(\"delete\")", flash["fix"])
        start_gap = by[("gap", 0.0)]
        self.assertIn("starts with", start_gap["message"])
        self.assertEqual(start_gap["endSeconds"], 2.0)
        straddle = by[("clipped_word", 8.0)]
        self.assertIn('"hello"', straddle["message"])
        self.assertIn("trim_clip", straddle["fix"])
        self.assertEqual(straddle["handles"], ["obj_a", "obj_b"])
        clamped = by[("clipped_word", round(GAP_END, 2))]
        self.assertIn('start of "really"', clamped["message"])
        self.assertIn("183 ms", clamped["message"])
        self.assertIn('trim_clip("obj_c", edge="start", delta_seconds=-0.20', clamped["fix"])
        self.assertEqual(by[("missing_media", round(GAP_END, 2))]["handles"], ["obj_c"])
        self.assertIn("/Volumes/Gone/c.mov", by[("missing_media", round(GAP_END, 2))]["message"])
        self.assertIn("timeline_edit_action(\"disable\")", by[("disabled_clip", 20.0)]["fix"])
        self.assertIn("lane 1", by[("flash_frame", 22.0)]["message"])
        self.assertIn("get_audio_levels(\"obj_a\")", by[("hard_audio_cut", 8.0)]["fix"])
        self.assertEqual(r["counts"]["flash_frame"], {"error": 1, "warning": 1})

    def test_text_answer_has_a_summary_per_kind_and_the_findings(self):
        self._install_bridge(self._responder(planted_state(), PLANTED_WORDS))
        out = self.module.check_timeline()
        self.assertIn("check_timeline: 'Check Edit'", out)
        self.assertIn("24 fps", out)
        self.assertIn("transcript ready (6 words read)", out)
        self.assertIn("Summary:", out)
        self.assertIn("  flash_frame: 2 (1 error, 1 warning)", out)
        self.assertIn("  gap: 2 (2 warnings)", out)
        self.assertIn("  hard_audio_cut: 1 (1 info)", out)
        self.assertIn("[error] 14.000s 00:00:14:00  flash_frame:", out)
        self.assertIn("fix: ", out)
        self.assertNotIn("No problems found", out)

    def test_clean_timeline_says_no_problems_found(self):
        items = [spine_item(0, "A", "obj_a", 0.0, 10.0), spine_item(1, "B", "obj_b", 10.0, 20.0)]
        words = [word(0, "one", 1.0, 1.3, 1.0), word(1, "two", 9.5, 9.8, 9.5), word(2, "three", 10.2, 10.6, 50.2)]
        self._install_bridge(self._responder(state(items), words, missing=()))
        out = self.module.check_timeline(check_audio=False)
        self.assertIn("No problems found.", out)
        self.assertNotIn("Findings", out)

    def test_only_info_notes_still_reads_no_problems(self):
        items = [spine_item(0, "A", "obj_a", 0.0, 10.0), spine_item(1, "B", "obj_b", 10.0, 20.0)]
        self._install_bridge(self._responder(state(items), [], missing=()))
        out = self.module.check_timeline()
        self.assertIn("No problems found (no errors or warnings); 1 note(s) below.", out)
        self.assertIn("hard_audio_cut", out)

    def test_range_limits_the_findings(self):
        self._install_bridge(self._responder(planted_state(), PLANTED_WORDS))
        r = self._findings(start_seconds=13.0, end_seconds=15.0)
        kinds = sorted((f["kind"], round(f["seconds"], 2)) for f in r["findings"])
        self.assertEqual(kinds, [("flash_frame", 14.0), ("gap", round(FLASH_END, 2))])

    def test_range_is_passed_to_the_transcript_read(self):
        calls = self._install_bridge(self._responder(planted_state(), PLANTED_WORDS))
        self.module.check_timeline(start_seconds=13.0, end_seconds=15.0)
        tparams = next(p for m, p in calls if m == "transcript.getState")
        self.assertEqual(tparams["startSeconds"], 12.0)
        self.assertEqual(tparams["endSeconds"], 16.0)

    def test_min_clip_frames(self):
        self._install_bridge(self._responder(planted_state(), PLANTED_WORDS))
        r = self._findings(min_clip_frames=1)
        self.assertNotIn("flash_frame", r["counts"])

    def test_transcript_not_ready_is_a_note_not_a_finding(self):
        self._install_bridge(self._responder(planted_state(), PLANTED_WORDS, transcript_status="idle"))
        out = self.module.check_timeline()
        self.assertIn("transcript: idle", out)
        self.assertIn("NOTE: clipped words not checked", out)
        self.assertIn("open_transcript()", out)
        self.assertNotIn("clipped_word", out)

    def test_switches_skip_their_reads(self):
        calls = self._install_bridge(self._responder(planted_state(), PLANTED_WORDS))
        r = self._findings(check_words=False, check_audio=False, check_media=False)
        methods = [m for m, _ in calls]
        self.assertEqual(methods, ["timeline.getDetailedState"])
        for kind in ("clipped_word", "hard_audio_cut", "missing_media"):
            self.assertNotIn(kind, r["counts"])

    def test_through_edit_and_connected_dialogue_lower_a_split_word_to_info(self):
        # A blade with nothing removed: the same clip name on both sides.
        items = [spine_item(0, "Talk", "obj_1", 0.0, 5.0), spine_item(1, "Talk", "obj_2", 5.0, 10.0)]
        words = [word(0, "across", 4.9, 5.2, 4.9)]
        self._install_bridge(self._responder(state(items), words, missing=()))
        r = self._findings(check_audio=False)
        self.assertEqual([(f["kind"], f["severity"]) for f in r["findings"]], [("clipped_word", "info")])
        self.assertIn("through edit", r["findings"][0]["message"])

        # Different clips, but a connected clip with audio plays across the cut.
        items = [spine_item(0, "A", "obj_1", 0.0, 5.0), spine_item(1, "B", "obj_2", 5.0, 10.0)]
        lav = connected("Lav", "obj_lav", 0.0, 10.0, -1, 0, video=False, audio=True)
        self._install_bridge(self._responder(state(items, [lav]), words, missing=()))
        r = self._findings(check_audio=False)
        self.assertEqual([(f["kind"], f["severity"]) for f in r["findings"]], [("clipped_word", "info")])
        self.assertIn("connected clip 'Lav'", r["findings"][0]["message"])

    def test_a_connected_voice_overs_words_are_not_cut_by_a_picture_cut(self):
        # Live (the AI-edit fixture): the voice-over is a connected clip of speech.wav and the
        # cuts are between clips of colors.mov. Its words sit across those cuts untouched.
        items = [spine_item(0, "A", "obj_1", 0.0, 5.0), spine_item(1, "B", "obj_2", 5.0, 10.0)]
        vo = connected("VO", "obj_vo", 0.0, 10.0, -1, 0, video=False, audio=True)
        words = [word(0, "across", 4.9, 5.2, 4.9, path="/Volumes/Media/speech.wav")]
        self._install_bridge(self._responder(state(items, [vo]), words, missing=()))
        self.assertEqual(self._findings(check_audio=False)["findings"], [])
        # Without the media check the files are unknown, and it is reported as before.
        self._install_bridge(self._responder(state(items, [vo]), words, missing=()))
        r = self._findings(check_audio=False, check_media=False)
        self.assertEqual([(f["kind"], f["severity"]) for f in r["findings"]], [("clipped_word", "info")])

    def test_word_starting_on_a_cut_with_nothing_lost_is_not_flagged(self):
        items = [spine_item(0, "A", "obj_1", 0.0, 5.0), spine_item(1, "B", "obj_2", 5.0, 10.0)]
        # Starts on the cut and its neighbour agrees: the editor cut on the word's start.
        words = [word(0, "clean", 5.0, 5.3, 40.0), word(1, "start", 5.4, 5.7, 40.4)]
        self._install_bridge(self._responder(state(items), words, missing=()))
        r = self._findings(check_audio=False)
        self.assertEqual(r["findings"], [])

    def test_retimed_clip_uses_the_word_rate(self):
        # B plays at 200%: half a timeline second per source second. The first word starts on
        # the cut and its neighbours (at that rate) agree, so nothing was lost; read at 100%
        # they would put its start 0.25 s before the cut.
        items = [spine_item(0, "A", "obj_1", 0.0, 5.0), spine_item(1, "B", "obj_2", 5.0, 15.0)]
        words = [word(0, "fast", 5.0, 5.2, 40.0), word(1, "motion", 5.25, 5.45, 40.5),
                 word(2, "words", 5.5, 5.7, 41.0)]
        self._install_bridge(self._responder(state(items), words, missing=()))
        self.assertEqual(self._findings(check_audio=False)["findings"], [])

    def test_gap_covered_by_connected_video_is_info_and_end_gap_named(self):
        items = [spine_item(0, "A", "obj_a", 0.0, 5.0, audio=False), gap(1, "obj_g", 5.0, 8.0),
                 spine_item(2, "B", "obj_b", 8.0, 12.0, audio=False), gap(3, "obj_g2", 12.0, 13.0)]
        broll = connected("B-roll", "obj_br", 4.5, 8.5, 1, 0)
        self._install_bridge(self._responder(state(items, [broll]), [], missing=()))
        r = self._findings()
        gaps = [(f["severity"], f["seconds"]) for f in r["findings"] if f["kind"] == "gap"]
        self.assertEqual(gaps, [("info", 5.0), ("warning", 12.0)])
        end_gap = [f for f in r["findings"] if f["kind"] == "gap" and f["seconds"] == 12.0][0]
        self.assertIn("ends with", end_gap["message"])

    def test_bridge_error(self):
        self._install_bridge(lambda m, p: {"error": "No active timeline module. Is a project open?"})
        self.assertEqual(self.module.check_timeline(), "Error: No active timeline module. Is a project open?")

    def test_timecode(self):
        self.assertEqual(self.module._timecode(3661.5, 24.0), "01:01:01:12")
        self.assertEqual(self.module._timecode(1.0, 29.97), "00:00:00:29")
        self.assertEqual(self.module._timecode(1.0, None), "")


if __name__ == "__main__":
    unittest.main()
