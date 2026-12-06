#!/usr/bin/env python3
"""Offline tests for the precise-edit tools: roll_edit, slip_clip, slide_clip,
freeze_frame, speed_ramp, create_compound_clip, list_multicam_angles,
set_multicam_angle, and the handles parameter of direct_timeline_action.

Covers validation (refused before the bridge is called), the params each tool sends,
rendering of dry runs, results and refusals, and the tools' annotations.
"""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_mcp_tool_annotations import load_server_module  # noqa: E402
from support.fake_bridge import FakeBridgeMixin  # noqa: E402


def rng(start, duration):
    return {"start": start, "end": start + duration, "duration": duration}


def roll_response(method, params):
    delta = params.get("deltaSeconds", 0.5)
    dry = bool(params.get("dryRun"))
    out = {
        "handle": params["handle"], "name": "Interview A", "edge": params["edge"], "trimCommand": "roll",
        "requestedDelta": delta, "deltaSeconds": delta, "deltaFrames": 12, "frameSeconds": 1 / 24,
        "editPointBefore": 6.0, "editPointProjected": 6.0 + delta,
        "left": {"handle": "obj_1", "name": "Interview A", "before": rng(0, 6),
                 "projected": rng(0, 6 + delta), "mediaHandles": {"head": 2.0, "tail": 3.0}},
        "right": {"handle": "obj_2", "name": "Interview B", "before": rng(6, 6),
                  "projected": rng(6 + delta, 6 - delta), "mediaHandles": {"head": 1.0, "tail": 0.0}},
        "fcpLimitChecked": True, "fcpAllowedDelta": delta,
    }
    if dry:
        out["dryRun"] = True
        return out
    out["left"]["after"] = rng(0, 6 + delta)
    out["right"]["after"] = rng(6 + delta, 6 - delta)
    out.update({"status": "ok", "editPointAfter": 6.0 + delta, "appliedDelta": delta,
                "undoStep": "Roll", "returnedOK": True})
    return out


