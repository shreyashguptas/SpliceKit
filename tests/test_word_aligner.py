#!/usr/bin/env python3
"""The word-edge refiner (helpers/word-aligner.swift), measured on speech with known edges.

macOS `say` speaks each word into its own file; each is trimmed to where its sound starts
and ends, and the words are joined with known pauses over a faint noise floor, so every
word's true start and end are known to the sample. A voiced span with no word in the list
(a planted restart) sits in one long pause. Every edge is then pushed up to ±0.3 s off
(what Whisper's word times were measured doing), the aligner runs on the file, and:
  - the median edge error is under 30 ms and the worst under 80 ms,
  - the planted span is reported in speechWithoutWords,
  - words never overlap or cross their neighbours.

Run on its own for the numbers (`python3 tests/test_word_aligner.py -v`): it prints the
edge error before and after refinement. No speech model, no download, no Final Cut Pro.
"""

import json
import math
import random
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
import wave
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
SOURCE = REPO_ROOT / "helpers" / "word-aligner.swift"
RATE = 16000

SENTENCE = (
    "as soon as you put a filament in the printer the nozzle heats up and the extruder "
    "pulls it down through the hot end so you can watch the first layer go down slowly "
    "then check that the bed is level before you walk away"
).split()
PLANTED = "you can"      # a restart the transcript leaves out


