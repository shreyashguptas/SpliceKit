#!/usr/bin/env python3
"""EBU R128 loudness: the `loudness` helper (helpers/loudness.swift) on synthetic signals,
cross-checked against ffmpeg's ebur128 filter, and the measure_loudness MCP tool around it.

The signals are written with the stdlib (wave + math): EBU Tech 3341's 1 kHz stereo sine
at -23 and -33 dBFS (they must read -23.0 and -33.0 LUFS within 0.1 LU), a loud burst (two
level jumps), a signal over -1 dBTP (clipping), and voice / music stems with a known gap.
The helper is the checkout's build/loudness when it is newer than its source; otherwise it
is compiled into a temporary folder with swiftc (the tests skip when neither works). The
ffmpeg cross-check (within 0.3 LU) runs when /opt/homebrew/bin/ffmpeg (or ffmpeg on PATH)
exists, and includes speech made with macOS `say` when that exists. No Final Cut Pro, no
bridge: the fake bridge records that measure_loudness never calls it.
"""
import array
import math
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
import wave
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from support.server_loader import load_server_module, set_package_global  # noqa: E402
from support.fake_bridge import FakeBridgeMixin  # noqa: E402

REPO = Path(__file__).resolve().parents[1]
SOURCE = REPO / "helpers" / "loudness.swift"
BUILT = REPO / "build" / "loudness"
RATE = 48000


def _ffmpeg():
    for p in ("/opt/homebrew/bin/ffmpeg", shutil.which("ffmpeg") or ""):
        if p and os.access(p, os.X_OK):
            return p
    return None


def sine(db, seconds, freq=1000.0, rate=RATE, phase=0.0):
    amp = 10 ** (db / 20.0)
    w = 2 * math.pi * freq / rate
    return [amp * math.sin(w * i + phase) for i in range(int(round(seconds * rate)))]


def write_wav(path, channels, rate=RATE):
    """16-bit PCM WAV of the given channel sample lists (clipped at full scale)."""
    frames = len(channels[0])
    data = array.array("h")
    for i in range(frames):
        for ch in channels:
            data.append(max(-32768, min(32767, int(round(ch[i] * 32767)))))
    with wave.open(str(path), "wb") as w:
        w.setnchannels(len(channels))
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes(data.tobytes())
    return str(path)


def _helper_dir(tmp):
    """A folder holding a current loudness helper, or None."""
    if BUILT.exists() and os.access(BUILT, os.X_OK) and BUILT.stat().st_mtime >= SOURCE.stat().st_mtime:
        return str(BUILT.parent)
    swiftc = shutil.which("swiftc")
    if not swiftc:
        return None
    out = Path(tmp) / "tools"
    out.mkdir(exist_ok=True)
    r = subprocess.run([swiftc, "-O", "-suppress-warnings", "-o", str(out / "loudness"), str(SOURCE)],
                       capture_output=True, text=True, timeout=600)
    return str(out) if r.returncode == 0 else None


