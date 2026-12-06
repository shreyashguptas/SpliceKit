#!/usr/bin/env python3
"""Generate test media whose right answers are known exactly, for the AI-editing tests.

    make_ai_edit_fixtures.py OUTPUT_DIR [--quick]

Writes into OUTPUT_DIR (created if missing):

  speech.wav, speech_truth.json
      48 kHz mono 16-bit. Every word is its own macOS `say` render, trimmed to the first and
      last sample above -45 dBFS, then joined with known gaps of digital silence, so each
      word's start and end is known to the sample. Includes a restart: "you can" (abandoned),
      a 0.35 s pause, then "as soon as you put a filament in".
  colors.mov, colors_truth.json
      1280x720, 30 fps, ProRes 422 Proxy, silent stereo PCM audio. Each second is one solid
      colour from PALETTE, with the frame number burned into a black box in the top-left
      corner (drawn by this script with a 5x7 bitmap font: the homebrew ffmpeg has no
      drawtext). read_frame_number() reads it back from a decoded frame.
  tone_-13dBFS.wav, tone_-23dBFS.wav, tone_-33dBFS.wav, tones_truth.json
      Stereo 1 kHz sine, 48 kHz 16-bit, peak at that level. By EBU Tech 3341 the -23 dBFS
      stereo sine reads -23.0 LUFS integrated (and the others -13 / -33).
  timecode_start.mov, timecode_start.fcpxml, timecode_start_ok.fcpxml
      A clip whose timecode track starts at 01:00:00:00. The first FCPXML references it with
      start="0s" (the clip silently dropped on import); the _ok one uses start="3600s".
  bad_uid.fcpxml
      colors.mov referenced with a fabricated asset uid (the import that fails with no reason
      when the library already holds colors.mov).
  ai_edit_test.fcpxml, ai_edit_test_truth.json
      Event and project "AI Edit Test", 1280x720p30: colors.mov on the primary storyline with
      a planted 2-frame flash clip and a 1 s gap after 13 s (4 s with --quick), speech.wav connected on
      lane -1 at 2 s (trimmed to end with the project), tone_-33dBFS.wav as a music bed on
      lane -2 for the length of colors.mov.
  manifest.json
      Every file written, and notes.

--quick makes shorter media (fewer words, 6 s of colour, 3 s tones) for unit tests.

Needs python3 (stdlib only), ffmpeg/ffprobe and macOS `say`. Never touches Final Cut Pro.
The helpers at the top (find_tool, decode_frames_rgb, read_frame_number, read_wav) are
importable so tests can check the media against the truth files.
"""
import argparse
import array
import json
import math
import os
import random
import shutil
import subprocess
import sys
import tempfile
import wave
import xml.etree.ElementTree as ET
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

SAMPLE_RATE = 48000
FPS = 30
WIDTH, HEIGHT = 1280, 720
TRIM_THRESHOLD_DBFS = -45.0
TRIM_THRESHOLD = 32768.0 * 10 ** (TRIM_THRESHOLD_DBFS / 20.0)  # ~184 in 16-bit samples
FABRICATED_UID = "DEADBEEFDEADBEEFDEADBEEFDEADBEEF"

# One colour per second of colors.mov. Kept inside video range so the YUV round trip
# through ProRes returns them within a few code values.
PALETTE = [
    ("red", (200, 40, 40)),
    ("green", (40, 180, 60)),
    ("blue", (40, 70, 200)),
    ("yellow", (220, 200, 50)),
    ("magenta", (200, 60, 200)),
    ("cyan", (50, 190, 200)),
    ("orange", (230, 130, 40)),
    ("purple", (120, 60, 180)),
    ("grey", (130, 130, 130)),
    ("near_white", (235, 235, 235)),
    ("dark_grey", (60, 60, 60)),
    ("brown", (150, 90, 50)),
    ("pink", (250, 170, 190)),
    ("sage", (100, 160, 90)),
    ("teal", (20, 110, 110)),
    ("olive", (180, 180, 60)),
    ("maroon", (110, 30, 40)),
    ("indigo", (60, 40, 120)),
    ("light_green", (160, 220, 140)),
    ("light_blue", (140, 170, 230)),
]

