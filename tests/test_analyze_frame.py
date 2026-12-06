#!/usr/bin/env python3
"""Offline tests for analyze_frame (scopes as numbers) and the stdlib PNG decoder behind it.

Frames of known colour are written as PNGs here (every filter type, 8- and 16-bit, RGB, RGBA,
grey and palette) and handed to the tool the way timeline.captureClipFrame does it: the RPC
writes the PNG to the `path` it is given and answers with that path
(SpliceKitServerClipInfo.m, source "render")."""
import json
import math
import struct
import sys
import tempfile
import time
import unittest
import zlib
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_mcp_tool_annotations import load_server_module  # noqa: E402
from support.fake_bridge import FakeBridgeMixin  # noqa: E402
from support.payloads import rendered_clip_frame_response, three_clip_detailed_state  # noqa: E402


def _paeth(a, b, c):
    p = a + b - c
    pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
    if pa <= pb and pa <= pc:
        return a
    return b if pb <= pc else c


def encode_png(width, height, pixels, ctype=2, depth=8, filters=(0,), palette=None):
    """A PNG from `pixels`: a list of rows, each a list of per-pixel sample tuples (0-255 for
    8-bit, 0-65535 for 16-bit). Row y uses filters[y % len(filters)]."""
    bps = depth // 8
    rows = []
    for row in pixels:
        raw = bytearray()
        for px in row:
            for sample in px:
                raw += sample.to_bytes(bps, "big")
        rows.append(raw)
    bpp = len(pixels[0][0]) * bps
    out = bytearray()
    prev = bytearray(len(rows[0]))
    for y, raw in enumerate(rows):
        f = filters[y % len(filters)]
        line = bytearray(len(raw))
        for i, v in enumerate(raw):
            a = raw[i - bpp] if i >= bpp else 0
            b = prev[i]
            c = prev[i - bpp] if i >= bpp else 0
            pred = (0, a, b, (a + b) >> 1, _paeth(a, b, c))[f]
            line[i] = (v - pred) & 0xFF
        out.append(f)
        out += line
        prev = raw

    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, depth, ctype, 0, 0, 0))
    if palette:
        png += chunk(b"PLTE", bytes(palette))
    return png + chunk(b"IDAT", zlib.compress(bytes(out))) + chunk(b"IEND", b"")


def solid(width, height, rgb):
    return encode_png(width, height, [[tuple(rgb)] * width for _ in range(height)])


def skin_line_rgb(hue_degrees=123.0, chroma=0.15, luma=0.5):
    """An 8-bit RGB colour at `hue_degrees` on the vectorscope (YUV, BT.601)."""
    u = chroma * math.cos(math.radians(hue_degrees))
    v = chroma * math.sin(math.radians(hue_degrees))
    r = luma + v / 0.877
    b = luma + u / 0.492
    g = (luma - 0.299 * r - 0.114 * b) / 0.587
    return tuple(int(round(max(0.0, min(1.0, c)) * 255)) for c in (r, g, b))


class PngDecoderTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.module = load_server_module()

    def _pattern(self, w, h):
        return [[((x * 37 + y * 11) % 256, (x * 5 + y * 71) % 256, (x * y * 3) % 256) for x in range(w)]
                for y in range(h)]

    def test_every_filter_type_round_trips(self):
        w, h = 9, 10
        pix = self._pattern(w, h)
        png = encode_png(w, h, pix, filters=(0, 1, 2, 3, 4))
        dw, dh, rgb = self.module._png_decode(png)
        self.assertEqual((dw, dh), (w, h))
        self.assertEqual(bytes(rgb), bytes(v for row in pix for px in row for v in px))

    def test_rgba_16_bit_grey_and_palette(self):
        w, h = 5, 4
        pix = self._pattern(w, h)
        flat = bytes(v for row in pix for px in row for v in px)
        rgba = [[px + (200,) for px in row] for row in pix]
        self.assertEqual(bytes(self.module._png_decode(encode_png(w, h, rgba, ctype=6, filters=(4, 1)))[2]), flat)
        wide = [[tuple(v * 257 + 3 for v in px) for px in row] for row in pix]
        self.assertEqual(bytes(self.module._png_decode(encode_png(w, h, wide, depth=16, filters=(2, 3)))[2]), flat)
        wide_a = [[tuple(v * 257 for v in px) + (65535,) for px in row] for row in pix]
        self.assertEqual(bytes(self.module._png_decode(encode_png(w, h, wide_a, ctype=6, depth=16, filters=(4,)))[2]),
                         flat)
        grey = [[(x * 40,) for x in range(w)] for _ in range(h)]
        out = self.module._png_decode(encode_png(w, h, grey, ctype=0, filters=(1,)))[2]
        self.assertEqual(bytes(out[:6]), bytes([0, 0, 0, 40, 40, 40]))
        grey_a = [[(x * 40, 255) for x in range(w)] for _ in range(h)]
        self.assertEqual(bytes(self.module._png_decode(encode_png(w, h, grey_a, ctype=4))[2]), bytes(out))
        palette = [10, 20, 30, 200, 100, 50]
        indexed = [[(x % 2,) for x in range(w)] for _ in range(h)]
        out = self.module._png_decode(encode_png(w, h, indexed, ctype=3, palette=palette))[2]
        self.assertEqual(bytes(out[:6]), bytes(palette))

    def test_matches_the_servers_own_encoder(self):
        rgb = bytearray(v % 256 for v in range(3 * 4 * 3))
        self.assertEqual(self.module._png_decode(self.module._png_encode(4, 3, rgb)), (4, 3, rgb))

    def test_refuses_what_it_cannot_read(self):
        with self.assertRaises(ValueError):
            self.module._png_decode(b"\xff\xd8\xff\xe0 a JPEG")
        interlaced = bytearray(solid(2, 2, (1, 2, 3)))
        # IHDR's interlace byte is the last of its 13 data bytes (offset 8 + 8 + 12).
        interlaced[28] = 1
        with self.assertRaises(ValueError):
            self.module._png_decode(bytes(interlaced))


class FrameStatsTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.module = load_server_module()

    def stats(self, png):
        return self.module._frame_stats(*self.module._png_decode(png))

    def test_white_is_all_clipped(self):
        s = self.stats(solid(8, 8, (255, 255, 255)))
        self.assertEqual(s["luma"]["mean"], 1.0)
        self.assertEqual(s["luma"]["median"], 1.0)
        self.assertEqual(s["luma"]["clippedPercent"], 100.0)
        self.assertEqual(s["luma"]["crushedPercent"], 0.0)
        self.assertEqual(s["luma"]["histogram"], [0.0] * 9 + [100.0])
        self.assertTrue(s["flat"])
        self.assertEqual(s["saturationMean"], 0.0)

    def test_black_is_all_crushed_and_flat(self):
        s = self.stats(solid(8, 8, (0, 0, 0)))
        self.assertEqual(s["luma"]["crushedPercent"], 100.0)
        self.assertEqual(s["luma"]["histogram"], [100.0] + [0.0] * 9)
        reading = self.module._frame_reading(s)
        self.assertTrue(reading[0].startswith("very dark, 100.0% blacks crushed"), reading)
        self.assertIn("one flat colour (RGB 0,0,0)", reading[-1])

    def test_half_black_half_white(self):
        rows = [[(0, 0, 0)] * 4 + [(255, 255, 255)] * 4 for _ in range(6)]
        s = self.stats(encode_png(8, 6, rows, filters=(1, 4)))
        self.assertAlmostEqual(s["luma"]["mean"], 0.5, places=4)
        self.assertEqual(s["luma"]["clippedPercent"], 50.0)
        self.assertEqual(s["luma"]["crushedPercent"], 50.0)
        self.assertEqual(s["luma"]["histogram"][0], 50.0)
        self.assertEqual(s["luma"]["histogram"][9], 50.0)
        self.assertFalse(s["flat"])

    def test_rec709_luma_of_primaries(self):
        for rgb, luma in (((255, 0, 0), 0.2126), ((0, 255, 0), 0.7152), ((0, 0, 255), 0.0722)):
            s = self.stats(solid(4, 4, rgb))
            self.assertAlmostEqual(s["luma"]["mean"], luma, places=4)
            self.assertEqual(s["saturationMean"], 1.0)

    def test_grey_is_neutral(self):
        s = self.stats(solid(6, 6, (128, 128, 128)))
        self.assertAlmostEqual(s["luma"]["mean"], 128 / 255, places=4)
        self.assertEqual(s["luma"]["histogram"][5], 100.0)
        self.assertEqual(s["rgbBalance"], {"rMinusG": 0.0, "bMinusG": 0.0})
        self.assertEqual(s["averageRGB"]["r8"], 128)
        self.assertEqual(s["skinLine"]["saturatedPercent"], 0.0)
        reading = self.module._frame_reading(s)
        self.assertIn("balanced exposure", reading[0])
        self.assertIn("neutral colour balance", reading[0])
        self.assertIn("nearly colourless", reading[0])

    def test_blue_cast(self):
        s = self.stats(solid(4, 4, (100, 110, 140)))
        self.assertAlmostEqual(s["rgbBalance"]["bMinusG"], 30 / 255, places=4)
        self.assertAlmostEqual(s["rgbBalance"]["rMinusG"], -10 / 255, places=4)
        self.assertIn("strong cool (cyan-blue) cast", self.module._frame_reading(s)[0])
        s = self.stats(solid(4, 4, (120, 120, 130)))
        self.assertIn("slight blue cast", self.module._frame_reading(s)[0])
        s = self.stats(solid(4, 4, (140, 120, 100)))
        self.assertIn("warm (orange) cast", self.module._frame_reading(s)[0])

    def test_skin_tone_line(self):
        on_line = skin_line_rgb(123.0)
        s = self.stats(solid(6, 6, on_line))
        self.assertEqual(s["skinLine"]["saturatedPercent"], 100.0)
        self.assertEqual(s["skinLine"]["onLinePercentOfSaturated"], 100.0)
        self.assertLess(s["skinLine"]["dominantHueOffsetDegrees"], 2.0)
        self.assertIn("skin-tone line", " ".join(self.module._frame_reading(s)))

        # 15° off the line is outside the ±10° band; green is far from it.
        self.assertEqual(self.stats(solid(6, 6, skin_line_rgb(140.0)))["skinLine"]["onLinePercentOfSaturated"], 0.0)
        green = self.stats(solid(6, 6, (40, 200, 60)))["skinLine"]
        self.assertEqual(green["onLinePercentOfSaturated"], 0.0)
        self.assertGreater(green["dominantHueOffsetDegrees"], 90)

        # A quarter of the frame on the line, the rest grey (not coloured).
        rows = [[on_line if x < 2 else (128, 128, 128) for x in range(8)] for _ in range(4)]
        s = self.stats(encode_png(8, 4, rows))["skinLine"]
        self.assertEqual(s["saturatedPercent"], 25.0)
        self.assertEqual(s["onLinePercentOfSaturated"], 100.0)
        self.assertEqual(s["onLinePercentOfAll"], 25.0)

    def test_bright_and_clipped_reading(self):
        rows = [[(255, 255, 255)] * 10] + [[(200, 200, 215)] * 10 for _ in range(9)]
        s = self.stats(encode_png(10, 10, rows))
        reading = self.module._frame_reading(s)[0]
        self.assertTrue(reading.startswith("very bright") or reading.startswith("bright"), reading)
        self.assertIn("10.0% highlights clipped", reading)
        self.assertIn("blue cast", reading)

    def test_large_frame_is_sampled_on_a_grid(self):
        w, h = 1000, 600
        rows = [[(255, 255, 255) if x % 2 == 0 else (0, 0, 0) for x in range(w)] for _ in range(h)]
        rgb = bytearray(v for row in rows for px in row for v in px)
        s = self.module._frame_stats(w, h, rgb)
        self.assertEqual(s["sampleStep"], 2)
        self.assertLessEqual(s["samples"], 250_000)


