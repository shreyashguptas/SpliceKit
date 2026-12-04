#!/usr/bin/env python3
"""
live_capture_check.py — capture_clip_frame against a LIVE Final Cut Pro, every change undone.

    python3 tests/live/live_capture_check.py [--project NAME]

Needs the throwaway project (default "QA Timeline") open: a primary storyline of at least
10 s with a connected B-roll clip whose picture differs from the storyline's. It refuses
any other project name.

Covers what went wrong before: with Final Cut Pro's window on another desktop Space the
Viewer does not redraw, so capture_clip_frame's Viewer screenshot showed the frame from
before its seek (a title just added was missing) and still said the Viewer had changed.
The default now has Final Cut Pro's renderer draw the frame. Checked here:
  - a title added over the storyline shows in the rendered frame, and not before it starts;
  - the rendered frame is the right one at a cut (one frame before a B-roll clip starts
    differs from its first frame), and the same time renders the same picture twice;
  - the playhead does not move;
  - source "viewer" still answers (a Viewer screenshot), and a bad source is refused;
  - a downloaded MotionVFX title (when one is installed) renders too.
"""
import argparse
import base64
import os
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from live_rpc import rpc  # noqa: E402

FAILS = []


def call(method, params=None, timeout=120):
    r = rpc(method, params or {}, timeout=timeout)
    if "error" in r:
        return {"error": r["error"].get("message", r["error"])}
    return r.get("result", {})


def check(label, ok, detail=""):
    print(f"  [{'PASS' if ok else 'FAIL'}] {label}" + (f"  ({detail})" if detail and not ok else ""))
    if not ok:
        FAILS.append(label)


def seconds(t):
    return (t or {}).get("seconds")