class LoudnessFixture(unittest.TestCase):
    """Shared signals, the helper, and a fresh server whose helper lookup is pinned to it."""

    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp(prefix="splicekit-loudness-")
        cls.tools_dir = _helper_dir(cls.tmp)
        cls._old_env = os.environ.get("SPLICEKIT_TOOLS_DIR")
        if cls.tools_dir:
            os.environ["SPLICEKIT_TOOLS_DIR"] = cls.tools_dir
        cls.module = load_server_module()
        cls.tools = {t["name"]: t for t in cls.module.mcp.tools}
        cls.lmod = cls.module._package_modules["splicekit_mcp.tools.loudness"]
        d = Path(cls.tmp)
        s = sine(-23, 20)
        cls.m23 = write_wav(d / "m23.wav", [s, s])
        s = sine(-33, 20)
        cls.m33 = write_wav(d / "m33.wav", [s, s])
        s = sine(-23, 20, rate=44100)
        cls.m23_44k = write_wav(d / "m23_44k.wav", [s, s], rate=44100)
        s = sine(-40, 5) + sine(-10, 2) + sine(-40, 5)
        cls.burst = write_wav(d / "burst.wav", [s, s])
        # A 12 kHz sine sampled at 45 degrees: samples peak at 0.99 * 0.707 (-3.1 dBFS),
        # the waveform between them at 0.99 (-0.1 dBTP).
        s = sine(-0.0873, 5, freq=RATE / 4, phase=math.pi / 4)
        cls.intersample = write_wav(d / "intersample.wav", [s, s])
        # -20 dBFS, hard-clipped (driven 30 dB into full scale) from 2 to 3 s.
        quiet, hot = sine(-20, 2), [max(-1.0, min(1.0, 31.6 * v)) for v in sine(-20, 1, phase=0.3)]
        s = quiet + hot + sine(-20, 2)
        cls.clipped = write_wav(d / "clipped.wav", [s, s])
        # Stems: voice at -23 throughout but silent for the last 4 s; music at -35, raised to
        # -26 from 8 to 12 s (a 3 LU gap there, 12 LU elsewhere).
        v = sine(-23, 16) + [0.0] * (4 * RATE)
        cls.voice = write_wav(d / "voice.wav", [v, v])
        m = sine(-35, 8, freq=1000.0) + sine(-26, 4, freq=1000.0) + sine(-35, 8, freq=1000.0)
        cls.music = write_wav(d / "music.wav", [m, m])

    @classmethod
    def tearDownClass(cls):
        if cls._old_env is None:
            os.environ.pop("SPLICEKIT_TOOLS_DIR", None)
        else:
            os.environ["SPLICEKIT_TOOLS_DIR"] = cls._old_env
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def setUp(self):
        if not self.tools_dir:
            self.skipTest("the loudness helper is not built and swiftc could not build it")

    def measure(self, path="", **kwargs):
        return self.lmod._measure_file(path, **kwargs)


