"""Where the notes of a take really landed, against where the check planned them.

The engine writes `{run_id}.events.json` beside `{run_id}.raw`, whole before the
`.ready` marker (src/io/capture_writer.zig): the sample rate, `dropped` (events
there was no room for; such a recording is a failed one) and one entry per note,
`{"kind": "note_on"|"note_off", "channel", "note", "velocity", "frame"}` with the frame
counted from the first frame recorded, notes of a plan included. A recording
without the file is an error: where its notes landed is not known.

A check waits for its notes by the clock of the suite, which starts before the
`record` command: under load the recording began later and the notes landed
early in it, and the judgement read the wrong place and gave 0 points
(found 2026-12-02). A note more than TOLERANCE_S from its planned place in
the take is now an error of the run, with the test, the take, what was planned
and what came, instead of a score.
"""
from __future__ import annotations

import json
import shutil
from dataclasses import dataclass
from pathlib import Path

TOLERANCE_S = 0.020


class TakeTimingError(RuntimeError):
    """A note of a take landed outside its planned window: the take does not measure what the check asks."""


@dataclass
class Planned:
    kind: str  # "note_on" or "note_off"
    note: int
    at_s: float  # where the check meant it, from the start of the take


def fetch(run_id: str, local_dir: Path, name: str) -> dict | None:
    """The engine's events of a take, copied beside its recording; None for a take that is no recording of the engine's
    (a test's stand-in has no run id). Raises TakeTimingError when the engine wrote none, and CaptureError when the
    appliance has one and it did not arrive: either passed once, and the times of the notes went unchecked."""
    from . import capture
    target = Path(local_dir) / f"{name}.events.json"
    target.unlink(missing_ok=True)
    if not run_id:
        return None
    source = f"{capture.APPLIANCE_EARS_DIR}/{run_id}.events.json"
    try:
        if capture._is_local_appliance():
            shutil.copy2(source, target)
        else:
            capture.copy_from_appliance(source, target)
    except FileNotFoundError:
        raise TakeTimingError(f"take {name}: the engine wrote no {run_id}.events.json; where its notes landed is not known "
                              "(an engine older than this suite?)") from None
    return json.loads(target.read_text())


def check_take(test: str, take: str, planned: list[Planned], events: dict | None,
               tolerance_s: float = TOLERANCE_S) -> str:
    """Raises TakeTimingError for a planned note the engine played outside its window or not at all, and
    for events the engine dropped. Returns a line for the log."""
    if events is None:
        return f"{take}: no recording of the engine's, no notes to look for"
    sr = float(events.get("sample_rate") or 48000)
    if events.get("dropped"):
        raise TakeTimingError(f"{test}, take {take}: the engine dropped {events['dropped']} note event(s); "
                              "where its notes landed is not known")
    came: dict[tuple[str, int], list[float]] = {}
    for event in events.get("events", []):
        came.setdefault((event["kind"], int(event["note"])), []).append(float(event["frame"]) / sr)
    faults = []
    worst = 0.0
    for plan in planned:
        times = came.get((plan.kind, plan.note), [])
        if not times:
            faults.append(f"{plan.kind} {plan.note} planned at {plan.at_s:.3f} s, not played in the take")
            continue
        at = min(times, key=lambda t: abs(t - plan.at_s))
        times.remove(at)
        worst = max(worst, abs(at - plan.at_s))
        if abs(at - plan.at_s) > tolerance_s:
            faults.append(f"{plan.kind} {plan.note} planned at {plan.at_s:.3f} s, came at {at:.3f} s "
                          f"({1000.0 * (at - plan.at_s):+.1f} ms)")
    if faults:
        raise TakeTimingError(f"{test}, take {take}: "
                              + "; ".join(faults))
    if not planned:
        return f"{take}: no note planned in this take"
    return f"{take}: {len(planned)} note event(s) within {1000.0 * worst:.1f} ms of their plan"