def frame_image(r):
    """The answer's JPEG as 96x54 grey levels (macOS sips does the decoding)."""
    data = (r.get("frame") or {}).get("base64")
    if not data:
        return None
    with tempfile.TemporaryDirectory() as tmp:
        src, bmp = os.path.join(tmp, "f.jpg"), os.path.join(tmp, "f.bmp")
        Path(src).write_bytes(base64.b64decode(data))
        subprocess.run(["sips", "-s", "format", "bmp", "-z", "54", "96", src, "--out", bmp],
                       check=True, capture_output=True)
        raw = Path(bmp).read_bytes()
    offset, = struct.unpack_from("<I", raw, 10)
    width, height = struct.unpack_from("<ii", raw, 18)
    bpp, = struct.unpack_from("<H", raw, 28)
    step = bpp // 8
    row = (width * step + 3) & ~3
    grey = []
    for y in range(abs(height)):
        base = offset + y * row
        for x in range(width):
            b, g, r_ = raw[base + x * step: base + x * step + 3]
            grey.append((r_ * 299 + g * 587 + b * 114) // 1000)
    return grey


def difference(a, b):
    """Mean grey-level difference, 0-255; -1 when one is missing."""
    if not a or not b or len(a) != len(b):
        return -1
    return sum(abs(x - y) for x, y in zip(a, b)) / len(a)


def render(handle, t, **extra):
    return call("timeline.captureClipFrame", dict({"handle": handle, "frameTime": t}, **extra), timeout=60)


def playhead():
    return seconds(call("timeline.getDetailedState", {"limit": 5}).get("playheadTime"))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--project", default="QA Timeline")
    args = ap.parse_args()

    opened = call("project.open", {"name": args.project})
    if opened.get("project") != args.project:
        print(f"Refusing: could not open '{args.project}' ({opened})")
        return 2
    state = call("timeline.getDetailedState", {"limit": 50})
    spine = state.get("items") or []
    broll = [c for c in state.get("connectedItems") or [] if "Generator" not in c.get("class", "")]
    end = seconds(state.get("duration")) or 0
    if end < 10 or not spine or not broll:
        print(f"Refusing: '{args.project}' needs a 10 s storyline and a connected B-roll clip")
        return 2
    first = spine[0]["handle"]
    b = broll[0]
    b_start = seconds(b.get("startTime"))
    fps = state.get("frameRate") or 30.0
    print(f"Project {args.project}: {len(spine)} spine items, {end} s; B-roll '{b.get('name')}' from {b_start} s")

    call("playback.seekToTime", {"seconds": 0.5})
    before_ph = playhead()

    print("\nRendered frames (source render, the default):")
    r = render(first, b_start + 0.5)
    check("answers with a rendered frame", r.get("status") == "ok" and r.get("source") == "render", str(r)[:300])
    check("the playhead did not move", abs((playhead() or -1) - before_ph) < 0.02, f"{playhead()} vs {before_ph}")
    check("frame is not one flat colour", not r.get("flat"), str(r.get("warning")))
    w = (r.get("frame") or {}).get("width") or 0
    check("frame is at most 960 wide and not tiny", 320 <= w <= 960, str(w))

    one_before = frame_image(render(first, b_start - 1.0 / fps))
    at_start = frame_image(render(b["handle"], b_start))
    d_cut = difference(one_before, at_start)
    check("one frame before the B-roll differs from its first frame (frame-accurate)", d_cut > 10, f"{d_cut:.1f}")
    again = frame_image(render(b["handle"], b_start))
    check("the same time renders the same picture", 0 <= difference(at_start, again) < 1.0,
          f"{difference(at_start, again):.2f}")

    print("\nA title added over the storyline:")
    t0 = min(end - 4, 9.5)
    added = call("titles.add", {"name": "Basic Title", "atSeconds": t0, "durationSeconds": 3,
                                "text": "CAPTURE CHECK", "size": 120}, timeout=60)
    title = added.get("handle")
    check("title added", bool(title), str(added)[:200])
    if title:
        under = frame_image(render(first if t0 < seconds(spine[0].get("endTime")) else spine[-1]["handle"],
                                   t0 - 0.5))
        with_title = render(title, t0 + 1.5)
        check("title frame rendered", with_title.get("status") == "ok", str(with_title)[:200])
        d_title = difference(under, frame_image(with_title))
        check("the title shows in the rendered frame", d_title > 2, f"{d_title:.2f}")
        u = call("timeline.action", {"action": "undo"})
        check("one undo removes the title", u.get("actionName") == "Add Title", str(u))

    print("\nOther sources:")
    v = render(first, 1.0, source="viewer")
    check("source viewer answers with a Viewer screenshot", v.get("status") == "ok" and v.get("source") == "viewer",
          str(v)[:300])
    ph = playhead()
    check("source viewer puts the playhead back", ph is not None and abs(ph - before_ph) < 0.05, str(ph))
    bad = call("timeline.captureClipFrame", {"handle": first, "source": "screen"})
    check("a bad source is refused", "source must be" in str(bad.get("error", "")), str(bad))

    mvfx = [i for i in (call("titles.list", {"kind": "title", "filter": "In Motion"}).get("items") or [])
            if not i.get("downloadRequired")]
    if mvfx:
        print(f"\nA downloaded MotionVFX title ({mvfx[0]['name']}):")
        added = call("titles.add", {"effectID": mvfx[0]["effectID"], "atSeconds": t0, "durationSeconds": 4,
                                    "text": "MOTIONVFX"}, timeout=60)
        h = added.get("handle")
        check("MotionVFX title added", bool(h), str(added)[:200])
        if h:
            r = render(h, t0 + 2.0)
            d = difference(frame_image(render(first, t0 - 0.5)), frame_image(r))
            check("the MotionVFX title renders", r.get("status") == "ok" and d > 5, f"{d:.1f}")
            u = call("timeline.action", {"action": "undo"})
            check("one undo removes it", u.get("actionName") == "Add Title", str(u))
    else:
        print("\n(no downloaded MotionVFX title: skipped)")

    final = call("timeline.getDetailedState", {"limit": 50})
    check("project is back as it was",
          len(final.get("connectedItems") or []) == len(state.get("connectedItems") or [])
          and seconds(final.get("duration")) == end, "")
    print("\n" + ("ALL PASSED" if not FAILS else f"{len(FAILS)} FAILED: " + "; ".join(FAILS)))
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
