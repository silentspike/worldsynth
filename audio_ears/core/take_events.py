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

Notes that go out in one message (notes_plan) lie as they were planned against
each other, but all of them begin as late as the message was on its way: through
the window 23 to 57 ms, as long as its page is not standing still. A check that
reads its take from where it begins to sound, not from the planned place, says
so (`Rig.record(…, from_onset=True)`), and the take may move that far as a whole
(`moved_s`). Its notes then have to keep their distances to APART_S, a tenth of
what is allowed otherwise.

`stood` in the same file says where the output stood still while the take was
recorded (src/io/capture_pace.zig): `count`, `total_ms`, `longest_ms`,
`longest_frame`. Nothing is missing in the recording there, what sounds is
whole; but all that follows lies earlier in it than a clock outside the engine
says. It is named in the log of every take it happened in.
"""
from __future__ import annotations

import json
import shutil
from dataclasses import dataclass
from pathlib import Path

TOLERANCE_S = 0.020
APART_S = 0.002
# How late a take read from its onset may begin: a third of the 0.3 s that a recording runs on after its length.
MOVED_S = 0.100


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


def began(folder: Path, name: str, first: Planned) -> str:
    """How far from its plan the first note of a take came, for the line of its test; "" without the engine's events."""
    try:
        events = json.loads((Path(folder) / f"{name}.events.json").read_text())
    except FileNotFoundError:
        return ""
    came = [e["frame"] / float(events.get("sample_rate") or 48000) for e in events.get("events", [])
            if (e["kind"], int(e["note"])) == (first.kind, first.note)]
    return f"; its notes began {1000.0 * (min(came) - first.at_s):+.1f} ms from their plan, all together" if came else ""


def stood_still(events: dict | None) -> str:
    """Where the output stood still during a take, for the log; "" where it did not, or the engine does not say."""
    stood = (events or {}).get("stood") or {}
    if not stood.get("count"):
        return ""
    sr = float(events.get("sample_rate") or 48000)
    times = "once" if stood["count"] == 1 else f"{stood['count']} times"
    return (f"the output stood still {times}, {stood['total_ms']:.1f} ms in all, the longest {stood['longest_ms']:.1f} ms "
            f"at {stood['longest_frame'] / sr:.2f} s: the sound is whole, a clock outside the engine runs ahead of it")


def check_take(test: str, take: str, planned: list[Planned], events: dict | None,
               tolerance_s: float = TOLERANCE_S, moved_s: float = 0.0) -> str:
    """Raises TakeTimingError for a planned note the engine played outside its window or not at all, and
    for events the engine dropped. With `moved_s` the take may begin that much later as a whole, its notes
    then no more than APART_S from their distances. Returns a line for the log."""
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
    moved = 0.0
    if moved_s and planned:
        first = came.get((planned[0].kind, planned[0].note), [])
        moved = min(first) - planned[0].at_s if first else 0.0
        if first and not -tolerance_s <= moved <= moved_s:
            faults.append(f"the take begins {1000.0 * moved:+.1f} ms from its plan, {1000.0 * moved_s:.0f} ms are allowed")
        tolerance_s = APART_S
    for plan in planned:
        times = came.get((plan.kind, plan.note), [])
        if not times:
            faults.append(f"{plan.kind} {plan.note} planned at {plan.at_s:.3f} s, not played in the take")
            continue
        meant = plan.at_s + moved
        at = min(times, key=lambda t: abs(t - meant))
        times.remove(at)
        worst = max(worst, abs(at - meant))
        if abs(at - meant) > tolerance_s:
            expected = f", expected at {meant:.3f} s as late as its take" if moved_s else ""
            faults.append(f"{plan.kind} {plan.note} planned at {plan.at_s:.3f} s{expected}, came at {at:.3f} s "
                          f"({1000.0 * (at - meant):+.1f} ms)")
    if faults:
        raise TakeTimingError(f"{test}, take {take}: "
                              + "; ".join(faults))
    if not planned:
        return f"{take}: no note planned in this take"
    late = f", the take {1000.0 * moved:+.1f} ms as a whole" if moved_s else ""
    return f"{take}: {len(planned)} note event(s) within {1000.0 * worst:.1f} ms of their plan{late}"
