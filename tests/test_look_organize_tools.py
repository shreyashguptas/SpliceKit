#!/usr/bin/env python3
"""Offline checks for the color, format and browser-organising tools (set_color_wheels,
set_color_curves, apply_lut, set_spatial_conform, get/set_project_format, add_keywords,
remove_keywords, set_rating, set_clip_notes, browser_search): what they send to the
bridge, what they refuse before it, and how they report its answers."""
import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_mcp_tool_annotations import load_server_module  # noqa: E402
from support.fake_bridge import FakeBridgeMixin  # noqa: E402


class LookToolsTests(FakeBridgeMixin, unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.module = load_server_module()

    def test_wheels_send_each_wheel_and_slider(self):
        calls = self._install_bridge({"status": "ok", "undoName": "Color Wheels", "after": {}})
        out = self.module.set_color_wheels("obj_12", shadows='{"hue": 210, "amount": 0.15}',
                                           highlights={"hue": 40, "amount": 0.1},
                                           temperature=5600, tint=-3, saturation=0.1)
        method, params = calls[0]
        self.assertEqual(method, "color.setWheels")
        self.assertEqual(params["handle"], "obj_12")
        self.assertEqual(params["shadows"], {"hue": 210, "amount": 0.15})
        self.assertEqual(params["highlights"], {"hue": 40, "amount": 0.1})
        self.assertEqual(params["temperature"], 5600)
        self.assertEqual(params["tint"], -3)
        self.assertEqual(params["saturation"], 0.1)
        self.assertNotIn("master", params)
        self.assertNotIn("hue", params)
        self.assertNotIn("dryRun", params)
        self.assertIn('One undo step ("Color Wheels")', out)

    def test_wheels_refuse_nothing_and_bad_json(self):
        calls = self._install_bridge({})
        self.assertTrue(self.module.set_color_wheels("obj_1").startswith("Error: nothing to set"))
        self.assertTrue(self.module.set_color_wheels("obj_1", master="{bad").startswith("Error: master is not valid JSON"))
        self.assertTrue(self.module.set_color_wheels("obj_1", master="[1]").startswith("Error: master must be dict"))
        self.assertEqual(calls, [])

    def test_wheels_dry_run_reaches_bridge_without_values(self):
        calls = self._install_bridge({"status": "dry_run", "before": None})
        out = self.module.set_color_wheels("obj_1", dry_run=True)
        self.assertEqual(calls[0], ("color.setWheels", {"handle": "obj_1", "dryRun": True}))
        self.assertTrue(out.startswith("DRY RUN"))

    def test_partial_result_is_called_out(self):
        self._install_bridge({"status": "partial", "notSet": ["master: refused"]})
        out = self.module.set_color_wheels("obj_1", master={"amount": 0.2})
        self.assertIn("PARTLY applied", out)

    def test_curves_send_points(self):
        calls = self._install_bridge({"status": "ok", "undoName": "Color Curves"})
        self.module.set_color_curves("obj_3", luma="[[0, 0], [0.25, 0.2], [0.75, 0.8], [1, 1]]",
                                     blue=[[0, 0.05], [1, 1]])
        method, params = calls[0]
        self.assertEqual(method, "color.setCurves")
        self.assertEqual(params["luma"], [[0, 0], [0.25, 0.2], [0.75, 0.8], [1, 1]])
        self.assertEqual(params["blue"], [[0, 0.05], [1, 1]])
        self.assertNotIn("red", params)

    def test_curves_refuse_nothing(self):
        calls = self._install_bridge({})
        self.assertTrue(self.module.set_color_curves("obj_3").startswith("Error: nothing to set"))
        self.assertTrue(self.module.set_color_curves("obj_3", red='{"x": 1}').startswith("Error: red must be list"))
        self.assertEqual(calls, [])

    def test_apply_lut_keys(self):
        calls = self._install_bridge({"status": "ok", "undoName": "Custom LUT"})
        self.module.apply_lut("obj_4", "/tmp/look.cube", input_space="Rec. 709")
        self.assertEqual(calls[0], ("color.applyLUT", {"handle": "obj_4", "path": "/tmp/look.cube",
                                                       "inputSpace": "Rec. 709"}))
        self.assertTrue(self.module.apply_lut("obj_4", "").startswith("Error: lut_path is required"))
        self.assertEqual(len(calls), 1)

    def test_apply_lut_checks_menus_before_adding_the_effect(self):
        # A wrong colour-space name used to be found only after the effect was added (the
        # menus exist only on an effect): now a clip without the effect is checked against
        # a detached Custom LUT effect, and the refusal comes before anything changes.
        src = (Path(__file__).resolve().parents[1] / "Sources" / "Bridge" /
               "SpliceKitServerLook.m").read_text()
        handler = src[src.index("NSDictionary *SpliceKit_handleColorApplyLUT("):]
        check = handler[:handler.index("return SKL_runOnClip(")]
        self.assertIn("SKL_detachedEffect(kSKLCustomLUTID)", check)
        self.assertIn("has no option", check)
        # Nothing is copied into the Custom LUTs folder until the menus have been checked.
        self.assertLess(check.index("SKL_installLUTFile(path, directory, YES, NULL"),
                        check.index("has no option"))
        self.assertLess(check.index("has no option"),
                        check.index("SKL_installLUTFile(path, directory, NO, &copied"))
        self.assertIn('"newEffectWithID:"', src)

    def test_spatial_conform_mode(self):
        calls = self._install_bridge({"status": "ok", "before": "fit", "after": "fill"})
        self.module.set_spatial_conform("obj_2", "Fill")
        self.assertEqual(calls[0], ("clip.setSpatialConform", {"handle": "obj_2", "mode": "fill"}))
        self.assertTrue(self.module.set_spatial_conform("obj_2", "stretch").startswith("Error: mode must be"))
        self.assertEqual(len(calls), 1)

    def test_project_format(self):
        calls = self._install_bridge({"status": "ok", "width": 1920, "height": 1080})
        self.module.get_project_format()
        self.module.set_project_format(1080, 1920)
        self.module.set_project_format(1080, 1920, frame_rate="29.97", dry_run=True)
        self.assertEqual(calls[0], ("project.getFormat", {}))
        self.assertEqual(calls[1], ("project.setFormat", {"width": 1080, "height": 1920}))
        self.assertEqual(calls[2], ("project.setFormat", {"width": 1080, "height": 1920,
                                                          "frameRate": "29.97", "dryRun": True}))

    def test_bridge_error_is_reported(self):
        self._install_bridge({"error": "The project already has clips, so its frame rate (25) cannot change"})
        out = self.module.set_project_format(1080, 1920, frame_rate=30)
        self.assertTrue(out.startswith("Error: The project already has clips"))


class OrganizeToolsTests(FakeBridgeMixin, unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.module = load_server_module()

    def test_add_keywords_list_text_and_range(self):
        calls = self._install_bridge({"status": "ok"})
        self.module.add_keywords("obj_5", "interview, Ada", start_seconds=12, end_seconds=31)
        self.module.add_keywords("obj_5", '["B-roll"]')
        self.module.add_keywords("obj_5", ["x"], dry_run=True)
        self.assertEqual(calls[0], ("browser.addKeywords", {"handle": "obj_5", "keywords": ["interview", "Ada"],
                                                            "startSeconds": 12, "endSeconds": 31}))
        self.assertEqual(calls[1], ("browser.addKeywords", {"handle": "obj_5", "keywords": ["B-roll"]}))
        self.assertTrue(calls[2][1]["dryRun"])

    def test_add_keywords_refuses_empty(self):
        calls = self._install_bridge({})
        self.assertTrue(self.module.add_keywords("obj_5", "").startswith("Error: keywords is required"))
        self.assertTrue(self.module.add_keywords("obj_5", "[1]").startswith("Error: keywords must be a list"))
        self.assertEqual(calls, [])

    def test_remove_keywords_all(self):
        calls = self._install_bridge({"status": "ok"})
        out = self.module.remove_keywords("obj_5")
        self.assertEqual(calls[0], ("browser.removeKeywords", {"handle": "obj_5", "keywords": []}))
        self.assertIn("One undo step", out)

    def test_set_rating(self):
        calls = self._install_bridge({"status": "ok"})
        self.module.set_rating("obj_5", "Favorite", start_seconds=2)
        self.module.set_rating("obj_5", "unrated")
        self.assertEqual(calls[0], ("browser.setRating", {"handle": "obj_5", "rating": "favorite", "startSeconds": 2}))
        self.assertEqual(calls[1][1]["rating"], "none")
        self.assertTrue(self.module.set_rating("obj_5", "five stars").startswith("Error: rating must be"))
        self.assertEqual(len(calls), 2)

    def test_set_clip_notes(self):
        calls = self._install_bridge({"status": "ok"})
        self.module.set_clip_notes("obj_5", "Best answer at 0:14")
        self.module.set_clip_notes("obj_5", "")
        self.assertEqual(calls[0], ("browser.setNotes", {"handle": "obj_5", "notes": "Best answer at 0:14"}))
        self.assertEqual(calls[1][1]["notes"], "")

    def _rows(self):
        return {"clips": [
            {"name": "Interview A", "event": "Day 1", "isProject": False, "handle": "obj_1",
             "duration": {"seconds": 40.0}, "keywords": ["interview", "Ada"], "notes": "best answer at 0:14",
             "rating": "partly favorite", "ratingRanges": [{"start": 10, "end": 20, "rating": "favorite"}]},
            {"name": "Drone 3", "event": "Day 1", "isProject": False, "handle": "obj_2",
             "duration": {"seconds": 4.0}, "keywords": ["B-roll"], "notes": "",
             "rating": "reject", "ratingRanges": [{"start": 0, "end": 4, "rating": "reject"}]},
            {"name": "Street", "event": "Day 2", "isProject": False, "handle": "obj_3",
             "duration": {"seconds": 12.0}, "keywords": [], "notes": "", "rating": "none", "ratingRanges": []},
            {"name": "Edit v1", "event": "Day 1", "isProject": True, "handle": "obj_4",
             "duration": {"seconds": 90.0}},
        ], "count": 4}

    def _search(self, **kwargs):
        return json.loads(self.module.browser_search(**kwargs))

    def test_search_filters(self):
        calls = self._install_bridge(self._rows())
        self.assertEqual(self._search()["count"], 3)                                  # projects left out
        self.assertEqual([c["handle"] for c in self._search(keywords=["Interview"])["clips"]], ["obj_1"])
        self.assertEqual([c["handle"] for c in self._search(rating="favorite")["clips"]], ["obj_1"])
        self.assertEqual([c["handle"] for c in self._search(rating="reject")["clips"]], ["obj_2"])
        self.assertEqual([c["handle"] for c in self._search(rating="none")["clips"]], ["obj_3"])
        self.assertEqual([c["handle"] for c in self._search(rating="hide_rejected")["clips"]], ["obj_1", "obj_3"])
        self.assertEqual([c["handle"] for c in self._search(text="0:14")["clips"]], ["obj_1"])
        self.assertEqual([c["handle"] for c in self._search(text="b-roll")["clips"]], ["obj_2"])
        self.assertEqual([c["handle"] for c in self._search(min_duration=5, max_duration=30)["clips"]], ["obj_3"])
        self.assertTrue(all(method == "browser.listClips" for method, _ in calls))

    def test_search_event_and_bad_rating(self):
        calls = self._install_bridge(self._rows())
        self._search(event="Day 2")
        self.assertEqual(calls[0], ("browser.listClips", {"event": "Day 2"}))
        self.assertTrue(self.module.browser_search(rating="gold").startswith("Error: rating must be"))
        self.assertEqual(len(calls), 1)

    def test_search_explains_an_old_dylib(self):
        self._install_bridge({"clips": [{"name": "A", "isProject": False, "handle": "obj_1"}]})
        out = self.module.browser_search(keywords=["x"])
        self.assertIn("make deploy", out)


if __name__ == "__main__":
    unittest.main()
