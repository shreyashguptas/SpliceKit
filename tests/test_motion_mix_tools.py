#!/usr/bin/env python3
"""Offline checks for the motion and mix tools (set_keyframes, get_keyframes,
clear_keyframes, set_clip_volume, set_audio_fades, duck_audio, set_audio_enhancements):
what they send to the bridge, and how they report its answers."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_mcp_tool_annotations import load_server_module  # noqa: E402
from support.fake_bridge import FakeBridgeMixin  # noqa: E402


CLIP = {"handle": "obj_12", "name": "Interview", "start": 10.0, "end": 20.0}


class KeyframeToolsTests(FakeBridgeMixin, unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.module = load_server_module()

    def test_set_keyframes_sends_bridge_keys(self):
        calls = self._install_bridge({
            "status": "ok", "clip": CLIP, "property": "scale", "unit": "percent", "replace": True,
            "planned": [{"frame": 0, "time": 10.0, "value": 100, "interpolation": "linear"},
                        {"frame": 48, "time": 12.0, "value": 120, "interpolation": "smooth"}],
            "keyframesWritten": 2, "keyframesRemoved": 3, "undoName": "Keyframe scale", "undoRegistered": True,
            "readBack": [{"property": "scaleX", "unit": "percent", "keyframeCount": 2,
                          "keyframes": [{"time": 10.0, "value": 100.0, "interpolation": "linear"},
                                        {"time": 12.0, "value": 120.0, "interpolation": "smooth"}]}]})
        out = self.module.set_keyframes("obj_12", "scale",
                                        '[{"time": 10, "value": 100}, {"time": 12, "value": 120, "interpolation": "smooth"}]')
        method, params = calls[0]
        self.assertEqual(method, "keyframes.set")
        self.assertEqual(params["handle"], "obj_12")
        self.assertEqual(params["property"], "scale")
        self.assertEqual(params["keyframes"], [{"time": 10, "value": 100},
                                               {"time": 12, "value": 120, "interpolation": "smooth"}])
        self.assertIs(params["replace"], True)
        self.assertNotIn("dryRun", params)
        self.assertIn("Keyframed: scale on Clip obj_12", out)
        self.assertIn("written 2 of 2, 3 existing removed", out)
        self.assertIn("12s  120  smooth", out)
        self.assertIn('One undo step ("Keyframe scale")', out)

    def test_set_keyframes_dry_run_and_list_argument(self):
        calls = self._install_bridge({"status": "dry_run", "clip": CLIP, "property": "opacity", "unit": "percent",
                                      "replace": False,
                                      "planned": [{"time": 10.0, "value": 0, "interpolation": "hold"}],
                                      "note": "1 keyframe(s) fell on the same frame as another; the later one was kept"})
        out = self.module.set_keyframes("obj_12", "opacity", [{"time": 10, "value": 0, "interpolation": "hold"}],
                                        replace=False, dry_run=True)
        params = calls[0][1]
        self.assertIs(params["dryRun"], True)
        self.assertIs(params["replace"], False)
        self.assertTrue(out.startswith("DRY RUN"))
        self.assertIn("added to the existing ones", out)
        self.assertIn("10s  0  hold", out)
        self.assertIn("the later one was kept", out)

    def test_set_keyframes_refuses_bad_json_before_the_bridge(self):
        calls = self._install_bridge({})
        self.assertTrue(self.module.set_keyframes("obj_1", "scale", "[{nope").startswith("Error: keyframes is not valid JSON"))
        self.assertTrue(self.module.set_keyframes("obj_1", "scale", "[]").startswith("Error: keyframes is empty"))
        self.assertTrue(self.module.set_keyframes("obj_1", "scale", '{"time": 1}').startswith("Error: keyframes must be list"))
        self.assertEqual(calls, [])

    def test_set_keyframes_bridge_error(self):
        self._install_bridge({"error": "keyframe time 25.000 s is outside the clip"})
        out = self.module.set_keyframes("obj_12", "scale", [{"time": 25, "value": 100}])
        self.assertEqual(out, "Error: keyframe time 25.000 s is outside the clip")

    def test_get_keyframes(self):
        calls = self._install_bridge({"clip": CLIP, "properties": [
            {"property": "volume", "unit": "dB", "keyframeCount": 2,
             "keyframes": [{"time": 11.0, "value": 0.0, "interpolation": "linear"},
                           {"time": 11.3, "value": -12.0, "interpolation": "linear", "outsideClip": True}]}]})
        out = self.module.get_keyframes("obj_12", "volume")
        self.assertEqual(calls[0], ("keyframes.get", {"handle": "obj_12", "property": "volume"}))
        self.assertIn("volume (dB): 2 keyframes", out)
        self.assertIn("11.3s  -12  linear  [outside the clip's visible range]", out)

    def test_get_keyframes_all_and_empty(self):
        calls = self._install_bridge({"clip": CLIP, "properties": []})
        out = self.module.get_keyframes("obj_12")
        self.assertEqual(calls[0], ("keyframes.get", {"handle": "obj_12"}))
        self.assertIn("No keyframes on this clip.", out)

    def test_clear_keyframes(self):
        calls = self._install_bridge({"status": "ok", "clip": CLIP, "property": "scale", "keyframesRemoved": 4,
                                      "cleared": [{"property": "scaleX", "keyframesRemoved": 2, "ok": True},
                                                  {"property": "scaleY", "keyframesRemoved": 2, "ok": True}],
                                      "after": [{"property": "scaleX", "unit": "percent", "keyframes": [], "value": 100.0}],
                                      "undoName": "Clear scale Keyframes", "undoRegistered": True})
        out = self.module.clear_keyframes("obj_12", "scale")
        self.assertEqual(calls[0], ("keyframes.clear", {"handle": "obj_12", "property": "scale"}))
        self.assertIn("Cleared 4 keyframes (scale)", out)
        self.assertIn("scaleY: 2 removed", out)
        self.assertIn("scaleX: no keyframes (value 100 percent)", out)
        self.assertIn('One undo step ("Clear scale Keyframes")', out)

    def test_tolerates_a_bare_answer(self):
        # mcp_server_check's fake bridge answers {"status": "ok", "method": ..., "params": ...}
        self._install_bridge({"status": "ok"})
        for out in (self.module.set_keyframes("obj_1", "scale", [{"time": 1, "value": 100}]),
                    self.module.get_keyframes("obj_1"), self.module.clear_keyframes("obj_1", "all"),
                    self.module.set_clip_volume("obj_1", -6), self.module.set_audio_fades("obj_1", 0.5),
                    self.module.duck_audio(), self.module.set_audio_enhancements("obj_1")):
            self.assertIsInstance(out, str)
            self.assertFalse(out.startswith("Error"), out)


class AudioMixToolsTests(FakeBridgeMixin, unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.module = load_server_module()

    def test_set_clip_volume(self):
        calls = self._install_bridge({"status": "ok", "handle": "obj_12", "name": "Music", "beforeDb": 0.0,
                                      "afterDb": -6.0, "keyframesRemoved": 3, "undoName": "Set Volume",
                                      "undoRegistered": True})
        out = self.module.set_clip_volume("obj_12", -6)
        self.assertEqual(calls[0], ("audio.setClipVolume", {"handle": "obj_12", "db": -6}))
        self.assertIn('Volume set: obj_12 "Music" 0 dB -> -6 dB', out)
        self.assertIn("3 volume keyframe(s) removed", out)
        self.assertIn('One undo step ("Set Volume")', out)

    def test_set_clip_volume_dry_run(self):
        calls = self._install_bridge({"status": "dry_run", "handle": "obj_12", "name": "Music", "beforeDb": -3.0,
                                      "requestedDb": -96.0})
        out = self.module.set_clip_volume("obj_12", -120, dry_run=True)
        self.assertIs(calls[0][1]["dryRun"], True)
        self.assertIn("DRY RUN", out)
        self.assertIn("-3 dB -> -96 dB", out)

    def test_set_audio_fades(self):
        calls = self._install_bridge({"status": "ok", "handle": "obj_12", "name": "Music", "clipDuration": 10.0,
                                      "before": {"fadeIn": 0.0, "fadeOut": 1.0},
                                      "after": {"fadeIn": 0.5, "fadeOut": 0.0},
                                      "undoName": "Audio Fades", "undoRegistered": True})
        out = self.module.set_audio_fades("obj_12", fade_in_seconds=0.5, fade_out_seconds=0)
        self.assertEqual(calls[0], ("audio.setFades", {"handle": "obj_12", "fadeIn": 0.5, "fadeOut": 0}))
        self.assertIn("fade in  0s -> 0.5s", out)
        self.assertIn("fade out 1s -> 0s", out)
        self.assertIn('One undo step ("Audio Fades")', out)

    def test_set_audio_fades_needs_an_edge(self):
        calls = self._install_bridge({})
        out = self.module.set_audio_fades("obj_12")
        self.assertTrue(out.startswith("Error: pass fade_in_seconds"))
        self.assertEqual(calls, [])
        calls = self._install_bridge({"status": "dry_run", "before": {"fadeIn": 0, "fadeOut": 0}})
        self.module.set_audio_fades("obj_12", fade_out_seconds=2, dry_run=True)
        self.assertEqual(calls[0][1], {"handle": "obj_12", "fadeOut": 2, "dryRun": True})

    def test_duck_audio_defaults(self):
        calls = self._install_bridge({
            "status": "ok", "speechSource": "transcript", "speechRangeCount": 1, "speechRanges": [[1.85, 4.15]],
            "speechClips": ["obj_1"], "keyframesWritten": 4, "undoName": "Duck Audio", "undoRegistered": True,
            "targets": [{"handle": "obj_7", "name": "Song", "role": "Music", "duckedRanges": [[1.85, 4.15]],
                         "keyframesWritten": 4,
                         "keyframes": [{"time": 1.55, "db": 0.0, "kind": "base"}, {"time": 1.85, "db": -12.0, "kind": "duck"},
                                       {"time": 4.15, "db": -12.0, "kind": "duck"}, {"time": 4.45, "db": 0.0, "kind": "base"}]}]})
        out = self.module.duck_audio()
        method, params = calls[0]
        self.assertEqual(method, "audio.duck")
        self.assertEqual(params["targetRole"], "music")
        self.assertEqual(params["underRole"], "dialogue")
        self.assertEqual(params["amountDb"], -12.0)
        self.assertEqual(params["fadeSeconds"], 0.3)
        self.assertEqual(params["paddingSeconds"], 0.15)
        self.assertEqual(params["source"], "auto")
        self.assertEqual(params["timeout"], 600.0)
        for key in ("targetHandles", "underHandles", "speechRanges", "dryRun"):
            self.assertNotIn(key, params)
        self.assertIn("Speech from transcript: 1 range (speech clips: obj_1)", out)
        self.assertIn("1.85s - 4.15s", out)
        self.assertIn('Target obj_7 "Song" [Music]: 1 ducked range(s), 4 keyframe(s), 4 written', out)
        self.assertIn("1.85s  -12 dB  (duck)", out)
        self.assertIn('One undo step ("Duck Audio")', out)

    def test_duck_audio_explicit_arguments(self):
        calls = self._install_bridge({"status": "dry_run", "speechSource": "speechRanges", "speechRanges": [], "targets": []})
        out = self.module.duck_audio(target_handles='["obj_7", "obj_8"]', under_handles=["obj_1"], amount_db=-18,
                                     fade_seconds=0.5, padding_seconds=0, source="levels", threshold_db=-35,
                                     min_gap_seconds=1.0, speech_ranges="[[1, 2], [5, 6]]", dry_run=True)
        params = calls[0][1]
        self.assertEqual(params["targetHandles"], ["obj_7", "obj_8"])
        self.assertEqual(params["underHandles"], ["obj_1"])
        self.assertEqual(params["speechRanges"], [[1, 2], [5, 6]])
        self.assertEqual(params["amountDb"], -18)
        self.assertEqual(params["thresholdDb"], -35)
        self.assertEqual(params["minGapSeconds"], 1.0)
        self.assertEqual(params["source"], "levels")
        self.assertIs(params["dryRun"], True)
        self.assertTrue(out.startswith("DRY RUN"))

    def test_duck_audio_bad_json(self):
        calls = self._install_bridge({})
        self.assertTrue(self.module.duck_audio(speech_ranges="[[1,").startswith("Error: speech_ranges is not valid JSON"))
        self.assertEqual(calls, [])

    def test_set_audio_enhancements_sends_only_given_keys(self):
        state_before = {"loudness": {"enabled": False, "amount": 50, "uniformity": 0},
                        "noiseRemoval": {"enabled": False, "amount": 50},
                        "voiceIsolation": {"enabled": False, "amount": 50},
                        "humRemoval": {"enabled": False, "frequency": "50Hz"}, "analyzing": False}
        state_after = {"loudness": {"enabled": True, "amount": 70, "uniformity": 20},
                       "noiseRemoval": {"enabled": False, "amount": 50},
                       "voiceIsolation": {"enabled": True, "amount": 40},
                       "humRemoval": {"enabled": True, "frequency": "60Hz"}, "analyzing": True}
        calls = self._install_bridge({"status": "ok", "handle": "obj_3", "name": "VO", "before": state_before,
                                      "after": state_after, "analysisStarted": True,
                                      "applied": ["loudness on"], "undoName": "Audio Enhancements", "undoRegistered": True})
        out = self.module.set_audio_enhancements("obj_3", loudness=70, loudness_uniformity=20, noise_removal="off",
                                                 voice_isolation=40, hum_removal="60Hz")
        self.assertEqual(calls[0], ("audio.setEnhancements", {"handle": "obj_3", "loudness": 70, "loudnessUniformity": 20,
                                                              "noiseRemoval": "off", "voiceIsolation": 40,
                                                              "humRemoval": "60Hz"}))
        self.assertIn("Before:", out)
        self.assertIn("Loudness: on (amount 70%, uniformity 20%)", out)
        self.assertIn("Hum removal: on (60Hz)", out)
        self.assertIn("started analysing", out)
        self.assertIn('One undo step ("Audio Enhancements")', out)

    def test_set_audio_enhancements_read_only(self):
        calls = self._install_bridge({"status": "ok", "handle": "obj_3", "name": "VO",
                                      "before": {"loudness": {"enabled": True, "amount": 30}}, "note": "nothing requested"})
        out = self.module.set_audio_enhancements("obj_3")
        self.assertEqual(calls[0], ("audio.setEnhancements", {"handle": "obj_3"}))
        self.assertIn("Audio Enhancements of obj_3", out)
        self.assertIn("Loudness: on (amount 30%)", out)
        self.assertNotIn("Before:", out)


if __name__ == "__main__":
    unittest.main()
