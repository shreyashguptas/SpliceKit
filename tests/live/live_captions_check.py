#!/usr/bin/env python3
"""
live_captions_check.py — native and title captions against a LIVE Final Cut Pro, every
change undone.

    python3 tests/live/live_captions_check.py [--project NAME]

Needs the throwaway project (default "QA Timeline") open: a primary storyline of at least
10 s. It refuses any other project name. The caption words are set by the check itself
(captions.setWords), so no transcription engine is needed for the main part.

Covers what went wrong before Final Cut Pro 13 support:
  - native captions pasted at wherever the playhead was, so they landed late, and past
    the project's end FCP lengthened the project with a gap clip;
  - the caption format was ignored and the role written so FCP read it as its default;
  - words past the project's end produced captions past it.
For each format (SRT, ITT, CEA608), with the playhead parked mid-project: the captions
start where their words start, FCP files them in that format, the word past the end is
left out, the project keeps its length, the playhead comes back, and one undo removes
them. Title captions (captions.generate) are checked for length and undo too. Last,
saved words that no longer fit the project are not restored when the panel reopens.
"""
import argparse
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from live_rpc import rpc  # noqa: E402

FAILS = []


def call(method, params=None, timeout=300):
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


def state():
    return call("timeline.getDetailedState", {"limit": 400})


def spine_summary(s):
    return (s.get("itemCount"), round(seconds(s.get("duration")) or 0, 3))


def captions_in(s):
    return sorted((c for c in s.get("connectedItems") or [] if "Caption" in c.get("class", "")),
                  key=lambda c: seconds(c.get("startTime")) or 0)


def caption_format(handle):
    r = call("system.callMethodWithArgs", {
        "target": "FFAnchoredCaption", "selector": "captionFormatForCaption:",
        "args": [{"type": "handle", "value": handle}], "classMethod": True})
    return r.get("result")


def playhead():
    return seconds(state().get("playheadTime"))


def seek(t):
    call("playback.seekToTime", {"seconds": t})


