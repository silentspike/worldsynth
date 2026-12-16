"""The recordings made through the window, judged by the analysis that judges the engine's own.

The suites that score their window path themselves (filters, oscillators)
had an analysis of their own for it, one recording at a time. What a group
judges by comparing its recordings was never asked there: the drive test of
the filters got a 5 for any sound. Here a suite's whole analysis runs once
more and reads `ui_NAME` wherever it asks for NAME.

No limit of its own: a test has to pass the limits it has on the direct path.
"""
from __future__ import annotations

from contextlib import contextmanager
from typing import Callable, Iterable

import numpy as np

from . import capture
from .reading import TARGET

PREFIX = "ui_"

# A side that sounds directly (the level under which the filter suite calls a recording silent).
SOUNDS_DB = -60.0

# What the recordings read begin with, and the one side they are read from (None: the mean of both).
_source: dict = {"prefix": "", "side": None}


@contextmanager
def through_the_window(side: str | None = None):
    _source.update(prefix=PREFIX, side=side)
    try:
        yield
    finally:
        _source.update(prefix="", side=None)


def active() -> bool:
    return bool(_source["prefix"])


def file_name(name: str) -> str:
    """The name the recording lies under on the path being judged."""
    return f"{_source['prefix']}{name}"


def mono(left: np.ndarray, right: np.ndarray) -> np.ndarray:
    one = {"left": left, "right": right}.get(_source["side"])
    return np.asarray((left + right) * 0.5 if one is None else one, dtype=np.float32)


def _what_is_wrong(name: str, direct, window) -> str | None:
    """Why this recording of the window is none, whatever an analysis says of it."""
    from .path_scoring import UR22_SILENT_ENGINE_DB, _rms_db
    ours, theirs = capture.get_run_id(PREFIX + name), capture.get_run_id(name)
    if ours and theirs and ours <= theirs:
        return f"{name}: its recording was not made after the direct one ({ours}, {theirs})"
    if direct is None:
        return None
    for side, sent, got in zip(("left", "right"), direct, window):
        if _rms_db(sent) > SOUNDS_DB and _rms_db(got) <= UR22_SILENT_ENGINE_DB:
            return f"{name}: silent on the {side} through the window, the direct recording is not"
    return None


def judge(results: list[dict], recordings_of: Callable[[str], Iterable[str]],
          load_sides: Callable[[str], tuple[np.ndarray, np.ndarray] | None],
          analyze: Callable[[set | None], list[dict]]) -> dict[str, dict]:
    """Give every result its score through the window (`ui_score`, `ui_passed`, `ui_detail`).

    `recordings_of`: test -> what it is judged on, its references too.
    `load_sides`: the two sides of a file in the recordings' folder; None for none.
    `analyze`: the suite's analysis of these tests (None: of all the run has).

    Two sides that are the same to the bit directly and are not through the
    window are judged one by one as well, and the worst of the three counts:
    in their mean, half of what one side has is lost. Returns what the
    analysis found, by test, for what a suite reads from it besides; nothing
    for a test without a recording to be judged.
    """
    tests = {r["name"]: list(recordings_of(r["name"])) for r in results if not r.get("not_run")}
    gone, wrong, apart = set(), {}, set()
    for name in sorted({n for names in tests.values() for n in names}):
        window, direct = load_sides(PREFIX + name), load_sides(name)
        if window is None:
            gone.add(name)
            continue
        if (why := _what_is_wrong(name, direct, window)) is not None:
            wrong[name] = why
        if direct is not None and np.array_equal(*direct) and not np.array_equal(*window):
            apart.add(name)

    broken: dict[str, str] = {}

    def one_by_one(only: Iterable[str]) -> list[dict]:
        found = []
        for test in sorted(only):
            try:
                found += analyze({test})
            except Exception as e:
                broken[test] = f"{type(e).__name__}: {e}"
        return found

    def by_name(only: set | None, side: str | None = None) -> dict[str, dict]:
        with through_the_window(side):
            try:
                found = analyze(only)
            except Exception:
                # A recording a group cannot be analyzed with costs that group its verdict, not the run its results.
                found = one_by_one(only or tests)
        return {r["name"]: r for r in found if isinstance(r, dict) and "name" in r}

    both = by_name(None)
    sided = {test for test, names in tests.items() if apart.intersection(names)}
    sides = [(side, by_name(sided, side)) for side in ("left", "right")] if sided else []

    judged: dict[str, dict] = {}
    for r in results:
        if r["name"] not in tests:
            continue
        names = tests[r["name"]]
        missing = [n for n in names if n in gone]
        if missing or (r["name"] not in both and r["name"] not in broken):
            # No verdict, and none that could be read as passed.
            r.update(ui_score=None, ui_passed=False,
                     ui_detail=f"no recording through the window of: {', '.join(missing or [r['name']])}")
            continue
        if r["name"] in broken:
            r.update(ui_score=None, ui_passed=False, ui_detail=f"not to be analyzed through the window: {broken[r['name']]}")
            continue
        found = [("", both[r["name"]])]
        found += [(f"{side} side alone: ", one[r["name"]]) for side, one in sides if r["name"] in sided and r["name"] in one]
        where, worst = min(found, key=lambda f: (f[1].get("objective_score") is not None, f[1].get("objective_score") or 0.0))
        score = worst.get("objective_score")
        r.update(ui_score=score, ui_passed=all(bool(f.get("passed")) for _, f in found) and (score is None or score >= TARGET),
                 ui_detail=f"{where}{worst.get('detail', '')}")
        faults = [wrong[n] for n in names if n in wrong]
        if not faults:
            judged[r["name"]] = worst
        else:
            r.update(ui_score=0.0, ui_passed=False, ui_detail=f"{'; '.join(faults)} | {r['ui_detail']}")
    print(f"  UI scoring: {sum(r.get('ui_score') is not None for r in results)}/{len(results)} tests by the same analysis as internal")
    return judged