class HelperMeasurementTests(LoudnessFixture):
    def test_tech3341_minus23_reads_minus23(self):
        mix = self.measure(self.m23)["mix"]
        self.assertAlmostEqual(mix["integratedLufs"], -23.0, delta=0.1)
        self.assertAlmostEqual(mix["shortTermMaxLufs"], -23.0, delta=0.1)
        self.assertAlmostEqual(mix["momentaryMaxLufs"], -23.0, delta=0.1)
        self.assertAlmostEqual(mix["loudnessRangeLu"], 0.0, delta=0.1)
        self.assertAlmostEqual(mix["truePeakDbtp"], -23.0, delta=0.2)
        self.assertAlmostEqual(mix["samplePeakDbfs"], -23.0, delta=0.1)
        self.assertEqual(mix["channels"], 2)
        self.assertEqual(mix["truePeakOversampling"], 4)
        self.assertAlmostEqual(mix["analysedSeconds"], 20.0, delta=0.01)
        self.assertEqual(mix["clipping"]["ranges"], [])
        self.assertEqual(mix["levelJumps"]["events"], [])
        self.assertAlmostEqual(mix["target"]["deltaLu"], -9.0, delta=0.1)
        self.assertTrue(mix["target"]["offTarget"])

    def test_tech3341_minus33_reads_minus33(self):
        mix = self.measure(self.m33)["mix"]
        self.assertAlmostEqual(mix["integratedLufs"], -33.0, delta=0.1)

    def test_other_sample_rate(self):
        mix = self.measure(self.m23_44k)["mix"]
        self.assertEqual(mix["sampleRate"], 44100)
        self.assertAlmostEqual(mix["integratedLufs"], -23.0, delta=0.1)

    def test_target_on_target(self):
        mix = self.measure(self.m23, target_lufs=-23.0)["mix"]
        self.assertFalse(mix["target"]["offTarget"])
        self.assertAlmostEqual(mix["target"]["deltaLu"], 0.0, delta=0.1)

    def test_burst_gives_two_level_jumps(self):
        mix = self.measure(self.burst)["mix"]
        events = mix["levelJumps"]["events"]
        self.assertEqual(len(events), 2, events)
        up, down = events
        self.assertAlmostEqual(up["time"], 5.0, delta=0.2)
        self.assertGreater(up["changeLu"], 20)
        self.assertAlmostEqual(up["beforeLufs"], -40.0, delta=0.2)
        self.assertAlmostEqual(down["time"], 7.0, delta=0.2)
        self.assertLess(down["changeLu"], -20)
        self.assertEqual(mix["clipping"]["ranges"], [])

    def test_steady_level_change_below_threshold_is_not_a_jump(self):
        mix = self.measure(self.burst, jump_lu=40.0)["mix"]
        self.assertEqual(mix["levelJumps"]["events"], [])

    def test_intersample_peak_is_clipping(self):
        mix = self.measure(self.intersample)["mix"]
        self.assertAlmostEqual(mix["samplePeakDbfs"], -3.1, delta=0.1)
        self.assertGreater(mix["truePeakDbtp"], -1.0)
        self.assertLess(mix["truePeakDbtp"], 0.5)
        self.assertEqual(len(mix["clipping"]["ranges"]), 1)

    def test_hard_clipped_range(self):
        mix = self.measure(self.clipped)["mix"]
        ranges = mix["clipping"]["ranges"]
        self.assertEqual(len(ranges), 1, ranges)
        self.assertAlmostEqual(ranges[0]["start"], 2.0, delta=0.11)
        self.assertAlmostEqual(ranges[0]["end"], 3.0, delta=0.11)
        self.assertGreaterEqual(ranges[0]["maxDbtp"], -0.1)

    def test_start_end_window(self):
        mix = self.measure(self.burst, start_seconds=4.0, end_seconds=8.0)["mix"]
        self.assertAlmostEqual(mix["analysisStart"], 4.0, delta=0.001)
        self.assertAlmostEqual(mix["analysedSeconds"], 4.0, delta=0.01)
        self.assertAlmostEqual(mix["curve"]["times"][0], 4.0, delta=0.001)
        self.assertAlmostEqual(mix["truePeakDbtp"], -10.0, delta=0.2)

    def test_curve_is_downsampled(self):
        mix = self.measure(self.m23, max_points=50)["mix"]
        curve = mix["curve"]
        self.assertLessEqual(len(curve["times"]), 50)
        self.assertEqual(len(curve["times"]), len(curve["shortTermLufs"]))
        self.assertEqual(len(curve["times"]), len(curve["momentaryMaxLufs"]))
        for v in curve["shortTermLufs"]:
            self.assertAlmostEqual(v, -23.0, delta=0.15)

    def test_voice_music_gap(self):
        data = self.measure("", voice_path=self.voice, music_path=self.music)
        self.assertNotIn("mix", data)
        g = data["gap"]
        self.assertAlmostEqual(data["voice"]["integratedLufs"], -23.0, delta=0.1)
        self.assertAlmostEqual(g["speechThresholdLufs"], -38.0, delta=0.1)
        self.assertAlmostEqual(g["minGapLu"], 3.0, delta=0.15)
        self.assertTrue(8.0 <= g["minGapAt"] <= 12.0, g["minGapAt"])
        self.assertAlmostEqual(g["medianGapLu"], 12.0, delta=0.15)
        # The voice speaks for 16 s (its 400 ms window reaches past that by 0.2 s at most).
        self.assertTrue(15.9 <= g["voiceActiveSeconds"] <= 16.3, g["voiceActiveSeconds"])
        self.assertEqual(len(g["lowGapRanges"]), 1, g["lowGapRanges"])
        r = g["lowGapRanges"][0]
        self.assertTrue(6.0 <= r["start"] <= 8.0 and 12.0 <= r["end"] <= 14.0, r)
        self.assertAlmostEqual(r["musicLufs"], -26.0, delta=0.15)
        self.assertEqual(len(g["curve"]["times"]), len(g["curve"]["gapLu"]))
        # Where the voice is silent the gap curve has no value.
        self.assertIsNone(g["curve"]["gapLu"][-1])

    def test_gap_threshold_is_adjustable(self):
        g = self.measure("", voice_path=self.voice, music_path=self.music, min_voice_gap_lu=2.0)["gap"]
        self.assertEqual(g["lowGapRanges"], [])
        g = self.measure("", voice_path=self.voice, music_path=self.music, min_voice_gap_lu=13.0)["gap"]
        self.assertEqual(len(g["lowGapRanges"]), 1)   # all of the speech
        self.assertGreater(g["lowGapSeconds"], 15.0)

    def test_helper_errors(self):
        notaudio = Path(self.tmp) / "not-audio.wav"
        notaudio.write_bytes(b"not audio at all")
        with self.assertRaises(self.lmod.LoudnessError):
            self.measure(str(notaudio))
        with self.assertRaises(self.lmod.LoudnessError) as ctx:
            self.measure(self.m23, start_seconds=30.0)
        self.assertIn("empty range", str(ctx.exception))