def undo_named(*names):
    r = call("timeline.action", {"action": "undo"})
    check(f"one undo ({'/'.join(names)})", r.get("actionName") in names, str(r))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--project", default="QA Timeline")
    args = ap.parse_args()

    opened = call("project.open", {"name": args.project})
    if opened.get("project") != args.project:
        print(f"Refusing: could not open '{args.project}' ({opened})")
        return 2
    base = state()
    base_spine = spine_summary(base)
    end = base_spine[1]
    if end < 10:
        print(f"Refusing: '{args.project}' must be at least 10 s long (it is {end} s)")
        return 2
    if captions_in(base):
        print("Refusing: the project already has native captions; remove them first")
        return 2
    print(f"Project {args.project}: {base_spine[0]} items, {end} s")

    # Words: three phrases inside the project, and one word past its end.
    words = [
        {"text": "Alpha", "startTime": 0.5, "duration": 0.4},
        {"text": "beta.", "startTime": 1.0, "duration": 0.4},
        {"text": "Gamma", "startTime": 4.0, "duration": 0.4},
        {"text": "delta.", "startTime": 4.5, "duration": 0.4},
        {"text": "Epsilon", "startTime": 8.0, "duration": 0.4},
        {"text": "zeta.", "startTime": 8.5, "duration": 0.4},
        {"text": "Late.", "startTime": end + 20.0, "duration": 0.4},
    ]
    # Words given by hand while a transcription runs are the newer request: when that
    # transcription lands it must not replace them (it did, mid-check, after a restart
    # left the saved words stale and captions.open started transcribing).
    log = Path.home() / "Library/Logs/SpliceKit/splicekit.log"
    log_size = log.stat().st_size if log.exists() else 0
    opened = call("captions.open", {"forceRetranscribe": True})
    r = call("captions.setWords", {"words": words})
    check("caption words set", "error" not in r, str(r))
    if opened.get("transcriptionStarted") and log.exists():
        dropped = False
        for _ in range(180):
            with open(log, "rb") as f:
                f.seek(log_size)
                tail = f.read().decode("utf-8", "replace")
            if "Dropping a transcription" in tail or "transcription replaced by words given by hand failed" in tail:
                dropped = True
                break
            time.sleep(1)
        check("a transcription that lands after words set by hand is dropped", dropped, "no log line in 180 s")
        st = call("captions.getState")
        first = ((st.get("segments") or [{}])[0].get("text") or "")
        check("the words set by hand are still there",
              st.get("wordCount") == len(words) and first.startswith("Alpha"),
              f"{st.get('wordCount')} words, first segment {first!r}")
    else:
        print("  (no transcription started: the superseded-transcription case was not exercised)")
    call("captions.setGrouping", {"mode": "sentence"})

    print("\nNative captions, playhead parked at 5 s:")
    for fmt in ("SRT", "ITT", "CEA608"):
        seek(5.0)
        r = call("nativeCaptions.generate", {"grouping": "sentence", "language": "en", "format": fmt})
        check(f"{fmt}: generated", r.get("status") == "ok", str(r))
        s = state()
        caps = captions_in(s)
        check(f"{fmt}: three captions (the word past the end left out)", len(caps) == 3,
              str([(c.get('name'), seconds(c.get('startTime'))) for c in caps]))
        if caps:
            first = seconds(caps[0].get("startTime")) or -1
            check(f"{fmt}: first caption starts where its word does (0.5 s)", abs(first - 0.5) < 0.05, f"{first}")
            check(f"{fmt}: no caption past the project's end",
                  all((seconds(c.get("endTime")) or 0) <= end + 0.01 for c in caps))
            formats = {caption_format(c["handle"]) for c in caps}
            check(f"{fmt}: Final Cut Pro files them as {fmt}", formats == {fmt}, str(formats))
        check(f"{fmt}: project keeps its length", spine_summary(s) == base_spine,
              f"{spine_summary(s)} vs {base_spine}")
        ph = playhead()
        check(f"{fmt}: playhead back at 5 s", ph is not None and abs(ph - 5.0) < 0.05, str(ph))
        undo_named("Paste", "Insert Captions")
        after = state()
        check(f"{fmt}: undo removes them", not captions_in(after) and spine_summary(after) == base_spine,
              f"{len(captions_in(after))} captions, {spine_summary(after)}")
        call("captions.cleanup", {"dryRun": False})

    print("\nTitle captions, playhead parked at 5 s:")

    def generate_titles():
        seek(5.0)
        r = call("captions.generate", {})
        if "error" in r:
            return r
        # It runs in the background and records its outcome on the panel (what
        # generate_captions waits for); undoing before it lands undoes the wrong step.
        for _ in range(300):
            st = call("captions.getState")
            if st.get("lastGenerateResult") is not None:
                return st["lastGenerateResult"]
            time.sleep(1)
        return {"error": "did not finish in 300 s"}

    def caption_storylines(s):
        return [c for c in s.get("connectedItems") or [] if c.get("name") == "SpliceKit Storyline"]

    r = generate_titles()
    check("titles: generated", r.get("status") == "ok", str(r)[:300])
    s = state()
    check("titles: project keeps its length", spine_summary(s) == base_spine, f"{spine_summary(s)}")
    titles = sorted((c for c in s.get("connectedItems") or []
                     if "Generator" in c.get("class", "") and "Gap" not in c.get("class", "")),
                    key=lambda c: seconds(c.get("startTime")) or 0)
    check("titles: two titles (the word past the end left out)", len(titles) >= 2 and
          all((seconds(c.get("startTime")) or 0) < end for c in titles), str(len(titles)))
    check("titles: first starts where its word does (0.5 s)",
          bool(titles) and abs((seconds(titles[0].get("startTime")) or -1) - 0.5) < 0.05,
          str([seconds(c.get("startTime")) for c in titles[:2]]))
    undo_named("Paste")
    after = state()
    check("titles: one undo removes them", spine_summary(after) == base_spine and not caption_storylines(after)
          and len(after.get("connectedItems") or []) == len(base.get("connectedItems") or []),
          f"{spine_summary(after)}, {len(after.get('connectedItems') or [])} connected")

    print("\nremove_captions on title captions:")
    r = generate_titles()
    check("titles: generated again", r.get("status") == "ok", str(r)[:200])
    r = call("nativeCaptions.remove", {"native": False, "dryRun": False})
    check("remove: reports the titles it removed", r.get("removedCount", 0) >= 2 and not r.get("notRemoved"), str(r)[:300])
    s = state()
    check("remove: no empty caption storyline left behind", not caption_storylines(s),
          str([(c.get('name'), c.get('class')) for c in caption_storylines(s)]))
    check("remove: only the project's own clips remain",
          len(s.get("connectedItems") or []) == len(base.get("connectedItems") or []),
          str(len(s.get("connectedItems") or [])))
    undo_named("Remove Captions")
    s = state()
    check("remove: undo brings the titles back", bool(caption_storylines(s)), "")
    undo_named("Paste")
    call("captions.cleanup", {"dryRun": False})

    print("\nSaved words that no longer fit the project:")
    # The word past the end is still in the saved state; reopening must not restore it.
    call("captions.close")
    r = call("captions.open")
    restored = "Restored" in str(r.get("message", ""))
    check("reopening does not restore words past the project's end", not restored, str(r))
    if r.get("transcriptionStarted"):
        for _ in range(120):
            st = call("captions.getState")
            if st.get("status") in ("ready", "error"):
                break
            time.sleep(1)

    final = state()
    check("project is back as it was", spine_summary(final) == base_spine and not captions_in(final),
          f"{spine_summary(final)}, {len(captions_in(final))} captions")
    print("\n" + ("ALL PASSED" if not FAILS else f"{len(FAILS)} FAILED: " + "; ".join(FAILS)))
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