def _read_wav(path):
    with wave.open(str(path), "rb") as w:
        assert w.getnchannels() == 1 and w.getsampwidth() == 2, path
        rate = w.getframerate()
        raw = w.readframes(w.getnframes())
    samples = [v / 32768.0 for v in struct.unpack("<%dh" % (len(raw) // 2), raw)]
    if rate != RATE:
        raise unittest.SkipTest(f"say wrote {rate} Hz, not {RATE}")
    return samples


def _say(text, path):
    subprocess.run(["say", "-o", str(path), "--data-format=LEI16@%d" % RATE, text],
                   check=True, capture_output=True, timeout=60)
    return _read_wav(path)


def _trim(samples, threshold=0.004):
    """The word's own sound: from the first to the last sample above about -48 dBFS."""
    idx = [i for i, v in enumerate(samples) if abs(v) > threshold]
    if not idx:
        return []
    return samples[idx[0]:idx[-1] + 1]


def build_fixture(folder, seed=7):
    """Writes speech.wav; returns (true word edges [(text, start, end)], planted span)."""
    rng = random.Random(seed)
    clips = {}
    for text in set(SENTENCE) | {PLANTED}:
        clips[text] = _trim(_say(text, Path(folder) / ("w_%d.wav" % len(clips))))
    audio = [0.0] * int(0.8 * RATE)
    truth = []
    planted = None
    plant_after = len(SENTENCE) // 2
    for i, text in enumerate(SENTENCE):
        start = len(audio) / RATE
        audio.extend(clips[text])
        truth.append((text, start, len(audio) / RATE))
        gap = rng.uniform(0.12, 0.45)
        if i == plant_after:
            # A long pause with the unlisted restart in the middle of it.
            audio.extend([0.0] * int(0.7 * RATE))
            p0 = len(audio) / RATE
            audio.extend(clips[PLANTED])
            planted = (p0, len(audio) / RATE)
            gap = 0.7
        audio.extend([0.0] * int(gap * RATE))
    audio.extend([0.0] * int(0.8 * RATE))
    # A faint noise floor (about -66 dBFS), as a real room has.
    noise = random.Random(seed + 1)
    frames = bytearray()
    for v in audio:
        x = v + noise.gauss(0.0, 0.0005)
        frames += struct.pack("<h", max(-32768, min(32767, int(round(x * 32767)))))
    with wave.open(str(Path(folder) / "speech.wav"), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(RATE)
        w.writeframes(bytes(frames))
    return truth, planted


def perturb(truth, seed=11, amount=0.3):
    """The engine's estimate: every edge up to ±amount off, kept in order like an engine's."""
    rng = random.Random(seed)
    words, previous_end = [], 0.0
    for text, start, end in truth:
        s = max(previous_end, start + rng.uniform(-amount, amount))
        e = max(s + 0.04, end + rng.uniform(-amount, amount))
        words.append({"word": text, "startTime": round(s, 3), "endTime": round(e, 3)})
        previous_end = e
    return words


def whisper_like(truth, seed=13):
    """Whisper's estimate: each word starts where the word before it ended (the pause folded
    into it), and its end is up to 0.25 s early or 0.1 s late, as measured on real speech."""
    rng = random.Random(seed)
    words, previous_end = [], max(0.0, truth[0][1] - 0.3)
    for text, start, end in truth:
        e = max(previous_end + 0.06, end + rng.uniform(-0.25, 0.1))
        words.append({"word": text, "startTime": round(previous_end, 3), "endTime": round(e, 3)})
        previous_end = e
    return words


def edge_errors(truth, words, start_key, end_key):
    errors = []
    for (_, s, e), w in zip(truth, words):
        errors.append(abs(w[start_key] - s))
        errors.append(abs(w[end_key] - e))
    return sorted(errors)


def median(values):
    return values[len(values) // 2]


class WordAlignerBenchmark(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if sys.platform != "darwin" or not shutil.which("say") or not shutil.which("swiftc"):
            raise unittest.SkipTest("needs macOS say and swiftc")
        cls.tmp = tempfile.TemporaryDirectory(prefix="splicekit-word-aligner-")
        folder = Path(cls.tmp.name)
        cls.binary = folder / "word-aligner"
        built = subprocess.run(["swiftc", "-O", "-suppress-warnings", "-o", str(cls.binary), str(SOURCE)],
                               capture_output=True, text=True, timeout=600)
        if built.returncode != 0:
            raise AssertionError("building word-aligner failed:\n" + built.stderr[-4000:])
        try:
            cls.truth, cls.planted = build_fixture(folder)
        except (subprocess.SubprocessError, OSError) as exc:
            raise unittest.SkipTest(f"say could not synthesize the fixture: {exc}")
        cls.audio = folder / "speech.wav"
        cls.estimate = perturb(cls.truth)
        cls.result = cls._align(cls.estimate)
        cls.words = cls.result["words"]
        cls.before = edge_errors(cls.truth, cls.estimate, "startTime", "endTime")
        cls.after = edge_errors(cls.truth, cls.words, "start", "end")
        cls.whisper = whisper_like(cls.truth)
        cls.whisper_words = cls._align(cls.whisper)["words"]
        cls.whisper_before = edge_errors(cls.truth, cls.whisper, "startTime", "endTime")
        cls.whisper_after = edge_errors(cls.truth, cls.whisper_words, "start", "end")
        if "-v" in sys.argv or "--verbose" in sys.argv:
            for label, before, after in (("edges perturbed by up to ±0.3 s", cls.before, cls.after),
                                         ("Whisper-like starts", cls.whisper_before, cls.whisper_after)):
                print(f"\nword-aligner on {len(cls.truth)} words, {label}:\n"
                      f"  before: median {median(before) * 1000:.0f} ms, worst {before[-1] * 1000:.0f} ms\n"
                      f"  after:  median {median(after) * 1000:.0f} ms, worst {after[-1] * 1000:.0f} ms")
            print(f"  speechWithoutWords: {cls.result['speechWithoutWords']} (planted "
                  f"{cls.planted[0]:.2f}-{cls.planted[1]:.2f} s)")

    @classmethod
    def _align(cls, estimate):
        ran = subprocess.run([str(cls.binary), str(cls.audio), "--words", "-"], input=json.dumps(estimate),
                             capture_output=True, text=True, timeout=120)
        if ran.returncode != 0:
            raise AssertionError("word-aligner failed:\n" + ran.stderr[-4000:])
        return json.loads(ran.stdout)

    @classmethod
    def tearDownClass(cls):
        tmp = getattr(cls, "tmp", None)
        if tmp:
            tmp.cleanup()

    def test_every_word_comes_back_in_order(self):
        self.assertEqual(len(self.words), len(self.truth))
        self.assertEqual([w["word"] for w in self.words], [t[0] for t in self.truth])
        self.assertEqual([w["index"] for w in self.words], list(range(len(self.truth))))

    def test_refinement_beats_the_estimate(self):
        self.assertGreater(median(self.before), 0.1, "the perturbation should be large")
        self.assertLess(median(self.after), median(self.before) / 3)

    def test_median_edge_error_under_30_ms(self):
        self.assertLess(median(self.after), 0.030,
                        f"median {median(self.after) * 1000:.1f} ms; errors {self.after[-10:]}")

    def test_worst_edge_error_under_80_ms(self):
        worst = [(abs(w["start"] - s), abs(w["end"] - e), t) for (t, s, e), w in zip(self.truth, self.words)]
        self.assertLess(self.after[-1], 0.080, f"worst {self.after[-1] * 1000:.1f} ms: "
                        f"{sorted(worst, key=lambda x: -max(x[0], x[1]))[:3]}")

    def test_whisper_like_starts_are_moved_onto_the_word(self):
        # Every start early by the whole pause before it: a word must not take the voice of
        # the word before it.
        self.assertGreater(median(self.whisper_before), 0.1, "the Whisper-like estimate should be off")
        self.assertLess(median(self.whisper_after), 0.030,
                        f"median {median(self.whisper_after) * 1000:.1f} ms")
        self.assertLess(self.whisper_after[-1], 0.080, f"worst {self.whisper_after[-1] * 1000:.1f} ms")

    def test_words_never_overlap_or_cross(self):
        for a, b in zip(self.words, self.words[1:]):
            self.assertLess(a["start"], a["end"])
            self.assertLessEqual(a["end"], b["start"] + 1e-9, (a, b))

    def test_adjusted_reports_the_move(self):
        for w in self.words:
            moved = max(abs(w["start"] - w["originalStart"]), abs(w["end"] - w["originalEnd"]))
            self.assertAlmostEqual(w["adjusted"], moved, delta=0.0015)
            # Earlier by at most --max-shift; later by at most the estimate's own length.
            length = max(0.35, w["originalEnd"] - w["originalStart"])
            for edge, original in (("onset", "originalStart"), ("offset", "originalEnd")):
                self.assertGreaterEqual(w[edge] - w[original], -0.35 - 0.011, (edge, w))
                self.assertLessEqual(w[edge] - w[original], length + 0.011, (edge, w))

    def test_planted_restart_is_speech_without_words(self):
        p0, p1 = self.planted
        spans = self.result["speechWithoutWords"]
        hits = [s for s in spans if min(s["end"], p1) - max(s["start"], p0) > 0.5 * (p1 - p0)]
        self.assertTrue(hits, f"planted {p0:.2f}-{p1:.2f} s not reported; got {spans}")
        # Nothing else in this clean fixture is speech without words.
        self.assertEqual(len(spans), len(hits), spans)

    def test_bad_input_is_refused(self):
        ran = subprocess.run([str(self.binary), str(self.audio), "--words", "-"], input="not json",
                             capture_output=True, text=True, timeout=60)
        self.assertEqual(ran.returncode, 1)
        self.assertIn("ERROR:", ran.stderr)
        ran = subprocess.run([str(self.binary), "/nonexistent/file.wav", "--words", "-"],
                             input='[{"start": 1, "end": 2}]', capture_output=True, text=True, timeout=60)
        self.assertEqual(ran.returncode, 2)


class WordAlignerBuildTests(unittest.TestCase):
    """How the helper is built and found, read from the sources (no build needed)."""

    def test_makefile_builds_and_installs_it_like_the_other_helpers(self):
        makefile = (REPO_ROOT / "Makefile").read_text(encoding="utf-8")
        self.assertIn("WORD_ALIGNER = $(BUILD_DIR)/word-aligner", makefile)
        self.assertRegex(makefile, r"tools: [^\n]*\$\(WORD_ALIGNER\)")
        self.assertIn("helpers/word-aligner.swift", makefile)
        self.assertRegex(makefile, r"for h in silence-detector [^\n]*word-aligner")

    def test_header_documents_the_method(self):
        header = SOURCE.read_text(encoding="utf-8").split("import AVFoundation")[0]
        for needle in ("16 kHz mono", "10 ms", "spectral flux", "noise floor", "hysteresis",
                       "0.35 s earlier", "20 ms guard", "Speech without words"):
            self.assertIn(needle, header)


if __name__ == "__main__":
    unittest.main()
