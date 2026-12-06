"""Tools: organising browser clips -- keywords, ratings, notes -- and searching them."""

from ..registry import DESTRUCTIVE, LOCAL_IDEMPOTENT, READ, splicekit_tool
from ..bridge import _err, _error_text, _fmt, bridge
from .titles import _json_value

_RATINGS = ("favorite", "reject", "none")
_SEARCH_RATINGS = ("", "any", "favorite", "reject", "none", "unrated", "hide_rejected")


def _keyword_list(keywords, name: str = "keywords") -> list:
    """A list of keyword names from a list, its JSON text, or comma-separated text."""
    if keywords is None or keywords == "":
        return []
    if isinstance(keywords, str) and keywords.strip()[:1] != "[":
        return [k.strip() for k in keywords.split(",") if k.strip()]
    value = _json_value(keywords, name, (list,))
    out = []
    for k in value or []:
        if not isinstance(k, str):
            raise ValueError(f"{name} must be a list of keyword names (text)")
        if k.strip():
            out.append(k.strip())
    return out


def _range_params(params: dict, start_seconds, end_seconds) -> None:
    if start_seconds is not None:
        params["startSeconds"] = start_seconds
    if end_seconds is not None:
        params["endSeconds"] = end_seconds


def _report(r, what: str) -> str:
    if _err(r):
        return f"Error: {_error_text(r.get('error', r))}"
    if r.get("status") == "dry_run":
        return f"DRY RUN -- nothing was changed.\n\n{_fmt(r)}"
    if r.get("note") and r.get("before") == r.get("after"):
        return f"Nothing to change ({r['note']}); no undo step was made.\n\n{_fmt(r)}"
    return f'{what}: done. One undo step: history_action("undo").\n\n{_fmt(r)}'


@splicekit_tool("add_keywords", LOCAL_IDEMPOTENT, title="Add Keywords to a Browser Clip")
def add_keywords(handle: str, keywords: list | str, start_seconds: float | None = None,
                 end_seconds: float | None = None, dry_run: bool = False) -> str:
    """Tag a browser clip with keywords (Final Cut Pro's keyword ranges), by handle: the
    whole clip, or a range of it. A keyword new to the library becomes a Keyword Collection
    in the clip's event, as when you type it in the Keyword Editor. One undo step.

    Args:
        handle: a source clip's handle from browser_list_clips() (projects are refused).
        keywords: keyword names, e.g. ["interview", "B-roll"] or "interview, B-roll".
        start_seconds, end_seconds: a range in seconds from the clip's first frame; leave
            both out for the whole clip (one alone runs to the clip's start or end).
        dry_run: check the handle and range; change nothing.

    The answer shows the clip's keywords before and after (keywords, keywordRanges).
    """
    try:
        names = _keyword_list(keywords)
    except ValueError as e:
        return f"Error: {e}"
    if not names:
        return "Error: keywords is required: one or more keyword names"
    params: dict = {"handle": handle, "keywords": names}
    _range_params(params, start_seconds, end_seconds)
    if dry_run:
        params["dryRun"] = True
    return _report(bridge.call("browser.addKeywords", **params), f"Keywords added to {handle}")


@splicekit_tool("remove_keywords", DESTRUCTIVE, title="Remove Keywords from a Browser Clip")
def remove_keywords(handle: str, keywords: list | str | None = None, start_seconds: float | None = None,
                    end_seconds: float | None = None, dry_run: bool = False) -> str:
    """Remove keywords from a browser clip, by handle (Final Cut Pro: Remove All Keywords, or
    one keyword's ranges). One undo step.

    Args:
        handle: a source clip's handle from browser_list_clips().
        keywords: the names to remove; leave empty to remove every keyword on the clip.
        start_seconds, end_seconds: only within this range (seconds from the clip's first
            frame); leave both out for everywhere on the clip.
        dry_run: report what would be removed; change nothing.
    """
    try:
        names = _keyword_list(keywords)
    except ValueError as e:
        return f"Error: {e}"
    params: dict = {"handle": handle, "keywords": names}
    _range_params(params, start_seconds, end_seconds)
    if dry_run:
        params["dryRun"] = True
    return _report(bridge.call("browser.removeKeywords", **params), f"Keywords removed from {handle}")