# Sentences for speech.wav. The "restart" sentence is spoken as a false start ("you can"),
# a fixed pause, then the full continuation.
SENTENCES = [
    {"words": "welcome to the test".split()},
    {"words": "today we print a small bracket".split()},
    {"words": "you can as soon as you put a filament in".split(), "restart_after": 2},
    {"words": "then the printer heats the nozzle".split()},
]
QUICK_SENTENCES = [0, 2]
RESTART_PAUSE = 0.35
SENTENCE_GAP = 0.6
LEAD_IN = 0.5
TAIL = 0.3

# 5x7 bitmap digits for the burned-in frame number.
DIGITS_5X7 = {
    "0": ["01110", "10001", "10011", "10101", "11001", "10001", "01110"],
    "1": ["00100", "01100", "00100", "00100", "00100", "00100", "01110"],
    "2": ["01110", "10001", "00001", "00010", "00100", "01000", "11111"],
    "3": ["11111", "00010", "00100", "00010", "00001", "10001", "01110"],
    "4": ["00010", "00110", "01010", "10010", "11111", "00010", "00010"],
    "5": ["11111", "10000", "11110", "00001", "00001", "10001", "01110"],
    "6": ["00110", "01000", "10000", "11110", "10001", "10001", "01110"],
    "7": ["11111", "00001", "00010", "00100", "01000", "01000", "01000"],
    "8": ["01110", "10001", "10001", "01110", "10001", "10001", "01110"],
    "9": ["01110", "10001", "10001", "01111", "00001", "00010", "01100"],
}
OVERLAY = {"x": 32, "y": 32, "pad": 16, "cell": 8, "digits": 4, "spacing": 16}
OVERLAY["digit_w"] = 5 * OVERLAY["cell"]
OVERLAY["digit_h"] = 7 * OVERLAY["cell"]
OVERLAY["w"] = 2 * OVERLAY["pad"] + OVERLAY["digits"] * OVERLAY["digit_w"] + (OVERLAY["digits"] - 1) * OVERLAY["spacing"]
OVERLAY["h"] = 2 * OVERLAY["pad"] + OVERLAY["digit_h"]


# --------------------------------------------------------------------------- helpers

def find_tool(name):
    """Path to ffmpeg / ffprobe / say, or None."""
    env = os.environ.get(name.upper())
    if env and os.access(env, os.X_OK):
        return env
    found = shutil.which(name)
    if found:
        return found
    for d in ("/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"):
        p = os.path.join(d, name)
        if os.access(p, os.X_OK):
            return p
    return None


def _run(cmd, **kw):
    r = subprocess.run(cmd, capture_output=True, **kw)
    if r.returncode != 0:
        err = r.stderr.decode("utf-8", "replace") if isinstance(r.stderr, bytes) else r.stderr
        raise RuntimeError(f"command failed ({r.returncode}): {' '.join(map(str, cmd))}\n{err[-2000:]}")
    return r


def ffmpeg_has_filter(ffmpeg, name):
    r = subprocess.run([ffmpeg, "-hide_banner", "-filters"], capture_output=True, text=True)
    return any(line.split()[1:2] == [name] for line in r.stdout.splitlines() if line.strip())


def read_wav(path):
    """(sample_rate, channels, array('h') of interleaved samples) for a 16-bit PCM WAV."""
    with wave.open(str(path), "rb") as w:
        if w.getsampwidth() != 2:
            raise ValueError(f"{path}: expected 16-bit samples")
        data = w.readframes(w.getnframes())
        rate, ch = w.getframerate(), w.getnchannels()
    a = array.array("h")
    a.frombytes(data)
    if sys.byteorder != "little":
        a.byteswap()
    return rate, ch, a


def write_wav(path, samples, rate, channels):
    a = array.array("h", samples) if not isinstance(samples, array.array) else samples
    if sys.byteorder != "little":
        a = array.array("h", a)
        a.byteswap()
    with wave.open(str(path), "wb") as w:
        w.setnchannels(channels)
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes(a.tobytes())