@unittest.skipUnless(_ffmpeg(), "ffmpeg is not installed")
class FfmpegCrossCheckTests(LoudnessFixture):
    """Integrated loudness within 0.3 LU of ffmpeg's ebur128 (and LRA within 1 LU)."""

    def ffmpeg_ebur128(self, path):
        r = subprocess.run([_ffmpeg(), "-nostats", "-hide_banner", "-i", path, "-af", "ebur128=peak=true",
                            "-f", "null", "-"], capture_output=True, text=True, timeout=120)
        summary = r.stderr[r.stderr.rfind("Summary:"):]
        i = float(re.search(r"I:\s+(-?[\d.]+) LUFS", summary).group(1))
        lra = float(re.search(r"LRA:\s+(-?[\d.]+) LU", summary).group(1))
        peak = float(re.search(r"True peak:\s+Peak:\s+(-?[\d.]+|-inf) dBFS", summary).group(1))
        return i, lra, peak

    def check(self, path, lra_delta=1.0):
        mix = self.measure(path)["mix"]
        i, lra, peak = self.ffmpeg_ebur128(path)
        self.assertAlmostEqual(mix["integratedLufs"], i, delta=0.3, msg=f"{path}: ffmpeg I {i}")
        self.assertAlmostEqual(mix["loudnessRangeLu"], lra, delta=lra_delta, msg=f"{path}: ffmpeg LRA {lra}")
        self.assertAlmostEqual(mix["truePeakDbtp"], peak, delta=0.6, msg=f"{path}: ffmpeg true peak {peak}")
        return mix

    def test_tones(self):
        for path in (self.m23, self.m33, self.m23_44k, self.burst, self.clipped):
            with self.subTest(path=os.path.basename(path)):
                self.check(path)

    @unittest.skipUnless(shutil.which("say"), "macOS `say` is not available")
    def test_speech_and_a_mix(self):
        d = Path(self.tmp)
        aiff = d / "speech.aiff"
        r = subprocess.run(["say", "-o", str(aiff),
                            "Loudness is measured in LUFS. The integrated loudness of this sentence is gated, "
                            "so the pauses between the words do not pull it down. Music under a voice should "
                            "sit well below it."], capture_output=True, timeout=120)
        if r.returncode != 0 or not aiff.exists():
            self.skipTest(f"`say` could not write a file: {r.stderr.decode(errors='replace')}")
        self.check(str(aiff))
        # A real mix: the speech at 48 kHz stereo over a quiet tone bed.
        mix = d / "speech_mix.wav"
        r = subprocess.run([_ffmpeg(), "-y", "-loglevel", "error", "-i", str(aiff), "-f", "lavfi", "-i",
                            "sine=frequency=330:duration=30", "-filter_complex",
                            "[0:a]aresample=48000,pan=stereo|c0=c0|c1=c0[v];[1:a]volume=-24dB,aresample=48000,"
                            "pan=stereo|c0=c0|c1=c0[m];[v][m]amix=inputs=2:duration=first:normalize=0",
                            "-c:a", "pcm_s16le", str(mix)], capture_output=True, text=True, timeout=120)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.check(str(mix))