@splicekit_tool("set_rating", LOCAL_IDEMPOTENT, title="Rate a Browser Clip")
def set_rating(handle: str, rating: str, start_seconds: float | None = None,
               end_seconds: float | None = None, dry_run: bool = False) -> str:
    """Rate a browser clip, or a range of it, by handle: Favorite (F), Reject (Delete in the
    browser; the clip stays in the library) or none (Unrate, U). One undo step.

    Args:
        handle: a source clip's handle from browser_list_clips().
        rating: "favorite", "reject" or "none".
        start_seconds, end_seconds: a range in seconds from the clip's first frame (e.g. the
            good take inside a long clip); leave both out for the whole clip.
        dry_run: check the handle and range; change nothing.

    The answer shows rating and ratingRanges before and after.
    """
    rating = (rating or "").strip().lower()
    if rating == "unrated":
        rating = "none"
    if rating not in _RATINGS:
        return "Error: rating must be favorite, reject or none"
    params: dict = {"handle": handle, "rating": rating}
    _range_params(params, start_seconds, end_seconds)
    if dry_run:
        params["dryRun"] = True
    return _report(bridge.call("browser.setRating", **params), f"Rating set on {handle}")


@splicekit_tool("set_clip_notes", DESTRUCTIVE, title="Set a Browser Clip's Notes")
def set_clip_notes(handle: str, notes: str, dry_run: bool = False) -> str:
    """Set a browser clip's Notes (the browser's Notes column; Info inspector > Notes), by
    handle. Replaces what is there; an empty string clears it. One undo step.

    Args:
        handle: a source clip's handle from browser_list_clips().
        notes: the text.
        dry_run: report the current notes; change nothing.
    """
    params: dict = {"handle": handle, "notes": notes or ""}
    if dry_run:
        params["dryRun"] = True
    return _report(bridge.call("browser.setNotes", **params), f"Notes set on {handle}")


def _seconds(entry: dict):
    d = entry.get("duration")
    if isinstance(d, dict):
        return d.get("seconds")
    if isinstance(d, (int, float)):
        return float(d)
    return None


def _rating_matches(clip: dict, wanted: str) -> bool:
    if wanted in ("", "any"):
        return True
    kinds = {r.get("rating") for r in clip.get("ratingRanges") or [] if isinstance(r, dict)}
    if wanted == "favorite":
        return "favorite" in kinds
    if wanted == "reject":
        return "reject" in kinds
    if wanted in ("none", "unrated"):
        return not kinds
    if wanted == "hide_rejected":
        return clip.get("rating") != "reject"
    return True


@splicekit_tool("browser_search", READ, title="Search Browser Clips")
def browser_search(text: str = "", keywords: list | str | None = None, rating: str = "",
                   min_duration: float | None = None, max_duration: float | None = None,
                   event: str = "") -> str:
    """Find source clips in the browser by what they are tagged with: keywords, rating,
    notes, name, length. Reads browser_list_clips() and filters it; projects are left out.
    Every filter given must match.

    Args:
        text: case-insensitive text found in the clip's name, notes or keywords.
        keywords: keyword names the clip must all carry (anywhere on it), e.g. ["interview"].
        rating: "favorite" (has a favorite range), "reject" (has a rejected range), "none"
            (no rating at all), "hide_rejected" (anything not wholly rejected, as the
            browser's Hide Rejected shows), or "" / "any" for no rating filter.
        min_duration, max_duration: the clip's length in seconds.
        event: only clips in events whose name contains this text.

    Returns the matching rows (name, event, duration, handle, keywords, keywordRanges,
    rating, ratingRanges, notes) and their count.
    """
    rating = (rating or "").strip().lower()
    if rating not in _SEARCH_RATINGS:
        return "Error: rating must be favorite, reject, none, hide_rejected or any"
    try:
        wanted = [k.lower() for k in _keyword_list(keywords)]
    except ValueError as e:
        return f"Error: {e}"
    params = {"event": event} if event else {}
    r = bridge.call("browser.listClips", **params)
    if _err(r):
        return f"Error: {_error_text(r.get('error', r))}"
    rows = [c for c in r.get("clips") or [] if isinstance(c, dict) and not c.get("isProject")]
    if (wanted or rating not in ("", "any")) and rows and not any("keywords" in c for c in rows):
        return ("Error: this Final Cut Pro's SpliceKit does not report keywords or ratings in "
                "browser_list_clips() yet: run `make deploy` and restart Final Cut Pro")
    needle = (text or "").strip().lower()
    matches = []
    for clip in rows:
        clip_keywords = [k.lower() for k in clip.get("keywords") or [] if isinstance(k, str)]
        if wanted and not all(k in clip_keywords for k in wanted):
            continue
        if not _rating_matches(clip, rating):
            continue
        seconds = _seconds(clip)
        if min_duration is not None and (seconds is None or seconds < min_duration):
            continue
        if max_duration is not None and (seconds is None or seconds > max_duration):
            continue
        if needle:
            haystack = " ".join([str(clip.get("name") or ""), str(clip.get("notes") or "")] + clip_keywords).lower()
            if needle not in haystack:
                continue
        matches.append(clip)
    return _fmt({"count": len(matches), "searched": len(rows), "clips": matches})
