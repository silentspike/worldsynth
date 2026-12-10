"""When a suite may write a baseline: only in a run that was asked to (`--new-baselines`).

A suite that found no baseline used to keep its own recording as one. The
run after it compared the engine with what the same engine had played a
minute earlier and passed, so "passed" said nothing about a change. Now a
run without a baseline says `not checked` and leaves the disk as it was;
a baseline names the engine that played it and the day.
"""
import json
from datetime import date
from pathlib import Path

# The suites that judge a sound against a file (filters.judge_against_baseline).
SUITES_WITH_BASELINES = ("taste", "golden", "regression")

NO_BASELINE = "no baseline"

_engine: dict | None = None  # the engine whose recordings become baselines, None in a normal run


def refusal(suites: list[str], through_ui: bool, info: dict | None) -> str | None:
    """Why this run may not record baselines, or None."""
    if not any(s in SUITES_WITH_BASELINES for s in suites):
        return f"--new-baselines: only {', '.join(SUITES_WITH_BASELINES)} compare with a baseline"
    if through_ui:
        return "--new-baselines records the engine alone: add --path internal"
    if info is None:
        return "--new-baselines: the engine does not say what it is (engine_info)"
    commit = str(info.get("commit") or "unknown")
    if commit == "unknown" or commit.endswith("-dirty"):
        return f"--new-baselines: the engine names no commit a baseline could be traced to ({commit})"
    if info.get("build") != "ReleaseFast":
        return f"--new-baselines: a baseline is recorded from a ReleaseFast build, this is {info.get('build')}"
    return None


def record_with(info: dict | None) -> None:
    """From here on recordings are kept as baselines of this engine; None ends it."""
    global _engine
    _engine = info


def recording() -> bool:
    return _engine is not None


def store(path: Path, fingerprint: dict) -> None:
    """Keep `fingerprint` as the baseline, with the commit of the engine and the day."""
    if _engine is None:
        raise RuntimeError(f"no baseline is written without --new-baselines: {path}")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps({**fingerprint, "engine_commit": _engine["commit"],
                                "recorded": date.today().isoformat()}, indent=2) + "\n")


def not_checked(why: str, **more) -> dict:
    """A verdict that is none: nothing was compared, so it neither passed nor drifted."""
    return {"passed": False, "score": 0, "not_checked": why, "note": f"not checked: {why}", **more}


def tally(results: list[dict]) -> str:
    """`27/30 passed`, with the results that compared nothing counted apart."""
    open_ones = sum(1 for r in results if r.get("not_checked"))
    passed = sum(1 for r in results if r.get("passed"))
    return f"{passed}/{len(results) - open_ones} passed" + (f", {open_ones} not checked" if open_ones else "")
