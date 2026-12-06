#!/usr/bin/env python3
"""Generate Sources/Bridge/SpliceKitBridgeParams.m: the parameters each bridge RPC reads.

bridge.describe used to give a method's safety tag and a one-line summary only, so
a parameter such as fcpxml.import's `xml` (and the absence of `path`) was found by
trial and error. The handlers are the only complete record of what each method
reads, so this script reads them: for every row of Sources/Bridge/SpliceKitRPCTable.def
with a `SpliceKit_*` handler (`SK_RPC("x.y", SpliceKit_handleX, ...)`), it collects the
keys the handler reads from `params` (`params[@"key"]`, `helper(params, @"key")`),
following calls that pass `params` on, two levels deep. Rows with a NULL handler
(dispatched explicitly in SpliceKit_handleRequest because they wrap their handler's
result) and handlers outside the SpliceKit_ prefix (SpliceKitURLImport_*) are not
scanned, as before the table existed; DESCRIBED can still document them.

A few methods carry hand-written descriptions (DESCRIBED below); those win over the
inferred list for the keys they name.

Run after changing a handler's parameters:
    python3 scripts/gen_bridge_params.py
tests/test_bridge_params_generated.py fails when the generated file is stale.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
SOURCES = REPO / "Sources"
OUTPUT = SOURCES / "Bridge" / "SpliceKitBridgeParams.m"
RPC_TABLE = SOURCES / "Bridge" / "SpliceKitRPCTable.def"

RPC_ROW_RE = re.compile(r'^SK_RPC\("([^"]+)",\s*(SpliceKit_\w+)\s*,', re.M)
FUNC_RE_TMPL = r'^(?:static\s+)?NSDictionary\s*\*\s*{name}\s*\(\s*NSDictionary\s*\*\s*params\s*\)\s*\{{'
KEY_RES = [
    re.compile(r'params\[@"([A-Za-z_][A-Za-z0-9_]*)"\]'),
    re.compile(r'\(\s*params\s*,\s*@"([A-Za-z_][A-Za-z0-9_]*)"'),
]
CALL_RE = re.compile(r'\b(SpliceKit_\w+)\(\s*params\s*[,)]')

# Hand-written descriptions for methods whose parameters are not obvious from their
# names. Keys listed here are described; any other key the handler reads is still
# listed (as "read by the handler").
DESCRIBED: dict[str, dict[str, str]] = {
    "keyframes.set": {
        "handle": "string: a clip's handle from timeline.getDetailedState",
        "property": "string: positionX, positionY, scale, scaleX, scaleY, rotation, anchorX, anchorY, opacity, cropLeft, cropRight, cropTop, cropBottom or volume",
        "keyframes": "array: {time: timeline seconds, value: inspector units (pixels, percent, degrees, dB), interpolation?: linear | smooth | ease_in | ease_out | hold}",
        "replace": "bool: remove the property's existing keyframes first (default true)",
        "dryRun": "bool: report the frame-snapped plan without writing",
    },
    "keyframes.get": {
        "handle": "string: a clip's handle from timeline.getDetailedState",
        "property": "string: one property (see keyframes.set); empty or all for every keyframed one",
    },
    "keyframes.clear": {
        "handle": "string: a clip's handle from timeline.getDetailedState",
        "property": "string: one property (see keyframes.set), or all",
    },
    "audio.setClipVolume": {
        "handle": "string: a clip's handle from timeline.getDetailedState",
        "db": "number: the level in dB (0 = unchanged, -96 or lower = silent, at most +12); the clip's volume keyframes are removed",
        "dryRun": "bool: report before / requested without changing anything",
    },
    "audio.setFades": {
        "handle": "string: a clip's handle from timeline.getDetailedState",
        "fadeIn": "number: fade-in length in seconds (0 removes it; leave out to keep)",
        "fadeOut": "number: fade-out length in seconds (0 removes it; leave out to keep)",
        "dryRun": "bool: report before / requested without changing anything",
    },
    "audio.duck": {
        "targetHandles": "array: handles of the clips to lower (default: every clip whose audio role is targetRole)",
        "targetRole": "string: audio role of the clips to lower when targetHandles is empty (default Music)",
        "underHandles": "array: handles of the speech clips (default: every clip whose audio role is underRole)",
        "underRole": "string: audio role of the speech clips (default Dialogue)",
        "amountDb": "number: how far to lower, negative dB (default -12)",
        "fadeSeconds": "number: ramp down / up length (default 0.3)",
        "paddingSeconds": "number: added before and after each speech range (default 0.15)",
        "minGapSeconds": "number: speech ranges closer than this stay ducked between them (default 0.5)",
        "source": "string: auto (transcript when ready, else audio levels), transcript or levels",
        "thresholdDb": "number: RMS level that counts as speech for source=levels (default -40)",
        "minSpeechSeconds": "number: shorter level-detected speech is ignored (default 0.2)",
        "speechRanges": "array: [start, end] pairs in timeline seconds, used instead of detecting speech",
        "dryRun": "bool: report the speech ranges and keyframes without writing",
    },
    "audio.setEnhancements": {
        "handle": "string: a clip's handle from timeline.getDetailedState",
        "loudness": 'number 0-100 (on at that amount), true / "on", or "off"',
        "loudnessUniformity": "number 0-100 (turns loudness on)",
        "noiseRemoval": 'number 0-100, true / "on", or "off"',
        "voiceIsolation": 'number 0-100, true / "on", or "off"',
        "humRemoval": 'string: "off", "50Hz" or "60Hz"',
        "dryRun": "bool: report the current state without changing anything",
    },
    "color.setWheels": {
        "handle": "string: a timeline clip's handle (get_timeline_clips)",
        "master": 'object: {"hue": degrees, "amount": 0-1 puck distance, "saturation": -1..1, "brightness": -1..1}',
        "shadows": "object: as master",
        "midtones": "object: as master",
        "highlights": "object: as master",
        "temperature": "number: Kelvin 2500-10000 (5000 neutral)",
        "tint": "number: -50..50",
        "hue": "number: degrees 0-360 (the effect's global Hue)",
        "saturation": "number: -1..1, shortcut for master.saturation",
        "dryRun": "bool: report before and the request; change nothing",
    },
    "color.setCurves": {
        "handle": "string: a timeline clip's handle (get_timeline_clips)",
        "luma": "array: [[x, y], ...] 0-1, x increasing; (0,0) and (1,1) added when missing",
        "red": "array: as luma",
        "green": "array: as luma",
        "blue": "array: as luma",
        "dryRun": "bool: report before and the request; change nothing",
    },
    "browser.addKeywords": {
        "startSeconds": "number: range start, seconds from the clip's first frame (default 0)",
        "endSeconds": "number: range end (default the clip's end)",
    },
    "browser.setRating": {
        "rating": 'string: "favorite", "reject" or "none"',
        "startSeconds": "number: range start, seconds from the clip's first frame (default 0)",
        "endSeconds": "number: range end (default the clip's end)",
    },
    "titles.list": {
        "kind": 'string: "title", "generator" or "all" (default all)',
        "filter": "string: text to match in the name, category or theme",
        "category": "string: only this category (e.g. Lower Thirds)",
        "theme": "string: only this theme (e.g. Kinetic)",
    },
    "titles.add": {
        "effectID": "string: the template's effect ID from titles.list (this or name)",
        "name": "string: the template's name; a name several templates share is refused with the candidates",
        "kind": 'string: "title" or "generator", to narrow name',
        "category": "string: narrows name to a category",
        "theme": "string: narrows name to a theme",
        "atSeconds": "number: timeline seconds of the first frame (default: the playhead); snapped to frames",
        "durationSeconds": "number: length in seconds (default 10); snapped to frames",
        "lane": 'number or "auto": 1, 2, ... above the primary storyline, -1, ... below; default the lowest free lane above. An occupied lane is refused',
        "text": "string: field 0's text (with font / size / bold / italic / color / alignment for its style)",
        "textFields": "array: per field, a string or {index?, text?, font?, size?, bold?, italic?, color?, alignment?}",
        "font": "string: font family or PostScript name, for field 0",
        "size": "number: point size, for field 0",
        "bold": "bool: for field 0",
        "italic": "bool: for field 0",
        "color": 'string: "#RRGGBB" or [r, g, b] 0-1, for field 0',
        "alignment": "string: left, center, right or justified, for field 0",
        "parameters": "object: {inspector label: value} for the template's published parameters (titles.getParameters lists them)",
        "dryRun": "bool: report the placement and changes without adding anything",
    },
    "titles.getParameters": {
        "handle": "string: a title or generator's handle from timeline.getDetailedState",
    },
    "titles.setParameters": {
        "handle": "string: a title or generator's handle from timeline.getDetailedState",
        "text": "string: field 0's text (with font / size / bold / italic / color / alignment for its style)",
        "textFields": "array: per field, a string or {index?, text?, font?, size?, bold?, italic?, color?, alignment?}",
        "font": "string: font family or PostScript name, for field 0",
        "size": "number: point size, for field 0",
        "bold": "bool: for field 0",
        "italic": "bool: for field 0",
        "color": 'string: "#RRGGBB" or [r, g, b] 0-1, for field 0',
        "alignment": "string: left, center, right or justified, for field 0",
        "parameters": "object: {inspector label: value}: menu option text, true/false, #RRGGBB, number (percent 0-100, angle in degrees) or [x, y]",
        "undoName": "string: the Edit > Undo name (default Set Title Text / Edit Title)",
        "dryRun": "bool: report before / after without changing anything",
    },
    "fcpxml.import": {
        "xml": "string: the FCPXML document (this or path)",
        "path": "string: a .fcpxml file on this Mac, plain path or file:// URL (this or xml)",
        "internal": "bool: import through FCP's pasteboard importer (no library chooser). Default true with path, false with xml",
        "library": "string: name of the open library to import into (default: the one the XML's <library location> names, else the first open library)",
        "async": "bool: start the import and return a jobId at once; poll fcpxml.importStatus",
        "mainThreadTimeout": "number: seconds to wait for FCP's main thread (default 20; 3600 with async)",
        "allowFileFallback": "bool: if the internal import fails, open the file with FCP instead (may show the library chooser)",
    },
    "fcpxml.importStatus": {
        "jobId": "string: the job from fcpxml.import async=true (omit to list every job)",
    },
    "transcript.open": {
        "fileURL": "string: transcribe this file instead of the timeline; plain path, ~/path or file:// URL",
        "forceRetranscribe": "bool: discard the cached transcript (and stop a run in progress) and transcribe again",
        "primaryStorylineOnly": "bool: transcribe only the primary storyline (connected clips left out); remembered",
        "show": "bool: also open the Transcript Editor in FCP's main window (default: it stays closed)",
        "timelineStart": "number: file mode, timeline seconds the file's first word is shifted to",
        "alignment": 'string: "refine" (default: word edges moved onto the speech in the audio) or "none" (the engine\'s times); remembered',
        "verbatim": "bool: word for word, keeping restarts, repeats and fillers (Whisper, Parakeet); remembered",
    },
    "transcript.deleteWords": {
        "startIndex": "int: index of the first word to delete",
        "count": "int: how many consecutive words",
        "padMs": "number: keep at least this much audio (ms) after the word before and before the word after (default 0)",
        "snap": 'string: "silence" moves each cut to the quietest point near its edge; "none" (default)',
    },
    "transcript.getState": {
        "wordsOnly": "bool: words and counts only (no text, silences or gap histogram)",
        "fields": "array or comma-separated string: word keys to return (index,text,startTime,endTime,duration,confidence,speaker)",
        "startSeconds": "number: only words/silences overlapping this timeline window",
        "endSeconds": "number: end of that window",
        "offset": "int: skip this many (windowed) words",
        "limit": "int: return at most this many words; nextOffset gives the next page",
        "includeWords": "bool (default true)",
        "includeSilences": "bool (default true unless wordsOnly)",
        "includeText": "bool (default true unless wordsOnly)",
        "includeGapBuckets": "bool (default true unless wordsOnly)",
        "includeSkipped": "bool: list clips the last run left out and why (default true)",
    },
    "timeline.getBeatGrid": {
        "handle": "string: one clip (from timeline.getDetailedState); omit for every song on the timeline",
        "startSeconds": "number: only beats, bars and sections at or after this timeline time",
        "endSeconds": "number: and at or before this one",
    },
    "timeline.captureClipFrame": {
        "handle": "string: clip handle from timeline.getDetailedState",
        "frameTime": "number: timeline seconds (default the clip's midpoint)",
        "frameMaxWidth": "int: 64-1920 (default 960)",
        "path": "string: where to write the PNG",
        "restorePlayhead": "bool (default true)",
        "renderTimeout": "number: seconds to wait for the frame (default 5, max 15)",
        "source": "string: render (default: Final Cut Pro's renderer, no playhead move) or viewer (a screenshot of the Viewer after a seek)",
    },
}


def function_body(name: str, sources: dict[Path, str]) -> str | None:
    pattern = re.compile(FUNC_RE_TMPL.format(name=re.escape(name)), re.M)
    for text in sources.values():
        m = pattern.search(text)
        if not m:
            continue
        end = text.find("\n}\n", m.end())
        return text[m.end(): end if end != -1 else len(text)]
    return None


def keys_for(name: str, sources: dict[Path, str], depth: int = 0, seen: set[str] | None = None) -> set[str]:
    seen = seen if seen is not None else set()
    if name in seen or depth > 2:
        return set()
    seen.add(name)
    body = function_body(name, sources)
    if body is None:
        return set()
    keys: set[str] = set()
    for regex in KEY_RES:
        keys.update(regex.findall(body))
    for callee in CALL_RE.findall(body):
        if callee != name:
            keys |= keys_for(callee, sources, depth + 1, seen)
    return keys


def objc_string(text: str) -> str:
    return '@"' + text.replace("\\", "\\\\").replace('"', '\\"') + '"'


def generate() -> str:
    sources = {p: p.read_text(encoding="utf-8") for p in sorted(SOURCES.rglob("*.m"))}
    dispatch = RPC_ROW_RE.findall(RPC_TABLE.read_text(encoding="utf-8"))

    table: dict[str, dict[str, str]] = {}
    for method, handler in dispatch:
        keys = keys_for(handler, sources)
        keys.discard("async")  # the dispatcher's, not the handler's
        described = DESCRIBED.get(method, {})
        entry = {k: "read by the handler" for k in sorted(keys)}
        entry.update(described)
        table[method] = entry
    for method, described in DESCRIBED.items():
        table.setdefault(method, {}).update(described)

    lines = [
        "// GENERATED by scripts/gen_bridge_params.py -- do not edit by hand.",
        "// The parameters each bridge RPC method reads, for bridge.describe.",
        "",
        "#import <Foundation/Foundation.h>",
        "",
        "NSDictionary<NSString *, NSString *> *SpliceKit_bridgeParamsForMethod(NSString *method) {",
        "    static NSDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *table = nil;",
        "    static dispatch_once_t once;",
        "    dispatch_once(&once, ^{",
        "        table = @{",
    ]
    for method in sorted(table):
        params = table[method]
        if params:
            inner = ", ".join(f"{objc_string(k)}: {objc_string(v)}" for k, v in sorted(params.items()))
            lines.append(f"            {objc_string(method)}: @{{{inner}}},")
        else:
            lines.append(f"            {objc_string(method)}: @{{}},")
    lines += [
        "        };",
        "    });",
        "    return table[method];",
        "}",
        "",
    ]
    return "\n".join(lines)


def main() -> int:
    text = generate()
    if "--check" in sys.argv:
        current = OUTPUT.read_text(encoding="utf-8") if OUTPUT.exists() else ""
        if current != text:
            print(f"{OUTPUT.relative_to(REPO)} is stale: run python3 scripts/gen_bridge_params.py")
            return 1
        return 0
    OUTPUT.write_text(text, encoding="utf-8")
    print(f"wrote {OUTPUT.relative_to(REPO)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