class AnalyzeFrameToolTests(FakeBridgeMixin, unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.module = load_server_module()
        cls.tools = {tool["name"]: tool for tool in cls.module.mcp.tools}

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)

    def _renderer(self, png, **overrides):
        """timeline.captureClipFrame: writes the frame where asked (here into the test's
        temporary folder) and answers with the path, as the ObjC handler does."""
        def respond(method, params):
            if method == "timeline.getDetailedState":
                return three_clip_detailed_state(12.5)
            if method == "timeline.captureClipFrame":
                path = Path(self.tmp.name) / Path(params["path"]).name
                path.write_bytes(png)
                return rendered_clip_frame_response(params, path=str(path), **overrides)
            return {"error": f"unexpected {method}"}
        return respond

    def test_registered_read_only(self):
        self.assertIn("analyze_frame", self.tools)
        self.assertIn("analyze_frame", self.module.READ_ONLY_TOOLS)

    def test_by_handle_renders_and_reads_the_numbers(self):
        calls = self._install_bridge(self._renderer(solid(16, 9, (128, 128, 128))))
        out = self.module.analyze_frame("obj_b")
        self.assertEqual(len(calls), 1)
        method, params = calls[0]
        self.assertEqual(method, "timeline.captureClipFrame")
        self.assertEqual(params["handle"], "obj_b")
        self.assertEqual(params["source"], "render")
        self.assertTrue(params["path"].endswith(".png"))
        self.assertNotIn("frameTime", params)
        self.assertIn("Frame of 'Interview A' (obj_b) at 3.000s, drawn by Final Cut Pro's renderer", out)
        self.assertIn("Reading: balanced exposure, neutral colour balance, nearly colourless.", out)
        self.assertIn("Luma (Rec.709, 0-1): mean 0.502, median 0.502", out)
        self.assertIn("0.5-0.6 100.00%", out)
        self.assertIn("Average RGB (0-1): R 0.502  G 0.502  B 0.502  (8-bit 128, 128, 128)", out)
        self.assertIn("RGB balance: R-G +0.000, B-G +0.000", out)
        self.assertIn("Skin-tone line (123° in YUV, ±10°)", out)

    def test_by_time_finds_the_clip_on_the_primary_storyline(self):
        calls = self._install_bridge(self._renderer(solid(4, 4, (255, 255, 255))))
        out = self.module.analyze_frame(time_seconds=12.5, format="json")
        self.assertEqual([m for m, _ in calls], ["timeline.getDetailedState", "timeline.captureClipFrame"])
        params = calls[1][1]
        self.assertEqual(params["handle"], "obj_b")       # B plays 10-20 s
        self.assertEqual(params["frameTime"], 12.5)
        r = json.loads(out)
        self.assertEqual(r["luma"]["clippedPercent"], 100.0)
        self.assertEqual(r["timecode"], "00:00:12:12")
        self.assertIn("highlights clipped", r["reading"][0])

    def test_no_handle_or_time_uses_the_playhead(self):
        calls = self._install_bridge(self._renderer(solid(4, 4, (0, 0, 0))))
        out = self.module.analyze_frame()
        self.assertEqual(calls[1][1]["handle"], "obj_b")
        self.assertEqual(calls[1][1]["frameTime"], 12.5)
        self.assertIn("the frame at the playhead (12.500s)", out)
        self.assertIn("one flat colour", out)

    def test_render_failure_and_viewer_fallback(self):
        self._install_bridge(lambda m, p: {"status": "failed", "failure": "could not write the PNG", "handle": "obj_1"})
        self.assertEqual(self.module.analyze_frame("obj_1"),
                         "Error: no frame was rendered: could not write the PNG")
        self._install_bridge(self._renderer(solid(4, 4, (10, 10, 10)), source="viewer",
                                            renderFailed="the renderer gave no frame"))
        out = self.module.analyze_frame("obj_1")
        self.assertIn("screenshot of the Viewer", out)

    def test_bridge_error_and_unreadable_frame(self):
        self._install_bridge(lambda m, p: {"error": "No active timeline module"})
        self.assertEqual(self.module.analyze_frame("obj_1"), "Error: No active timeline module")
        self._install_bridge(self._renderer(b"\xff\xd8\xff not a png"))
        self.assertIn("could not be decoded", self.module.analyze_frame("obj_1"))

    def test_full_size_render_decodes_in_reasonable_time(self):
        # The renderer draws at most 960 pixels wide; Paeth rows are the slowest to undo.
        w, h = 960, 540
        rows = [[((x + y) % 256, (x * 3) % 256, (y * 5) % 256) for x in range(w)] for y in range(h)]
        png = encode_png(w, h, rows, filters=(4, 1, 2, 3))
        self._install_bridge(self._renderer(png))
        t0 = time.time()
        out = self.module.analyze_frame("obj_1")
        self.assertIn("Frame: 960x540", out)
        self.assertLess(time.time() - t0, 20.0)


if __name__ == "__main__":
    unittest.main()
