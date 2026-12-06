#!/usr/bin/env python3
"""The AI-edit test media generator (tests/fixtures/make_ai_edit_fixtures.py) writes media
whose truth files are exact: runs it with --quick into a temp folder and checks every truth
file against the media itself. Word edges against the speech samples, colours and the
burned-in frame number against decoded frames, tone peaks and EBU R128 loudness (ffmpeg's
ebur128 as the cross-check), and the FCPXML documents against the layout the truth names.
Skipped when ffmpeg or macOS `say` is missing. Never talks to Final Cut Pro."""
import glob
import importlib.util
import json
import math
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path
from urllib.parse import unquote, urlparse

GEN_PATH = Path(__file__).resolve().parent / "fixtures" / "make_ai_edit_fixtures.py"
_spec = importlib.util.spec_from_file_location("make_ai_edit_fixtures", GEN_PATH)
gen = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(gen)

FFMPEG = gen.find_tool("ffmpeg")
SAY = gen.find_tool("say")


def _frac(t):
    """FCPXML rational time ("1200/3000s", "3600s", "0s") to seconds."""
    t = t.rstrip("s")
    if "/" in t:
        n, d = t.split("/")
        return int(n) / int(d)
    return float(t)


@unittest.skipUnless(FFMPEG and SAY, "needs ffmpeg and macOS say")
class AIEditFixturesTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp(prefix="ai_edit_fixtures_")
        cls.out = Path(cls.tmp)
        r = subprocess.run([sys.executable, str(GEN_PATH), cls.tmp, "--quick"], capture_output=True, text=True,
                           timeout=180)
        if r.returncode != 0:
            shutil.rmtree(cls.tmp, ignore_errors=True)
            raise RuntimeError(f"generator failed:\n{r.stdout}\n{r.stderr}")

        def load(name):
            return json.loads((cls.out / name).read_text())
        cls.speech = load("speech_truth.json")
        cls.colors = load("colors_truth.json")
        cls.tones = load("tones_truth.json")
        cls.layout = load("ai_edit_test_truth.json")
        cls.manifest = load("manifest.json")

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp, ignore_errors=True)

    # ---------------------------------------------------------------- files

    def test_all_files_exist(self):
        expected = {
            "speech.wav", "speech_truth.json", "colors.mov", "colors_truth.json",
            "tone_-23dBFS.wav", "tone_-33dBFS.wav", "tone_-13dBFS.wav", "tones_truth.json",
            "timecode_start.mov", "timecode_start.fcpxml", "timecode_start_ok.fcpxml",
            "bad_uid.fcpxml", "ai_edit_test.fcpxml", "ai_edit_test_truth.json", "manifest.json",
        }
        for name in expected:
            p = self.out / name
            self.assertTrue(p.is_file() and p.stat().st_size > 0, name)
        self.assertEqual(set(self.manifest["files"]), expected)

    # ---------------------------------------------------------------- speech

    def test_speech_word_edges_match_audio(self):
        rate, ch, s = gen.read_wav(self.out / "speech.wav")
        self.assertEqual((rate, ch), (48000, 1))
        self.assertEqual(len(s), self.speech["total_samples"])
        thr = gen.TRIM_THRESHOLD
        words = self.speech["words"]
        self.assertGreaterEqual(len(words), 10)
        for w in words:
            a, b = w["start_sample"], w["end_sample"]
            self.assertAlmostEqual(w["start"], a / rate, places=5)
            self.assertAlmostEqual(w["end"], b / rate, places=5)
            # The span's first and last samples are the trim points: above -45 dBFS.
            self.assertGreater(abs(s[a]), thr, w)
            self.assertGreater(abs(s[b - 1]), thr, w)
            rms = math.sqrt(sum(x * x for x in s[a:b]) / (b - a))
            self.assertGreater(20 * math.log10(rms / 32768), -40, f"word {w['text']!r} is too quiet")
        # Between words (and before the first / after the last): digital silence.
        edges = [0] + [x for w in words for x in (w["start_sample"], w["end_sample"])] + [len(s)]
        for a, b in zip(edges[0::2], edges[1::2]):
            self.assertTrue(b > a)
            self.assertEqual(max(abs(x) for x in s[a:b]), 0, f"noise in gap {a}-{b}")

    def test_speech_gaps_and_restart(self):
        gaps = self.speech["gaps"]
        self.assertEqual(len(gaps), len(self.speech["words"]) - 1)
        for g in gaps:
            self.assertGreaterEqual(g["seconds"], 0.08 - 1e-6)
            self.assertLessEqual(g["seconds"], 0.6 + 1e-6)
        r = self.speech["restart"]
        words = self.speech["words"]
        self.assertEqual(" ".join(words[i]["text"] for i in r["false_start_word_indices"]), "you can")
        self.assertEqual(" ".join(words[i]["text"] for i in r["continuation_word_indices"]),
                         "as soon as you put a filament in")
        pause = words[r["continuation_word_indices"][0]]["start"] - words[r["false_start_word_indices"][-1]]["end"]
        self.assertAlmostEqual(pause, 0.35, places=4)

    # ---------------------------------------------------------------- colours

    def test_colors_and_frame_numbers(self):
        c = self.colors
        self.assertEqual((c["width"], c["height"], c["fps"]), (1280, 720, 30))
        # First, middle and last frame of each second.
        frames = []
        for sec in c["seconds"]:
            frames += [sec["first_frame"], sec["first_frame"] + 15, sec["last_frame"]]
        decoded = gen.decode_frames_rgb(self.out / "colors.mov", frames, FFMPEG)
        for n, rgb in zip(frames, decoded):
            want = c["seconds"][n // 30]["rgb"]
            for x, y in ((640, 360), (100, 600), (1200, 40)):
                got = gen.pixel(rgb, x, y)
                self.assertTrue(all(abs(g - w) <= 6 for g, w in zip(got, want)),
                                f"frame {n} at {x},{y}: {got} != {want}")
            self.assertEqual(gen.read_frame_number(rgb), n)
        # Every second has a distinct colour.
        self.assertEqual(len({tuple(s["rgb"]) for s in c["seconds"]}), len(c["seconds"]))

    def test_colors_container(self):
        probe = gen.find_tool("ffprobe")
        if not probe:
            self.skipTest("no ffprobe")
        r = subprocess.run([probe, "-v", "error", "-show_entries",
                            "stream=codec_type,width,height,r_frame_rate,channels,sample_rate:format=duration",
                            "-of", "json", str(self.out / "colors.mov")], capture_output=True, text=True)
        info = json.loads(r.stdout)
        v = next(s for s in info["streams"] if s["codec_type"] == "video")
        a = next(s for s in info["streams"] if s["codec_type"] == "audio")
        self.assertEqual((v["width"], v["height"], v["r_frame_rate"]), (1280, 720, "30/1"))
        self.assertEqual((a["channels"], a["sample_rate"]), (2, "48000"))
        self.assertAlmostEqual(float(info["format"]["duration"]), self.colors["duration"], delta=0.05)
        # Timecode clip starts at 01:00:00:00.
        r = subprocess.run([probe, "-v", "error", "-show_entries", "stream_tags=timecode:format_tags=timecode",
                            "-of", "json", str(self.out / "timecode_start.mov")], capture_output=True, text=True)
        self.assertIn("01:00:00:00", r.stdout)

    # ---------------------------------------------------------------- tones

    def test_tone_peaks_and_loudness(self):
        self.assertEqual(sorted(t["expected_lufs_integrated"] for t in self.tones["tones"]), [-33.0, -23.0, -13.0])
        for t in self.tones["tones"]:
            rate, ch, s = gen.read_wav(self.out / t["file"])
            self.assertEqual((rate, ch), (48000, 2))
            self.assertEqual(len(s), 2 * rate * t["duration"])
            peak = max(abs(x) for x in s[:4800])  # the waveform repeats every 48 samples
            self.assertAlmostEqual(20 * math.log10(peak / 32768), t["peak_dbfs"], delta=0.01)
            self.assertEqual(s[0::2][:4800], s[1::2][:4800])
            # Cross-check with ffmpeg's EBU R128 meter.
            r = subprocess.run([FFMPEG, "-hide_banner", "-nostats", "-i", str(self.out / t["file"]),
                                "-filter_complex", "ebur128", "-f", "null", "-"], capture_output=True, text=True)
            m = re.findall(r"I:\s+(-?[\d.]+) LUFS", r.stderr)
            self.assertTrue(m, r.stderr[-500:])
            self.assertAlmostEqual(float(m[-1]), t["expected_lufs_integrated"], delta=0.2)

    # ---------------------------------------------------------------- FCPXML

    def _parse(self, name):
        root = ET.parse(self.out / name).getroot()
        self.assertEqual(root.tag, "fcpxml")
        self.assertEqual(root.get("version"), "1.11")
        fmt = root.find("resources/format")
        self.assertEqual((fmt.get("frameDuration"), fmt.get("width"), fmt.get("height")), ("100/3000s", "1280", "720"))
        for asset in root.iter("asset"):
            self.assertTrue(asset.get("duration"))
            self.assertTrue(asset.get("hasAudio") == "1")
            src = asset.find("media-rep").get("src")
            u = urlparse(src)
            self.assertEqual(u.scheme, "file")
            self.assertTrue(Path(unquote(u.path)).is_file(), src)
        self.assertEqual(root.find("event").get("name"), "AI Edit Test")
        return root

    def test_timecode_fcpxml(self):
        for name, start in (("timecode_start.fcpxml", "0s"), ("timecode_start_ok.fcpxml", "3600s")):
            root = self._parse(name)
            asset = root.find("resources/asset")
            self.assertTrue(asset.find("media-rep").get("src").endswith("/timecode_start.mov"))
            self.assertEqual(asset.get("start"), start)
            self.assertEqual(root.find(".//spine/asset-clip").get("start"), start)

    def test_bad_uid_fcpxml(self):
        root = self._parse("bad_uid.fcpxml")
        asset = root.find("resources/asset")
        self.assertEqual(asset.get("uid"), gen.FABRICATED_UID)
        self.assertTrue(asset.find("media-rep").get("src").endswith("/colors.mov"))

    def test_ai_edit_test_fcpxml_matches_truth(self):
        root = self._parse("ai_edit_test.fcpxml")
        self.assertEqual(root.find("event/project").get("name"), "AI Edit Test")
        assets = {a.get("id"): Path(unquote(urlparse(a.find("media-rep").get("src")).path)).name
                  for a in root.iter("asset")}
        spine = root.find(".//spine")
        seq = root.find(".//sequence")
        lay = self.layout
        self.assertAlmostEqual(_frac(seq.get("duration")), lay["duration"], places=4)

        # Read every clip's timeline placement back from the XML.
        got = []
        for el in spine:
            t0 = _frac(el.get("offset"))
            dur = _frac(el.get("duration"))
            if el.tag == "gap":
                got.append(("gap", 0, t0, t0 + dur))
                continue
            got.append((el.get("name"), 0, t0, t0 + dur, assets[el.get("ref")], _frac(el.get("start"))))
            for child in el.findall("asset-clip"):  # connected: offset is in the parent's own time
                c0 = t0 + _frac(child.get("offset")) - _frac(el.get("start"))
                got.append((child.get("name"), int(child.get("lane")), c0, c0 + _frac(child.get("duration")),
                            assets[child.get("ref")], _frac(child.get("start"))))
        by_name = {g[0]: g for g in got}
        self.assertEqual(len(got), len(lay["clips"]) + 1)
        for c in lay["clips"]:
            g = by_name[c["name"]]
            self.assertEqual(g[1], c["lane"], c["name"])
            self.assertAlmostEqual(g[2], c["timeline_start"], places=4)
            self.assertAlmostEqual(g[3], c["timeline_end"], places=4)
            self.assertEqual(g[4], c["file"])
            self.assertAlmostEqual(g[5], c["source_start"], places=4)
        self.assertEqual(by_name["speech"][1:3], (-1, 2.0))
        self.assertEqual(by_name["music bed"][1:3], (-2, 0.0))
        self.assertEqual(by_name["music bed"][4], "tone_-33dBFS.wav")

        gap, flash = lay["gap"], lay["flash_frame"]
        self.assertAlmostEqual(by_name["gap"][2], gap["timeline_start"], places=4)
        self.assertAlmostEqual(by_name["gap"][3] - by_name["gap"][2], 1.0, places=4)
        self.assertEqual(flash["frames"], 2)
        self.assertAlmostEqual(by_name["flash"][3] - by_name["flash"][2], 2 / 30, places=4)
        self.assertEqual(flash["rgb"], self.colors["seconds"][1]["rgb"])
        self.assertNotEqual(flash["rgb"], flash["neighbour_rgb_before"])
        # The primary storyline is contiguous: each item starts where the previous one ends.
        prim = [g for g in got if g[1] == 0]
        for a, b in zip(prim, prim[1:]):
            self.assertAlmostEqual(a[3], b[2], places=4)
        # Nothing hangs past the project's end.
        for g in got:
            self.assertLessEqual(g[3], lay["duration"] + 1e-6, g[0])
        # Word times on the timeline are the speech clip's offset plus the file time.
        for w in lay["speech_words_on_timeline"][:5]:
            self.assertAlmostEqual(w["start"], 2.0 + self.speech["words"][w["index"]]["start"], places=5)

    def test_fcpxml_valid_against_fcp_dtd(self):
        """DTD-validate when a Final Cut Pro install and xmllint are present (read-only)."""
        xmllint = shutil.which("xmllint")
        dtds = glob.glob("/Applications/Final Cut Pro*.app/Contents/Frameworks/Interchange.framework/"
                         "Versions/A/Resources/FCPXMLv1_11.dtd")
        if not (xmllint and dtds):
            self.skipTest("no xmllint or FCPXML 1.11 DTD")
        # xmllint cannot resolve the DTD from a path with spaces: copy it next to the files.
        dtd = self.out / "FCPXMLv1_11.dtd"
        shutil.copyfile(dtds[0], dtd)
        try:
            for name in ("ai_edit_test.fcpxml", "bad_uid.fcpxml", "timecode_start.fcpxml",
                         "timecode_start_ok.fcpxml"):
                r = subprocess.run([xmllint, "--noout", "--dtdvalid", str(dtd), str(self.out / name)],
                                   capture_output=True, text=True)
                self.assertEqual(r.returncode, 0, f"{name}: {r.stderr}")
        finally:
            dtd.unlink()


if __name__ == "__main__":
    unittest.main()