class PreciseEditToolTests(FakeBridgeMixin, unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.module = load_server_module()
        cls.tools = {tool["name"]: tool for tool in cls.module.mcp.tools}

    # ── roll_edit ─────────────────────────────────────────────────────────

    def test_roll_edit_validates_without_calling_bridge(self):
        calls = self._install_bridge(roll_response)
        for out in (self.module.roll_edit("obj_1", edge="middle", delta_seconds=0.5),
                    self.module.roll_edit("obj_1", edge="end"),
                    self.module.roll_edit("obj_1", edge="end", delta_seconds=0.5, to_seconds=7.0),
                    self.module.roll_edit("", edge="end", delta_seconds=0.5)):
            self.assertTrue(out.startswith("Error:"), out)
        self.assertEqual(calls, [])

    def test_roll_edit_forwards_params_and_renders_dry_run(self):
        calls = self._install_bridge(roll_response)
        out = self.module.roll_edit("obj_1", edge="END", delta_seconds=0.5, dry_run=True)
        self.module.roll_edit("obj_1", edge="start", to_seconds=5.0)
        self.assertEqual(calls, [
            ("timeline.rollEdit", {"handle": "obj_1", "edge": "end", "dryRun": True, "deltaSeconds": 0.5}),
            ("timeline.rollEdit", {"handle": "obj_1", "edge": "start", "dryRun": False, "toSeconds": 5.0}),
        ])
        self.assertIn("DRY RUN -- roll of the edit point between 'Interview A' (obj_1) and 'Interview B' (obj_2)", out)
        self.assertIn("edit point: 6.000s -> 6.500s", out)
        self.assertIn("left  projected: 0.000s - 6.500s (duration 6.500s)", out)
        self.assertIn("right projected: 6.500s - 12.000s (duration 5.500s)", out)
        self.assertIn("media handles: 1.000s head, 0.000s tail", out)
        self.assertIn("Nothing was changed", out)

    def test_roll_edit_renders_result_and_undo_step(self):
        self._install_bridge(roll_response)
        out = self.module.roll_edit("obj_1", edge="end", delta_seconds=0.5)
        self.assertIn("Roll OK", out)
        self.assertIn("requested: +0.500s, applied: +0.500s", out)
        self.assertIn("right after:     6.500s - 12.000s", out)
        self.assertIn("undo step: Roll", out)

    def test_roll_edit_refusal_reports_media_handles_and_fcp_limit(self):
        def responder(method, params):
            r = roll_response(method, params)
            r.pop("status", None)
            r["error"] = "Interview B has only 0.000s of media after its end point; this roll needs 0.500s"
            r["fcpAllowedDelta"] = 0.0
            return r
        self._install_bridge(responder)
        out = self.module.roll_edit("obj_1", edge="end", delta_seconds=-0.5)
        self.assertTrue(out.startswith("Error: Interview B has only"), out)
        self.assertIn("right clip: 'Interview B' (obj_2), media handles: 1.000s head, 0.000s tail", out)
        self.assertIn("Final Cut Pro allows: +0.000s", out)

    # ── slip / slide ──────────────────────────────────────────────────────

    def test_slip_clip_forwards_and_renders(self):
        def responder(method, params):
            return {"dryRun": True, "handle": "obj_2", "name": "Interview B", "deltaSeconds": 1.0,
                    "deltaFrames": 24, "sourceBefore": rng(10, 6), "sourceProjected": rng(11, 6),
                    "timelineRange": rng(6, 6), "mediaHandles": {"head": 10.0, "tail": 4.0}}
        calls = self._install_bridge(responder)
        out = self.module.slip_clip("obj_2", delta_seconds=1.0, dry_run=True)
        self.assertEqual(calls, [("timeline.slipClip", {"handle": "obj_2", "deltaSeconds": 1.0, "dryRun": True})])
        self.assertIn("DRY RUN -- slip of 'Interview B' (obj_2)", out)
        self.assertIn("source projected: 11.000s - 17.000s", out)
        self.assertIn("timeline (stays): 6.000s - 12.000s", out)
        self.assertIn("media handles: 10.000s head, 4.000s tail", out)
        self.assertEqual(self.module.slip_clip("", delta_seconds=1.0)[:6], "Error:")

    def test_slide_clip_renders_neighbours(self):
        def responder(method, params):
            return {"status": "ok", "handle": "obj_2", "name": "B", "requestedDelta": -0.5, "appliedDelta": -0.5,
                    "deltaSeconds": -0.5, "before": rng(6, 6), "after": rng(5.5, 6),
                    "previous": {"handle": "obj_1", "name": "A", "before": rng(0, 6), "after": rng(0, 5.5)},
                    "next": {"handle": "obj_3", "name": "C", "before": rng(12, 6), "after": rng(11.5, 6.5),
                             "mediaHandles": {"head": 2.0, "tail": 0.0}},
                    "undoStep": "Slide"}
        calls = self._install_bridge(responder)
        out = self.module.slide_clip("obj_2", delta_seconds=-0.5)
        self.assertEqual(calls[0][0], "timeline.slideClip")
        self.assertIn("Slide OK -- 'B' (obj_2)", out)
        self.assertIn("clip after:  5.500s - 11.500s", out)
        self.assertIn("next: 'C' (obj_3), media handles: 2.000s head, 0.000s tail", out)
        self.assertIn("undo step: Slide", out)

    # ── freeze_frame / speed_ramp ─────────────────────────────────────────

    def test_freeze_frame_params(self):
        calls = self._install_bridge({"status": "ok"})
        self.module.freeze_frame(handle="obj_2", at_seconds=8.0, duration_seconds=1.5)
        self.module.freeze_frame()
        self.assertEqual(calls, [
            ("timeline.freezeFrame", {"durationSeconds": 1.5, "dryRun": False, "handle": "obj_2", "atSeconds": 8.0}),
            ("timeline.freezeFrame", {"durationSeconds": 2.0, "dryRun": False}),
        ])
        self.assertTrue(self.module.freeze_frame(duration_seconds=0).startswith("Error:"))
        self.assertTrue(self.module.freeze_frame(at_seconds=-1).startswith("Error:"))
        self.assertEqual(len(calls), 2)

    def test_freeze_frame_renders_result(self):
        self._install_bridge({"status": "ok", "handle": "obj_2", "name": "B", "atSeconds": 8.0,
                              "durationSeconds": 1.5, "freezeHandle": "obj_40", "freezeRange": rng(8, 1.5),
                              "fcpDefaultDuration": 2.0, "undoStep": "Freeze Frame"})
        out = self.module.freeze_frame(handle="obj_2", at_seconds=8.0, duration_seconds=1.5)
        self.assertIn("Freeze frame OK -- 'B' (obj_2)", out)
        self.assertIn("freeze frame: obj_40", out)
        self.assertIn("range: 8.000s - 9.500s", out)
        self.assertIn("undo step: Freeze Frame", out)

    def test_speed_ramp_validates_and_renders_plan(self):
        calls = self._install_bridge(lambda m, p: {
            "dryRun": True, "handle": p["handle"], "name": "B", "fromRate": p["fromRate"], "toRate": p["toRate"],
            "steps": p["steps"], "currentRate": 1.0, "before": rng(6, 4), "projectedDuration": 8.333,
            "plan": [{"step": 1, "rate": 1.0, "localDuration": 2.0, "projectedDuration": 2.0},
                     {"step": 2, "rate": 0.25, "localDuration": 2.0, "projectedDuration": 8.0}]})
        for out in (self.module.speed_ramp("", 1.0, 0.5),
                    self.module.speed_ramp("obj_2", 0.0, 0.5),
                    self.module.speed_ramp("obj_2", 1.0, 25.0),
                    self.module.speed_ramp("obj_2", 1.0, 0.5, steps=1)):
            self.assertTrue(out.startswith("Error:"), out)
        self.assertEqual(calls, [])
        out = self.module.speed_ramp("obj_2", 1.0, 0.25, steps=2, ripple=False, dry_run=True)
        self.assertEqual(calls, [("timeline.speedRamp", {"handle": "obj_2", "fromRate": 1.0, "toRate": 0.25,
                                                         "steps": 2, "ripple": False, "dryRun": True})])
        self.assertIn("DRY RUN -- speed ramp of 'B' (obj_2): 100% -> 25% in 2 steps", out)
        self.assertIn("step 2: 25.0% for 2.000s of content -> 8.000s", out)
        self.assertIn("Nothing was changed", out)

    # ── compound / multicam ───────────────────────────────────────────────

    def test_create_compound_clip(self):
        calls = self._install_bridge({"status": "ok", "clipsCombined": 2, "undoStep": "Create Compound Clip",
                                      "compoundClips": [{"handle": "obj_50", "name": "Intro",
                                                         "class": "FFAnchoredMediaComponent", "range": rng(0, 12)}]})
        out = self.module.create_compound_clip("obj_1, obj_2", name=" Intro ")
        self.assertEqual(calls, [("timeline.createCompoundClip", {"handles": ["obj_1", "obj_2"], "name": "Intro"})])
        self.assertIn("Compound clip created from 2 clip(s)", out)
        self.assertIn("'Intro' (obj_50) 0.000s - 12.000s", out)
        self.assertTrue(self.module.create_compound_clip([]).startswith("Error:"))
        self.assertTrue(self.module.create_compound_clip('["obj_1"').startswith("Error:"))
        self.assertEqual(len(calls), 1)

    def test_list_multicam_angles(self):
        calls = self._install_bridge({"status": "ok", "handle": "obj_8", "name": "MC", "angleCount": 2,
                                      "angles": [{"index": 1, "angleID": "A1", "name": "Cam A"},
                                                 {"index": 2, "angleID": "B2", "name": "Cam B"}],
                                      "active": {"video": {"angleID": "A1", "name": "Cam A"},
                                                 "audio": [{"angleID": "A1", "name": "Cam A"}]}})
        out = self.module.list_multicam_angles("obj_8")
        self.assertEqual(calls, [("timeline.listMulticamAngles", {"handle": "obj_8"})])
        self.assertIn("2. 'Cam B' [B2]", out)
        self.assertIn("active video: 'Cam A' [A1]", out)

    def test_set_multicam_angle(self):
        calls = self._install_bridge({"status": "ok", "handle": "obj_8", "angle": {"index": 2, "angleID": "B2",
                                                                                 "name": "Cam B"},
                                      "bladed": True, "atSeconds": 31.0, "switchedHandle": "obj_60",
                                      "before": {"video": {"angleID": "A1", "name": "Cam A"}, "audio": []},
                                      "after": {"video": {"angleID": "B2", "name": "Cam B"}, "audio": []},
                                      "verified": True})
        out = self.module.set_multicam_angle("obj_8", 2, at_seconds=31.0, audio=False)
        self.module.set_multicam_angle("obj_8", " Cam B ")
        self.assertEqual(calls, [
            ("timeline.setMulticamAngle", {"handle": "obj_8", "angle": 2, "video": True, "audio": False,
                                           "atSeconds": 31.0}),
            ("timeline.setMulticamAngle", {"handle": "obj_8", "angle": "Cam B", "video": True, "audio": True}),
        ])
        self.assertIn("Switched video to 'Cam B' [B2]", out)
        self.assertIn("cut at 31.000s", out)
        self.assertIn("after: video 'Cam B' [B2], audio none", out)
        self.assertIn("verified: yes", out)
        for bad in (self.module.set_multicam_angle("", 1),
                    self.module.set_multicam_angle("obj_8", ""),
                    self.module.set_multicam_angle("obj_8", 1, video=False, audio=False)):
            self.assertTrue(bad.startswith("Error:"), bad)
        self.assertEqual(len(calls), 2)

    def test_set_multicam_angle_unknown_angle_lists_choices(self):
        self._install_bridge({"error": "no angle 'Cam Z' in this multicam clip", "handle": "obj_8",
                              "angles": [{"index": 1, "angleID": "A1", "name": "Cam A"}]})
        out = self.module.set_multicam_angle("obj_8", "Cam Z")
        self.assertIn("Error: no angle 'Cam Z'", out)
        self.assertIn("angles: 1. 'Cam A' [A1]", out)

    # ── direct_timeline_action handles ────────────────────────────────────

    def test_direct_timeline_action_sends_handles(self):
        calls = self._install_bridge({"status": "ok"})
        self.module.direct_timeline_action("retimeReverse", handles=["obj_3"])
        self.module.direct_timeline_action("retimeReverse")
        self.assertEqual(calls, [
            ("timeline.directAction", {"handles": ["obj_3"], "action": "retimeReverse"}),
            ("timeline.directAction", {"action": "retimeReverse"}),
        ])

    def test_direct_timeline_action_renders_rejected_handles(self):
        self._install_bridge({"error": "some handles are not clips in the active sequence; nothing was changed",
                              "rejected": [{"handle": "obj_9", "reason": "Handle not found"}]})
        out = self.module.direct_timeline_action("retimeReverse", handles="obj_9")
        self.assertIn("Error: some handles", out)
        self.assertIn("obj_9: Handle not found", out)

    # ── generic bridge answers and annotations ────────────────────────────

    def test_tools_tolerate_generic_ok_answer(self):
        self._install_bridge({"status": "ok"})
        outs = [self.module.roll_edit("obj_1", "end", delta_seconds=0.5),
                self.module.slip_clip("obj_1", 0.5), self.module.slide_clip("obj_1", 0.5),
                self.module.freeze_frame(), self.module.speed_ramp("obj_1", 1.0, 0.5),
                self.module.create_compound_clip(["obj_1"]), self.module.list_multicam_angles("obj_1"),
                self.module.set_multicam_angle("obj_1", 1)]
        for out in outs:
            self.assertIsInstance(out, str)
            self.assertFalse(out.startswith("Error:"), out)

    def test_annotations(self):
        for name in ("roll_edit", "slip_clip", "slide_clip", "freeze_frame", "speed_ramp",
                     "create_compound_clip", "set_multicam_angle"):
            ann = self.tools[name]["annotations"]
            self.assertFalse(ann["readOnlyHint"], name)
            self.assertTrue(ann["destructiveHint"], name)
            self.assertIn(name, self.module.DESTRUCTIVE_TOOLS)
        ann = self.tools["list_multicam_angles"]["annotations"]
        self.assertTrue(ann["readOnlyHint"])
        self.assertIn("list_multicam_angles", self.module.READ_ONLY_TOOLS)


if __name__ == "__main__":
    unittest.main()