class MeasureLoudnessToolTests(FakeBridgeMixin, LoudnessFixture):
    def setUp(self):
        super().setUp()
        self.calls = self._install_bridge(lambda method, params: {"error": "the bridge must not be called"})

    def tearDown(self):
        self.assertEqual(self.calls, [], "measure_loudness must not call the bridge")

    def run_tool(self, *args, **kwargs):
        out = self.tools["measure_loudness"]["func"](*args, **kwargs)
        self.assertIsInstance(out, str)
        return out

    def test_registered_read_only(self):
        tool = self.tools["measure_loudness"]
        self.assertTrue(tool["annotations"]["readOnlyHint"])
        self.assertFalse(tool["annotations"]["destructiveHint"])
        self.assertIn("measure_loudness", self.module.READ_ONLY_TOOLS)
        self.assertIn("measure_loudness", self.module.mcp.instructions)
        doc = tool["func"].__doc__
        for phrase in ("ITU-R BS.1770-4", "true peak", "voice-minus-music", "-14 LUFS", "Final Cut Pro is not involved",
                       "from_timeline=True"):
            self.assertIn(phrase, doc)

    def test_rejects_bad_arguments_without_running_the_helper(self):
        ran = []
        original = self.lmod._measure_file
        set_package_global(self.module, "_measure_file", lambda *a, **k: ran.append(1))
        try:
            cases = [
                dict(path=self.m23, detail="everything"),
                dict(path=self.m23, start_seconds=float("nan")),
                dict(path=self.m23, end_seconds=float("inf")),
                dict(path=self.m23, start_seconds=-1.0),
                dict(path=self.m23, start_seconds=5.0, end_seconds=5.0),
                dict(path=self.m23, target_lufs=3.0),
                dict(path=self.m23, target_lufs=float("nan")),
                dict(path=self.m23, min_voice_gap_lu=-1.0),
                dict(path=self.m23, voice_path=self.voice),
                dict(path=self.m23, music_path=self.music),
                dict(path=""),
                dict(path="   "),
                dict(path=str(Path(self.tmp) / "missing.wav")),
                dict(path="", voice_path=self.voice, music_path=str(Path(self.tmp) / "missing.wav")),
            ]
            for kwargs in cases:
                with self.subTest(kwargs=kwargs):
                    self.assertTrue(self.run_tool(**kwargs).startswith("Error:"))
        finally:
            set_package_global(self.module, "_measure_file", original)
        self.assertEqual(ran, [])

    def test_summary_text(self):
        out = self.run_tool(self.m23)
        self.assertIn("Integrated: -23.0 LUFS; target -14.0 LUFS: 9.0 LU below (OFF TARGET", out)
        self.assertIn("True peak: -23.0 dBTP", out)
        self.assertIn("Loudness range (LRA): 0.0 LU", out)
        self.assertIn("Short-term max: -23.0 LUFS", out)
        self.assertIn("whole mix off target", out)
        self.assertIn("change the mix by +9.0 dB", out)
        self.assertNotIn("Curves and flags (JSON", out)

    def test_flags_in_text(self):
        out = self.run_tool(self.burst, target_lufs=-10.6)
        self.assertIn("level jumps", out)
        self.assertRegex(out, r"5\.\d\d s \+2\d\.\d LU \(-40\.0 -> ")
        self.assertNotIn("off target", out)
        out = self.run_tool(self.clipped)
        self.assertRegex(out, r"clipping: true peak above -1\.0 dBTP in 1 range\(s\): 2\.\d\d-3\.\d\d s")

    def test_stems_text_and_full_detail(self):
        out = self.run_tool("", voice_path=self.voice, music_path=self.music, detail="full")
        self.assertIn("Voice vs music: voice.wav / music.wav", out)
        self.assertRegex(out, r"gap \(voice minus music over the speech in a 3 s window, LU\): min 3\.\d at ")
        self.assertIn("music too close to the voice (gap under 10.0 LU)", out)
        self.assertNotIn("Mix:", out)
        tail = out.split("Curves and flags (JSON", 1)[1].split("\n", 1)[1]
        import json
        full = json.loads(tail)
        self.assertIn("gap", full)
        self.assertIn("curve", full["voice"])
        self.assertIn("lowGapRanges", full["gap"])

    def test_mix_and_stems_together(self):
        out = self.run_tool(self.m23, voice_path=self.voice, music_path=self.music, min_voice_gap_lu=2.0)
        self.assertIn("Mix: m23.wav", out)
        self.assertIn("music never within 2.0 LU of the voice", out)

    def test_range_arguments_reach_the_helper(self):
        out = self.run_tool(self.burst, start_seconds=4.0, end_seconds=8.0)
        self.assertIn("Mix: burst.wav, 4.00-8.00 s", out)

    def test_helper_failure_is_an_error_answer(self):
        notaudio = Path(self.tmp) / "garbage.wav"
        notaudio.write_bytes(b"\x00" * 64)
        out = self.run_tool(str(notaudio))
        self.assertTrue(out.startswith("Error:"), out)

    def test_missing_helper(self):
        original = self.lmod._find_loudness_helper
        set_package_global(self.module, "_find_loudness_helper", lambda: None)
        try:
            out = self.run_tool(self.m23)
        finally:
            set_package_global(self.module, "_find_loudness_helper", original)
        self.assertTrue(out.startswith("Error: the loudness helper is not built"), out)
        self.assertIn("make tools", out)

    def test_helper_lookup_prefers_the_env_folder(self):
        cands = self.lmod._helper_candidates()
        self.assertEqual(cands[0], os.path.join(self.tools_dir, "loudness"))
        self.assertIn(str(REPO / "build" / "loudness"), cands)
        self.assertIn(os.path.expanduser("~/Library/Application Support/SpliceKit/tools/loudness"), cands)


if __name__ == "__main__":
    unittest.main()
