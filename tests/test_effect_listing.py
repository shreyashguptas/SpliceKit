#!/usr/bin/env python3
"""list_effects / list_titles with Final Cut Pro 13's MotionVFX cloud content.

FCP 13 lists its MotionVFX library under long "Cloud:" effect IDs; until a template is
downloaded (only Final Cut Pro's own copy can download it) the ID is a placeholder, and
applying it adds a broken effect. The lists must show the whole ID, which apply_effect
needs verbatim (it used to be cut to 40 characters), and mark the ones still to download.
"""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_mcp_tool_annotations import load_server_module  # noqa: E402
from support.fake_bridge import FakeBridgeMixin  # noqa: E402

FLARE_ID = "Cloud:MVFX-Effects.localized/mFlare 2/mFlare 2 v3.0/Cinematic/Afterglow/Afterglow.moti"


class EffectListingTests(FakeBridgeMixin, unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.module = load_server_module()

    def test_list_effects_shows_whole_id_and_download_state(self):
        self._install_bridge(lambda method, params: {"count": 2, "effects": [
            {"name": "Afterglow", "category": "mFlare 2", "type": "filter",
             "effectID": FLARE_ID, "downloadRequired": True},
            {"name": "Gaussian", "category": "Blur", "type": "filter",
             "effectID": ".../Effects.localized/Blur.localized/Gaussian.localized/Gaussian.moef",
             "downloadRequired": False},
        ]})
        out = self.module.list_effects(filter="a")
        afterglow = next(line for line in out.splitlines() if line.startswith("Afterglow"))
        self.assertIn(FLARE_ID, afterglow)
        self.assertIn("[needs download]", afterglow)
        gaussian = next(line for line in out.splitlines() if line.startswith("Gaussian"))
        self.assertNotIn("needs download", gaussian)

    def test_list_titles_marks_titles_to_download(self):
        self._install_bridge(lambda method, params: {"count": 1, "items": [
            {"kind": "title", "category": "mTracker 3D", "theme": "Captions",
             "name": "Floating Caption", "effectID": "Cloud:MVFX-Titles.localized/x.moti",
             "downloadRequired": True},
        ]})
        out = self.module.list_titles(filter="caption")
        self.assertIn("[needs download in Final Cut Pro]", out)

    def test_apply_effect_passes_the_download_explanation_through(self):
        message = ("'Afterglow' is Final Cut Pro cloud content (MotionVFX) that is not downloaded yet. "
                   "Download it in your normal Final Cut Pro")
        self._install_bridge(lambda method, params: {"error": message, "downloadRequired": True})
        out = self.module.apply_effect(effectID=FLARE_ID)
        self.assertIn("not downloaded yet", out)


if __name__ == "__main__":
    unittest.main()
