#!/usr/bin/env python3
"""Offline tests for word-edge refinement, verbatim mode and safe cuts.

The MCP side, against the fake bridge: open_transcript forwards alignment / verbatim
(and only when given), delete_transcript_words forwards pad_ms / snap (and only when not
the defaults), both refuse bad values, and get_transcript shows the alignment used and each
span of voice with no words as a warning.

The source side: every engine's run goes through the word aligner before it finishes,
the panel finds the word-aligner helper, the Whisper and Parakeet helpers take
--verbatim and are passed it, and the bridge reads the new parameters.
"""
import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_mcp_tool_annotations import load_server_module  # noqa: E402
from support.fake_bridge import FakeBridgeMixin  # noqa: E402

PANEL = ROOT / "Sources" / "Panels" / "Transcript"


def read(path: Path) -> str:
    return path.read_text(encoding="utf-8")


class AlignmentToolTests(FakeBridgeMixin, unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.module = load_server_module()

    # ── open_transcript ───────────────────────────────────────────────────

    def test_open_transcript_forwards_alignment_and_verbatim(self):
        calls = self._install_bridge(lambda m, p: {"status": "started"})
        self.module.open_transcript(alignment="none")
        self.module.open_transcript(alignment=" Refine ", verbatim=True)
        self.module.open_transcript(verbatim=False)
        self.module.open_transcript()
        self.assertEqual(calls, [
            ("transcript.open", {"alignment": "none"}),
            ("transcript.open", {"alignment": "refine", "verbatim": True}),
            ("transcript.open", {"verbatim": False}),
            ("transcript.open", {}),
        ])

    def test_open_transcript_refuses_unknown_alignment(self):
        calls = self._install_bridge(lambda m, p: {"status": "started"})
        out = self.module.open_transcript(alignment="forced")
        self.assertIn('alignment must be "refine" or "none"', out)
        self.assertEqual(calls, [])

    # ── delete_transcript_words ───────────────────────────────────────────

    def test_delete_words_defaults_send_todays_request(self):
        calls = self._install_bridge(lambda m, p: {"status": "ok"})
        self.module.delete_transcript_words(start_index=5, count=3)
        self.assertEqual(calls, [("transcript.deleteWords", {"startIndex": 5, "count": 3})])

    def test_delete_words_forwards_pad_and_snap(self):
        calls = self._install_bridge(lambda m, p: {"status": "ok"})
        self.module.delete_transcript_words(start_index=5, count=3, pad_ms=40, snap="silence")
        self.module.delete_transcript_words(start_index=1, count=1, snap="SILENCE")
        self.module.delete_transcript_words(start_index=1, count=1, pad_ms=25)
        self.assertEqual(calls, [
            ("transcript.deleteWords", {"startIndex": 5, "count": 3, "padMs": 40.0, "snap": "silence"}),
            ("transcript.deleteWords", {"startIndex": 1, "count": 1, "snap": "silence"}),
            ("transcript.deleteWords", {"startIndex": 1, "count": 1, "padMs": 25.0}),
        ])

    def test_delete_words_refuses_bad_pad_and_snap(self):
        calls = self._install_bridge(lambda m, p: {"status": "ok"})
        self.assertIn("pad_ms must be 0 or more",
                      self.module.delete_transcript_words(start_index=0, count=1, pad_ms=-5))
        self.assertIn('snap must be "silence" or "none"',
                      self.module.delete_transcript_words(start_index=0, count=1, snap="zero-crossing"))
        self.assertEqual(calls, [])

    # ── get_transcript ────────────────────────────────────────────────────

    def test_get_transcript_shows_alignment_and_voice_without_words(self):
        state = {
            "status": "ready", "wordCount": 2, "silenceCount": 0,
            "alignment": {"mode": "refine", "applied": True, "wordsAligned": 120, "wordsMoved": 87,
                          "medianAdjustedMs": 41, "maxAdjustedMs": 290},
            "verbatim": True,
            "speechWithoutWords": [{
                "startTime": 12.3, "endTime": 12.9, "duration": 0.6,
                "warning": "voice with no words at 12.3–12.9 s — a restart or word may be missing"}],
            "words": [{"index": 0, "text": "Hello", "startTime": 1.0, "endTime": 1.5}],
        }
        self._install_bridge(lambda m, p: state)
        out = self.module.get_transcript()
        self.assertIn("Alignment: refine", out)
        self.assertIn("120 words checked, 87 moved", out)
        self.assertIn("Verbatim: on", out)
        self.assertIn("Speech without words (1;", out)
        self.assertIn("Warning: voice with no words at 12.3–12.9 s — a restart or word may be missing", out)

    def test_get_transcript_alignment_none_and_notes(self):
        self._install_bridge(lambda m, p: {
            "status": "ready", "wordCount": 0,
            "alignment": {"mode": "refine", "applied": False,
                          "note": "this transcript was made without word-edge refinement; transcribe again to refine",
                          "verbatimNote": "verbatim is supported by Whisper and Parakeet only; Apple Speech ran as usual"}})
        out = self.module.get_transcript()
        self.assertIn("Alignment: refine (not applied)", out)
        self.assertIn("Alignment note: this transcript was made without word-edge refinement", out)
        self.assertIn("Verbatim note: verbatim is supported by Whisper and Parakeet only", out)
        self._install_bridge(lambda m, p: {"status": "ready", "wordCount": 0,
                                           "alignment": {"mode": "none"}})
        self.assertIn("Alignment: none (the engine's word times)", self.module.get_transcript())


class AlignmentSourceTests(unittest.TestCase):
    def test_every_engine_finishes_through_the_aligner(self):
        # Parakeet / Whisper (batch and single file), FCP's native engine and Apple Speech
        # (timeline and file mode) all hand their words to refineWordEdgesForClips:then:.
        self.assertGreaterEqual(read(PANEL / "SpliceKitTranscriptPanel+Parakeet.m").count("refineWordEdgesForClips:"), 2)
        self.assertGreaterEqual(read(PANEL / "SpliceKitTranscriptPanel+Engines.m").count("refineWordEdgesForClips:"), 2)
        self.assertIn("refineWordEdgesForClips:", read(PANEL / "SpliceKitTranscriptPanel.m"))

    def test_panel_runs_the_word_aligner_helper(self):
        src = read(PANEL / "SpliceKitTranscriptPanel+Alignment.m")
        self.assertIn('SpliceKit_findHelperTool(@"word-aligner"', src)
        self.assertIn("SpliceKit_runProcess", src)
        self.assertIn("SpliceKitTranscriptPanel+Alignment.m", read(ROOT / "Sources" / "SOURCES.txt"))

    def test_panel_defaults_to_refine(self):
        self.assertRegex(read(PANEL / "SpliceKitTranscriptPanel.m"), r'_alignment\s*=\s*@"refine"')

    def test_helpers_are_passed_verbatim(self):
        src = read(PANEL / "SpliceKitTranscriptPanel+Parakeet.m")
        self.assertEqual(len(re.findall(r'if \(self\.verbatim\) \[\w+ addObject:@"--verbatim"\]', src)), 2)

    def test_whisper_verbatim_is_a_second_prompted_pass_on_the_plain_times(self):
        # WhisperKit's word times are wrong after a prompt, and with blank suppression off
        # (or looking at the wrong position) the decoder ended every window at once: live,
        # one "word" of control tokens at 29.3 s on an 18 s file.
        src = read(ROOT / "helpers" / "whisper-transcriber" / "Sources" / "main.swift")
        self.assertIn('args.contains("--verbatim")', src)
        self.assertIn("prompted.promptTokens = verbatimPromptTokens", src)
        self.assertIn("words = mergeVerbatim(timed: words, verbatim: spoken)", src)
        self.assertIn("whisper.textDecoder.logitsFilters = [FirstSampleFilter(", src)
        self.assertNotIn("suppressBlank = false", src)
        self.assertNotIn("supressTokens = []", src)

    def test_parakeet_verbatim_keeps_raw_tokens(self):
        src = read(ROOT / "helpers" / "parakeet-transcriber" / "Sources" / "main.swift")
        self.assertIn('args.contains("--verbatim")', src)
        self.assertIn("func extractRawWords(", src)
        self.assertRegex(src, r"verbatim\s*\?\s*extractRawWords\(")

    def test_bridge_reads_new_parameters(self):
        src = read(ROOT / "Sources" / "Bridge" / "SpliceKitServerTranscript.m")
        for key in ('@"alignment"', '@"verbatim"', '@"padMs"', '@"snap"'):
            self.assertIn(key, src)
        self.assertIn("deleteWordsFromIndex:", src)
        self.assertIn("padMs:", src)


if __name__ == "__main__":
    unittest.main()