def decode_frames_rgb(path, frame_indices, ffmpeg=None, width=WIDTH, height=HEIGHT):
    """Decode exact frames (by index) to rgb24 bytes, one entry per requested index."""
    ffmpeg = ffmpeg or find_tool("ffmpeg")
    wanted = sorted(set(int(i) for i in frame_indices))
    expr = "+".join(f"eq(n\\,{i})" for i in wanted)
    vf = f"select='{expr}',scale=in_color_matrix=bt709:in_range=tv:out_range=pc,format=rgb24"
    r = _run([ffmpeg, "-v", "error", "-i", str(path), "-map", "0:v:0", "-vf", vf,
              "-fps_mode", "passthrough", "-f", "rawvideo", "-pix_fmt", "rgb24", "-"])
    size = width * height * 3
    if len(r.stdout) != size * len(wanted):
        raise RuntimeError(f"decoded {len(r.stdout)} bytes, expected {size * len(wanted)}")
    frames = {i: r.stdout[k * size:(k + 1) * size] for k, i in enumerate(wanted)}
    return [frames[int(i)] for i in frame_indices]


def pixel(rgb, x, y, width=WIDTH):
    o = (y * width + x) * 3
    return tuple(rgb[o:o + 3])


def read_frame_number(rgb, width=WIDTH):
    """Read the burned-in frame number from a decoded rgb24 frame of colors.mov."""
    o = OVERLAY
    out = ""
    for d in range(o["digits"]):
        x0 = o["x"] + o["pad"] + d * (o["digit_w"] + o["spacing"])
        y0 = o["y"] + o["pad"]
        bits = []
        for row in range(7):
            line = ""
            for col in range(5):
                r, g, b = pixel(rgb, x0 + col * o["cell"] + o["cell"] // 2, y0 + row * o["cell"] + o["cell"] // 2, width)
                line += "1" if (r + g + b) / 3 > 128 else "0"
            bits.append(line)
        best = min(DIGITS_5X7, key=lambda k: sum(a != b for ra, rb in zip(DIGITS_5X7[k], bits) for a, b in zip(ra, rb)))
        out += best
    return int(out)


def rt(frames):
    """Frame count at 30 fps as an FCPXML rational time."""
    return "0s" if frames == 0 else f"{frames * 100}/3000s"


def secs(frames):
    return round(frames / FPS, 6)


# --------------------------------------------------------------------------- speech

def _pick_voice(say):
    r = subprocess.run([say, "-v", "?"], capture_output=True, text=True)
    return "Samantha" if any(l.split()[:1] == ["Samantha"] for l in r.stdout.splitlines()) else None


def _render_word(say, ffmpeg, voice, word, tmpdir, idx):
    out = Path(tmpdir) / f"w{idx:03d}.wav"
    cmd = [say]
    if voice:
        cmd += ["-v", voice]
    cmd += ["-o", str(out), "--file-format=WAVE", "--data-format=LEI16@48000", word]
    _run(cmd)
    try:
        rate, ch, a = read_wav(out)
        if rate != SAMPLE_RATE or ch != 1:
            raise ValueError("not 48 kHz mono")
    except Exception:
        r = _run([ffmpeg, "-v", "error", "-i", str(out), "-f", "s16le", "-ac", "1", "-ar", str(SAMPLE_RATE), "-"])
        a = array.array("h")
        a.frombytes(r.stdout)
        if sys.byteorder != "little":
            a.byteswap()
    above = [i for i, s in enumerate(a) if abs(s) > TRIM_THRESHOLD]
    if not above:
        raise RuntimeError(f"`say` rendered silence for {word!r}")
    return a[above[0]:above[-1] + 1]


def make_speech(out_dir, quick, say, ffmpeg):
    voice = _pick_voice(say)
    sentence_ids = QUICK_SENTENCES if quick else list(range(len(SENTENCES)))
    rng = random.Random(20261206)
    plan = []  # (sentence_id, word, gap_after_seconds)
    restart = None
    for n, sid in enumerate(sentence_ids):
        s = SENTENCES[sid]
        words = s["words"]
        for k, word in enumerate(words):
            if k == len(words) - 1:
                gap = SENTENCE_GAP if n < len(sentence_ids) - 1 else TAIL
            elif s.get("restart_after") == k + 1:
                gap = RESTART_PAUSE
            else:
                gap = round(rng.uniform(0.08, 0.4), 3)
            plan.append((sid, word, gap))

    with tempfile.TemporaryDirectory() as tmp, ThreadPoolExecutor(max_workers=8) as pool:
        futs = [pool.submit(_render_word, say, ffmpeg, voice, w, tmp, i) for i, (_, w, _) in enumerate(plan)]
        renders = [f.result() for f in futs]

    samples = array.array("h", [0]) * round(LEAD_IN * SAMPLE_RATE)
    words_truth = []
    gaps_truth = []
    for i, ((sid, word, gap), clip) in enumerate(zip(plan, renders)):
        start = len(samples)
        samples.extend(clip)
        end = len(samples)
        words_truth.append({
            "index": i, "text": word, "sentence": sid,
            "start": round(start / SAMPLE_RATE, 6), "end": round(end / SAMPLE_RATE, 6),
            "start_sample": start, "end_sample": end,
        })
        gap_samples = round(gap * SAMPLE_RATE)
        samples.extend(array.array("h", [0]) * gap_samples)
        if i < len(plan) - 1:
            gaps_truth.append({"after_word": i, "start_sample": end, "end_sample": end + gap_samples,
                               "seconds": round(gap_samples / SAMPLE_RATE, 6)})
    write_wav(Path(out_dir) / "speech.wav", samples, SAMPLE_RATE, 1)

    # The restart: the false start, then the words that repeat the idea.
    first = next(w["index"] for w in words_truth if w["sentence"] == 2)
    rs = SENTENCES[2]
    n_false = rs["restart_after"]
    false_idx = list(range(first, first + n_false))
    cont_idx = list(range(first + n_false, first + len(rs["words"])))
    restart = {
        "sentence": 2,
        "false_start_word_indices": false_idx,
        "false_start_text": " ".join(rs["words"][:n_false]),
        "pause_seconds": RESTART_PAUSE,
        "continuation_word_indices": cont_idx,
        "continuation_text": " ".join(rs["words"][n_false:]),
        "spoken_as": "you can... as soon as you put a filament in",
    }
    truth = {
        "file": "speech.wav",
        "sample_rate": SAMPLE_RATE, "channels": 1, "bits": 16,
        "duration": round(len(samples) / SAMPLE_RATE, 6), "total_samples": len(samples),
        "voice": voice or "default",
        "trim_threshold_dbfs": TRIM_THRESHOLD_DBFS,
        "note": ("Each word is a separate `say` render trimmed to its first/last sample above "
                 "-45 dBFS; start/end are those sample positions (end exclusive). Gaps are "
                 "digital silence (all-zero samples)."),
        "text": " ".join(w["text"] for w in words_truth),
        "words": words_truth,
        "gaps": gaps_truth,
        "restart": restart,
    }
    (Path(out_dir) / "speech_truth.json").write_text(json.dumps(truth, indent=2))
    return truth


# --------------------------------------------------------------------------- colours

def _overlay_rows(number):
    """Rows (bytes, width OVERLAY['w']) of the black box with the white frame number."""
    o = OVERLAY
    text = f"{number:0{o['digits']}d}"
    black, white = b"\x00\x00\x00", b"\xff\xff\xff"
    rows = []
    for y in range(o["h"]):
        row = bytearray(black * o["w"])
        gy = y - o["pad"]
        if 0 <= gy < o["digit_h"]:
            r = gy // o["cell"]
            for d, ch in enumerate(text):
                bits = DIGITS_5X7[ch][r]
                x0 = o["pad"] + d * (o["digit_w"] + o["spacing"])
                for c, bit in enumerate(bits):
                    if bit == "1":
                        xs = x0 + c * o["cell"]
                        row[xs * 3:(xs + o["cell"]) * 3] = white * o["cell"]
        rows.append(bytes(row))
    return rows


def _encode_args(ffmpeg):
    """ProRes 422 Proxy when available, else H.264."""
    r = subprocess.run([ffmpeg, "-hide_banner", "-encoders"], capture_output=True, text=True)
    if " prores_ks " in r.stdout:
        return ["-c:v", "prores_ks", "-profile:v", "0", "-pix_fmt", "yuv422p10le", "-vendor", "apl0"], "ProRes 422 Proxy"
    return ["-c:v", "libx264", "-crf", "12", "-pix_fmt", "yuv420p"], "H.264"


COLOR_TAGS = ["-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709", "-color_range", "tv"]
# Tag the frames themselves too: without it the mov colr atom says primaries/trc unknown.
TAG_709 = "setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=tv"


def make_colors(out_dir, seconds, ffmpeg):
    vcodec, codec_name = _encode_args(ffmpeg)
    path = Path(out_dir) / "colors.mov"
    cmd = [ffmpeg, "-v", "error", "-y",
           "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", f"{WIDTH}x{HEIGHT}", "-framerate", str(FPS), "-i", "-",
           "-f", "lavfi", "-i", f"anullsrc=r={SAMPLE_RATE}:cl=stereo",
           "-map", "0:v", "-map", "1:a", "-t", str(seconds),
           "-vf", f"scale=out_color_matrix=bt709:out_range=tv:in_range=pc,{TAG_709}"] + vcodec + COLOR_TAGS + [
           "-c:a", "pcm_s16le", "-ar", str(SAMPLE_RATE), "-ac", "2", str(path)]
    proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stderr=subprocess.PIPE)
    o = OVERLAY
    try:
        for sec in range(seconds):
            rgb = PALETTE[sec % len(PALETTE)][1]
            base = bytearray(bytes(rgb) * (WIDTH * HEIGHT))
            for f in range(FPS):
                n = sec * FPS + f
                frame = bytearray(base)
                for y, row in enumerate(_overlay_rows(n)):
                    off = ((o["y"] + y) * WIDTH + o["x"]) * 3
                    frame[off:off + len(row)] = row
                proc.stdin.write(frame)
        proc.stdin.close()
    except BrokenPipeError:
        pass
    err = proc.stderr.read().decode("utf-8", "replace")
    if proc.wait() != 0:
        raise RuntimeError(f"ffmpeg failed making colors.mov:\n{err[-2000:]}")

    drawtext = ffmpeg_has_filter(ffmpeg, "drawtext")
    truth = {
        "file": "colors.mov",
        "width": WIDTH, "height": HEIGHT, "fps": FPS, "duration": seconds, "frames": seconds * FPS,
        "video_codec": codec_name, "color": "Rec. 709, video range",
        "audio": {"channels": 2, "sample_rate": SAMPLE_RATE, "content": "digital silence"},
        "seconds": [
            {"second": s, "name": PALETTE[s % len(PALETTE)][0], "rgb": list(PALETTE[s % len(PALETTE)][1]),
             "hex": "#%02X%02X%02X" % PALETTE[s % len(PALETTE)][1],
             "first_frame": s * FPS, "last_frame": s * FPS + FPS - 1}
            for s in range(seconds)
        ],
        "frame_number_overlay": {
            "burned_in": True,
            "method": "5x7 bitmap font drawn by make_ai_edit_fixtures.py (white on a black box); "
                      "read it back with make_ai_edit_fixtures.read_frame_number()",
            "ffmpeg_drawtext_available": drawtext,
            "note": None if drawtext else "ffmpeg drawtext is not in this ffmpeg build, so the number is drawn by the script instead",
            "box": {"x": o["x"], "y": o["y"], "w": o["w"], "h": o["h"]},
            "digits": o["digits"], "content": "zero-based frame index",
        },
        "sample_point": {"x": WIDTH // 2, "y": HEIGHT // 2, "note": "solid colour everywhere outside the box"},
    }
    (Path(out_dir) / "colors_truth.json").write_text(json.dumps(truth, indent=2))
    return truth


# --------------------------------------------------------------------------- tones

TONE_LEVELS = (-23, -33, -13)


def make_tones(out_dir, seconds):
    period = SAMPLE_RATE // 1000  # 48 samples: 1 kHz exactly
    tones = []
    for level in TONE_LEVELS:
        amp = 32768.0 * 10 ** (level / 20.0)
        one = [int(round(amp * math.sin(2 * math.pi * i / period))) for i in range(period)]
        stereo = array.array("h")
        for s in one:
            stereo.extend((s, s))
        data = stereo * (seconds * 1000)
        name = f"tone_{level}dBFS.wav"
        write_wav(Path(out_dir) / name, data, SAMPLE_RATE, 2)
        peak = max(abs(s) for s in one)
        tones.append({
            "file": name, "peak_dbfs": level, "peak_sample": peak,
            "measured_peak_dbfs": round(20 * math.log10(peak / 32768.0), 3),
            "expected_lufs_integrated": float(level),
            "frequency_hz": 1000, "channels": 2, "sample_rate": SAMPLE_RATE, "duration": seconds,
        })
    truth = {
        "note": ("1 kHz sine, identical in both channels. EBU Tech 3341 test case: a stereo 1 kHz "
                 "sine with -23 dBFS peak in each channel reads -23.0 LUFS integrated; the "
                 "others follow by their level offset."),
        "tones": tones,
    }
    (Path(out_dir) / "tones_truth.json").write_text(json.dumps(truth, indent=2))
    return truth


# --------------------------------------------------------------------------- timecode clip

def make_timecode_clip(out_dir, seconds, ffmpeg):
    vcodec, _ = _encode_args(ffmpeg)
    path = Path(out_dir) / "timecode_start.mov"
    _run([ffmpeg, "-v", "error", "-y",
          "-f", "lavfi", "-i", f"color=c=0x3366AA:s={WIDTH}x{HEIGHT}:r={FPS}:d={seconds}",
          "-f", "lavfi", "-i", f"anullsrc=r={SAMPLE_RATE}:cl=stereo",
          "-map", "0:v", "-map", "1:a", "-t", str(seconds),
          "-vf", f"scale=out_color_matrix=bt709:out_range=tv,{TAG_709}"] + vcodec + COLOR_TAGS + [
          "-c:a", "pcm_s16le", "-timecode", "01:00:00:00", str(path)])
    return path


# --------------------------------------------------------------------------- FCPXML

def _fcpxml_root():
    return ET.Element("fcpxml", version="1.11")


def _format(resources):
    return ET.SubElement(resources, "format", id="r1", name="FFVideoFormat720p30", frameDuration="100/3000s",
                         width=str(WIDTH), height=str(HEIGHT), colorSpace="1-1-1 (Rec. 709)")


def _video_asset(resources, rid, name, path, frames, start="0s", uid=None):
    attrs = {"id": rid, "name": name}
    if uid:
        attrs["uid"] = uid
    attrs.update({"start": start, "duration": rt(frames), "hasVideo": "1", "format": "r1", "hasAudio": "1",
                  "videoSources": "1", "audioSources": "1", "audioChannels": "2", "audioRate": str(SAMPLE_RATE)})
    a = ET.SubElement(resources, "asset", attrs)
    ET.SubElement(a, "media-rep", kind="original-media", src=Path(path).resolve().as_uri())
    return a


def _audio_asset(resources, rid, name, path, samples, channels):
    a = ET.SubElement(resources, "asset", {
        "id": rid, "name": name, "start": "0s", "duration": f"{samples}/{SAMPLE_RATE}s", "hasAudio": "1",
        "audioSources": "1", "audioChannels": str(channels), "audioRate": str(SAMPLE_RATE)})
    ET.SubElement(a, "media-rep", kind="original-media", src=Path(path).resolve().as_uri())
    return a


def _project(root, project_name, total_frames, event_name="AI Edit Test"):
    event = ET.SubElement(root, "event", name=event_name)
    project = ET.SubElement(event, "project", name=project_name)
    seq = ET.SubElement(project, "sequence", format="r1", duration=rt(total_frames), tcStart="0s", tcFormat="NDF",
                        audioLayout="stereo", audioRate="48k")
    return ET.SubElement(seq, "spine")


def _write_fcpxml(root, path):
    ET.indent(root, space="    ")
    body = ET.tostring(root, encoding="unicode")
    Path(path).write_text('<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE fcpxml>\n\n' + body + "\n")


def make_timecode_fcpxml(out_dir, tc_path, seconds):
    frames = seconds * FPS
    out = {}
    for fname, start, project in (("timecode_start.fcpxml", "0s", "Timecode Start (wrong start)"),
                                  ("timecode_start_ok.fcpxml", "3600s", "Timecode Start")):
        root = _fcpxml_root()
        res = ET.SubElement(root, "resources")
        _format(res)
        _video_asset(res, "r2", "timecode_start", tc_path, frames, start=start)
        spine = _project(root, project, frames)
        ET.SubElement(spine, "asset-clip", ref="r2", offset="0s", name="timecode_start", start=start,
                      duration=rt(frames), tcFormat="NDF", audioRole="dialogue")
        _write_fcpxml(root, Path(out_dir) / fname)
        out[fname] = {"project": project, "asset_start": start}
    return out


def make_bad_uid_fcpxml(out_dir, colors_path, seconds):
    frames = seconds * FPS
    root = _fcpxml_root()
    res = ET.SubElement(root, "resources")
    _format(res)
    _video_asset(res, "r2", "colors", colors_path, frames, uid=FABRICATED_UID)
    spine = _project(root, "Bad UID", frames)
    ET.SubElement(spine, "asset-clip", ref="r2", offset="0s", name="colors", start="0s", duration=rt(frames),
                  tcFormat="NDF", audioRole="dialogue")
    _write_fcpxml(root, Path(out_dir) / "bad_uid.fcpxml")
    return {"project": "Bad UID", "fabricated_uid": FABRICATED_UID}


def make_ai_edit_test(out_dir, colors_truth, speech_truth, tones_truth, quick):
    out_dir = Path(out_dir)
    total_src = colors_truth["frames"]
    cut = (4 if quick else 13) * FPS          # spine split point, in colors.mov frames
    flash_src = 1 * FPS                       # flash comes from second 1 of colors.mov
    flash_len = 2
    gap_len = 1 * FPS
    speech_offset = 2 * FPS
    speech_samples = speech_truth["total_samples"]
    speech_frames = speech_samples * FPS // SAMPLE_RATE
    tone = next(t for t in tones_truth["tones"] if t["peak_dbfs"] == -33)
    tone_samples = tone["duration"] * SAMPLE_RATE
    music_frames = min(total_src, tone["duration"] * FPS)

    root = _fcpxml_root()
    res = ET.SubElement(root, "resources")
    _format(res)
    _video_asset(res, "r2", "colors", out_dir / "colors.mov", total_src)
    _audio_asset(res, "r3", "speech", out_dir / "speech.wav", speech_samples, 1)
    _audio_asset(res, "r4", "tone_-33dBFS", out_dir / tone["file"], tone_samples, 2)

    a_frames = cut
    b_frames = total_src - cut
    t_flash = cut
    t_gap = t_flash + flash_len
    t_b = t_gap + gap_len
    total = t_b + b_frames
    # The speech clip ends with the primary storyline at the latest, so nothing hangs past
    # the project's end; speech_words_on_timeline lists the words that are fully inside it.
    speech_frames = min(speech_frames, total - speech_offset)
    spine = _project(root, "AI Edit Test", total)

    clip_a = ET.SubElement(spine, "asset-clip", ref="r2", offset="0s", name="colors A", start="0s",
                           duration=rt(a_frames), tcFormat="NDF", audioRole="dialogue")
    # Connected clips: children of clip A; their offset is in clip A's own time (start 0s = timeline 0).
    ET.SubElement(clip_a, "asset-clip", ref="r3", lane="-1", offset=rt(speech_offset), name="speech", start="0s",
                  duration=rt(speech_frames), audioRole="dialogue")
    ET.SubElement(clip_a, "asset-clip", ref="r4", lane="-2", offset="0s", name="music bed", start="0s",
                  duration=rt(music_frames), audioRole="music")
    ET.SubElement(spine, "asset-clip", ref="r2", offset=rt(t_flash), name="flash", start=rt(flash_src),
                  duration=rt(flash_len), tcFormat="NDF", audioRole="dialogue")
    ET.SubElement(spine, "gap", name="Gap", offset=rt(t_gap), start="3600s", duration=rt(gap_len))
    ET.SubElement(spine, "asset-clip", ref="r2", offset=rt(t_b), name="colors B", start=rt(cut),
                  duration=rt(b_frames), tcFormat="NDF", audioRole="dialogue")
    _write_fcpxml(root, out_dir / "ai_edit_test.fcpxml")

    def clip(name, file, lane, t0, n, s0, role, **extra):
        d = {"name": name, "file": file, "lane": lane, "role": role,
             "timeline_start": secs(t0), "timeline_end": secs(t0 + n),
             "timeline_start_frame": t0, "timeline_end_frame": t0 + n, "duration_frames": n,
             "source_start": secs(s0), "source_end": secs(s0 + n)}
        d.update(extra)
        return d

    flash_rgb = colors_truth["seconds"][flash_src // FPS]["rgb"]
    words_on_timeline = [
        {"index": w["index"], "text": w["text"],
         "start": round(speech_offset / FPS + w["start"], 6), "end": round(speech_offset / FPS + w["end"], 6)}
        for w in speech_truth["words"] if w["end"] <= speech_frames / FPS
    ]
    truth = {
        "file": "ai_edit_test.fcpxml",
        "event": "AI Edit Test", "project": "AI Edit Test",
        "fps": FPS, "width": WIDTH, "height": HEIGHT,
        "duration": secs(total), "duration_frames": total,
        "note": ("Times in seconds on the project timeline; end exclusive. *_frame fields are frame "
                 "indices at 30 fps. Source times are inside the clip's media file."),
        "clips": [
            clip("colors A", "colors.mov", 0, 0, a_frames, 0, "video"),
            clip("flash", "colors.mov", 0, t_flash, flash_len, flash_src, "video", rgb=flash_rgb),
            clip("colors B", "colors.mov", 0, t_b, b_frames, cut, "video"),
            clip("speech", "speech.wav", -1, speech_offset, speech_frames, 0, "dialogue",
                 anchored_to="colors A"),
            clip("music bed", tone["file"], -2, 0, music_frames, 0, "music", anchored_to="colors A",
                 expected_lufs_integrated=tone["expected_lufs_integrated"]),
        ],
        "flash_frame": {
            "timeline_start": secs(t_flash), "timeline_end": secs(t_flash + flash_len),
            "timeline_start_frame": t_flash, "frames": flash_len,
            "source_file": "colors.mov", "source_start": secs(flash_src), "rgb": flash_rgb,
            "neighbour_rgb_before": colors_truth["seconds"][(cut - 1) // FPS]["rgb"],
            "neighbour_rgb_after": "gap (black)",
        },
        "gap": {"timeline_start": secs(t_gap), "timeline_end": secs(t_gap + gap_len),
                "timeline_start_frame": t_gap, "frames": gap_len},
        "speech_words_on_timeline": words_on_timeline,
        "speech_words_cut_off": len(speech_truth["words"]) - len(words_on_timeline),
    }
    (out_dir / "ai_edit_test_truth.json").write_text(json.dumps(truth, indent=2))
    return truth


# --------------------------------------------------------------------------- main

def generate(out_dir, quick=False):
    ffmpeg, say = find_tool("ffmpeg"), find_tool("say")
    missing = [n for n, p in (("ffmpeg", ffmpeg), ("say", say)) if not p]
    if missing:
        raise RuntimeError("missing tools: " + ", ".join(missing))
    out_dir = Path(out_dir).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    color_secs = 6 if quick else 20
    tone_secs = 3 if quick else 20
    tc_secs = 2 if quick else 5

    speech = make_speech(out_dir, quick, say, ffmpeg)
    colors = make_colors(out_dir, color_secs, ffmpeg)
    tones = make_tones(out_dir, tone_secs)
    tc_path = make_timecode_clip(out_dir, tc_secs, ffmpeg)
    tc_info = make_timecode_fcpxml(out_dir, tc_path, tc_secs)
    bad = make_bad_uid_fcpxml(out_dir, out_dir / "colors.mov", color_secs)
    make_ai_edit_test(out_dir, colors, speech, tones, quick)

    manifest = {
        "generator": "tests/fixtures/make_ai_edit_fixtures.py",
        "quick": quick,
        "output_dir": str(out_dir),
        "files": sorted(p.name for p in out_dir.iterdir() if p.is_file() and p.name != "manifest.json") + ["manifest.json"],
        "speech_voice": speech["voice"],
        "colors_frame_number": colors["frame_number_overlay"],
        "timecode_start": {
            "file": "timecode_start.mov", "timecode": "01:00:00:00", "duration": tc_secs,
            "fcpxml": tc_info,
            "expect": "timecode_start.fcpxml (asset start 0s) is the clip silently dropped on import; "
                      "timecode_start_ok.fcpxml (start 3600s) imports it",
        },
        "bad_uid": dict(bad, file="bad_uid.fcpxml",
                        expect="the import fails with no reason when the library already holds colors.mov"),
    }
    (out_dir / "manifest.json").write_text(json.dumps(manifest, indent=2))
    return manifest


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("output_dir")
    ap.add_argument("--quick", action="store_true", help="shorter media for unit tests")
    args = ap.parse_args(argv)
    try:
        m = generate(args.output_dir, quick=args.quick)
    except RuntimeError as e:
        print(f"error: {e}", file=sys.stderr)
        return 1
    print(f"wrote {len(m['files'])} files to {m['output_dir']}")
    if not m["colors_frame_number"]["ffmpeg_drawtext_available"]:
        print("note: ffmpeg has no drawtext; the frame number is drawn by this script instead")
    return 0


if __name__ == "__main__":
    sys.exit(main())
