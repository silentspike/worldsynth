"""A suite as a list of checks: each plays and records, then judges what it recorded.

Playing and judging are apart, so the same judgement runs on the engine's
capture and on the copy that came back through the UR22, and one check can
be run again by itself (`--suite delay --test 1-EchoTime`). Every check
starts from the engine's reset state: a suite inherited what the one before
it had set (audit 2026-11-25, H13).

A check of something the engine does not do yet is listed with its reason
and judged by nothing (`not_built`).
"""
from __future__ import annotations

import json
import threading
import time
from dataclasses import dataclass, field
from typing import Callable

import numpy as np

from .reading import NotApplicable, NotMeasured, Reading, judge, no_verdict, not_applicable, not_built

INTERNAL = "internal"
UR22 = "ur22"


class MissingTake(RuntimeError):
    """A recording a check needs is not there."""


class Takes:
    """The recordings of a run, read from one path."""

    def __init__(self, path: str, calibration: dict | None = None, sr: int | None = None):
        from .capture import SAMPLE_RATE
        self.path = path
        self.calibration = calibration
        self.sr = sr or SAMPLE_RATE
        self.health_issues: list[str] = []

    def stereo(self, name: str) -> tuple[np.ndarray, np.ndarray, int]:
        from .capture import WAV_DIR, load_capture, load_ur22_segment
        if self.path == UR22:
            segment = load_ur22_segment(name, self.sr, calibration=self.calibration)
            if segment is None:
                raise MissingTake(f"no UR22 copy of '{name}'")
            left, right, sr = segment
            # The copy as it was judged, beside the recording: the session
            # file of the UR22 and the calibration are gone after the chain,
            # and a reading below its limit could not be looked into again
            # (15-PolyGlide, 2026-11-26). Float32, a few MB a take.
            keep = WAV_DIR / f"{name}.ur22copy.npz"
            try:
                np.savez(keep, left=np.asarray(left, dtype=np.float32), right=np.asarray(right, dtype=np.float32), sr=sr)
            except OSError:
                pass
        else:
            file = WAV_DIR / f"{name}.f32raw"
            if not file.exists() or file.stat().st_size == 0:
                raise MissingTake(f"recording '{name}' is missing or empty ({file})")
            left, right, sr = load_capture(file)
        left = np.asarray(left, dtype=np.float64)
        right = np.asarray(right, dtype=np.float64)
        self._health(name, (left + right) * 0.5, sr)
        return left, right, sr

    def mono(self, name: str) -> tuple[np.ndarray, int]:
        left, right, sr = self.stereo(name)
        return (left + right) * 0.5, sr

    def limit(self, internal: float, ur22: float) -> float:
        """A limit that differs by path: what the engine can do, and what the loop resolves."""
        return ur22 if self.path == UR22 else internal

    def right_over_left_db(self) -> float:
        """How much louder this path returns the right side than the left (dB): the two inputs of an interface
        differ in gain, and what compares one side with the other has to take that off."""
        if self.path != UR22:
            return 0.0
        from .capture import calibration_offsets_db
        offsets = calibration_offsets_db(self.calibration)
        # Without the engine's own level for each side, both offsets are taken from one mono level, or are one and the
        # same: neither says what the loop alone does to a side.
        if offsets is None or not {"engine_ref_l_db", "engine_ref_r_db"} <= self.calibration.keys():
            raise MissingTake("the calibration holds no level of the UR22 loop for each side")
        return offsets[1] - offsets[0]

    def _health(self, name: str, mono: np.ndarray, sr: int) -> None:
        from ..analyzers.objective.health import check_clipping, check_finite
        finite = check_finite(mono)
        if not finite["is_finite"]:
            self.health_issues.append(f"{name}: NaN={finite['nan_count']} Inf={finite['inf_count']}")
        clip = check_clipping(mono.astype(np.float32), threshold=0.99)
        if clip["clipped"]:
            self.health_issues.append(f"{name}: clipped, peak {clip['peak']:.3f}")


# From one value of a control led by `Rig.lead` to the next: `set_param` waits 20 ms after each.
LEAD_STEP_S = 0.025


def lead_shares(seconds: float) -> list[float]:
    """The way of a control led for `seconds`, 0 to 1, a value every LEAD_STEP_S."""
    points = max(2, round(seconds / LEAD_STEP_S) + 1)
    return [i / (points - 1) for i in range(points)]


class Rig:
    """What a check plays the engine with."""

    def __init__(self, adapter):
        self.adapter = adapter
        self.fixture = adapter.fixture
        # The check being played, for the error of a take whose notes landed wrong.
        self.test = ""
        # While a take records: the notes as the check plans them, at the offset it last waited for.
        self._planned = None
        self._waited_for: float | None = None
        self._started = 0.0
        self._late: list[str] = []
        # Of the take that records: how late its notes may come all together (take_events.py), and in how many messages
        # what is played and turned in it went out.
        self.moved_s = 0.0
        self._sent = 0

    def set(self, name_or_id, value) -> None:
        self._sent += 1
        self.adapter.set_param(name_or_id, value)

    def lead(self, started: float, offset_s: float, name_or_id, begin: float, end: float, seconds: float) -> None:
        """A control led from `begin` to `end` in `seconds`, from `offset_s` after `started`, a value every LEAD_STEP_S.

        A value that is due and cannot go out yet shifts all that follow: one
        more than 20 ms behind its place makes the take invalid, as a late note does.
        """
        from .take_events import TOLERANCE_S
        shares = lead_shares(seconds)
        points = len(shares)
        worst, where = 0.0, 0
        for i, share in enumerate(shares):
            self.at(started, offset_s + seconds * share)
            late = time.time() - started - self._waited_for
            if late > worst:
                worst, where = late, i
            self.set(name_or_id, begin + (end - begin) * share)
        if worst > TOLERANCE_S:
            self._late.append(f"value {where + 1} of {points} of {name_or_id} went out {1000.0 * worst:.1f} ms late")

    def ride(self, keys, name_or_id, offset_s: float, begin: float, end: float, seconds: float) -> bool:
        """Keys (as for `play_keys`) and a control led from `begin` to `end` in `seconds`, from `offset_s` after now, all in
        one message to the window, which plays them by its own clock. Sent one by one the values came as unevenly as
        each found its way. False, and nothing is played, without a window: then `lead` does it.

        All of it comes as late as the message was on its way (`moved_s`). A value that went more than 20 ms off its
        place in that moved plan makes the take invalid, as in `lead`: the page stood still."""
        from .take_events import MOVED_S, TOLERANCE_S
        ride = getattr(self.adapter, "ride", None)
        points = [(offset_s + seconds * share, begin + (end - begin) * share) for share in lead_shares(seconds)]
        late = ride(name_or_id, points, [("off", at, 0, [note]) if velocity is None else ("on", at, velocity, [note])
                                         for at, note, velocity in keys]) if ride is not None else None
        if late is None:
            return False
        self._sent += 1
        self.moved_s = MOVED_S
        for at, note, velocity in keys:
            self._plan("note_off" if velocity is None else "note_on", note, later_s=at)
        if len(late) < len(points):
            self._late.append(f"the window led {name_or_id} through {len(late)} of {len(points)} values")
            return True
        where = max(range(len(late)), key=lambda i: abs(late[i]))
        worst = f"value {where + 1} of {len(points)} of {name_or_id} went out {1000.0 * abs(late[where]):.1f} ms {'late' if late[where] >= 0 else 'early'} in the window"
        if abs(late[where]) > TOLERANCE_S:
            self._late.append(worst)
        else:
            print(f"    {self.test or '?'}: at the most, {worst}", flush=True)
        return True

    def settle(self, seconds: float = 0.05) -> None:
        flush = getattr(self.adapter, "flush_ui", None)
        if callable(flush):
            flush()
        time.sleep(seconds)

    def note_on(self, note: int, velocity: int = 100) -> None:
        self._sent += 1
        self._plan("note_on", note)
        self.adapter.note_on(note, velocity)

    def note_off(self, note: int) -> None:
        self._sent += 1
        self._plan("note_off", note)
        self.adapter.note_off(note)

    def midi(self, *messages) -> None:
        """MIDI messages (bytes, or lists of them) to the engine. Their notes are planned like those of `note_on`;
        what went out more than 20 ms behind its place in the take makes the take invalid, for a bend or a
        pressure has no event of its own to be found by."""
        from . import midi_wire
        flat = [one for message in messages for one in (message if isinstance(message, list) else [message])]
        for status, *data in flat:
            if status & 0xF0 in (0x80, 0x90):
                self._plan("note_on" if status & 0xF0 == 0x90 and data[1] else "note_off", data[0])
        self._sent += 1
        midi_wire.shared().send(*flat)
        self._went_out("MIDI")

    def _went_out(self, what: str) -> None:
        """Whether `what` left at the place waited for. By the clock alone: what the take sounds like is not asked."""
        from .take_events import TOLERANCE_S
        if self._planned is not None and self._waited_for is not None:
            late = time.time() - self._started - self._waited_for
            if late > TOLERANCE_S:
                self._late.append(f"{what} planned at {self._waited_for:.3f} s went out {1000.0 * late:.1f} ms late")

    def press(self, note: int, velocity: int, held_s: float) -> None:
        """A note held for `held_s`, both ends in one message to the engine: for a check that judges when it was let
        go. Sent at its own time, the release came as late as the window took to hand it on (16 ms, a picture)."""
        self.play_keys([(0.0, note, velocity), (held_s, note, None)])

    def play_keys(self, keys) -> None:
        """Keys struck and let go, (seconds from now, note, velocity or None to let go), in one message to the engine.
        Sent one by one, two at the same time came 20 ms apart: the adapter waits after each."""
        for at, note, velocity in keys:
            self._plan("note_off" if velocity is None else "note_on", note, later_s=at)
        play_plan = getattr(self.adapter, "play_plan", None)
        self._sent += 1 if play_plan is not None else len(keys)
        begun = time.time()
        if play_plan is not None:
            play_plan([("off", at, 0, [note]) if velocity is None else ("on", at, velocity, [note])
                       for at, note, velocity in keys])
        for at, note, velocity in keys:
            time.sleep(max(0.0, begun + at - time.time()))
            if play_plan is None:
                self.adapter.note_off(note) if velocity is None else self.adapter.note_on(note, velocity)

    def _plan(self, kind: str, note: int, later_s: float = 0.0) -> None:
        """A note played while a take records: where the check means it, the offset it waited for with
        `at`, else the time since the take began."""
        if self._planned is None:
            return
        from .take_events import Planned
        at = self._waited_for if self._waited_for is not None else time.time() - self._started
        self._planned.append(Planned(kind, int(note), float(at) + later_s))

    def record(self, name: str, seconds: float, during: Callable[[float], None] | None = None, *,
               from_onset: bool = False) -> None:
        """Record `seconds`; `during(started)` runs while the recording does (the time it began is passed).

        `from_onset`: the check finds where the take begins to sound and reads everything from there. Then all that is
        played may come late together, as the one message it went out in was on its way (take_events.py). In a take in
        which more than one went out, a control turned after the note for instance, each found its own way: there a late
        note stops the run as in any other."""
        from . import take_events
        from .capture import record_raw
        self.settle()
        box: dict = {}

        def run():
            try:
                box["path"] = record_raw(self.adapter.ws_send, name, seconds)
            except Exception as error:  # carried over to the caller's thread
                box["error"] = error

        thread = threading.Thread(target=run)
        started = time.time()
        self._planned, self._waited_for, self._started, self._late = [], None, started, []
        self.moved_s, self._sent = 0.0, 0
        thread.start()
        try:
            if during is not None:
                during(started)
        finally:
            thread.join(timeout=seconds + 30)
            planned, self._planned, self._waited_for = self._planned, None, None
            if from_onset and self._sent == 1:
                self.moved_s = take_events.MOVED_S
        if "error" in box:
            raise box["error"]
        if "path" not in box:
            raise MissingTake(f"recording '{name}' did not come back")
        # Where the notes landed in the take, from the engine (take_events.py): one more than
        # 20 ms from its plan stops the run here, with the test, the take, plan and place.
        from . import capture
        if self._late:
            raise take_events.TakeTimingError(f"{self.test or '?'}, take {name}: " + "; ".join(self._late))
        events = take_events.fetch(capture.get_run_id(name), capture.WAV_DIR, name)
        print(f"    {take_events.check_take(self.test or '?', name, planned, events, moved_s=self.moved_s)}", flush=True)
        if stood := take_events.stood_still(events):
            print(f"    {name}: {stood}", flush=True)

    def at(self, started: float, offset_s: float) -> None:
        """Wait until `offset_s` after `started`; notes played next are planned there."""
        delay = started + offset_s - time.time()
        if delay > 0:
            time.sleep(delay)
        self._waited_for = float(offset_s)


@dataclass
class Check:
    name: str
    gate: str
    play: Callable[[Rig], None] | None = None
    judge: Callable[[Takes], list[Reading | NotMeasured]] | None = None
    takes: tuple[str, ...] = ()
    # (why, issue): the engine does not do this yet.
    not_built: tuple[str, int | None] | None = None
    # Why the loop cannot answer this check's question (a noise floor below the
    # converter's, a bit-exact comparison); "": it can, and the copy is judged.
    not_over_the_loop: str = ""
    about: str = ""
    extra: dict = field(default_factory=dict)


def _judged(check: Check, takes: Takes) -> dict:
    try:
        readings = check.judge(takes)
    except NotApplicable as why:
        return not_applicable(check.name, check.gate, str(why))
    return judge(check.name, check.gate, readings, health_issues=takes.health_issues)


def run_checks(adapter, calibration: dict, checks: list[Check], *, test_filter: set[str] | None = None,
               prepare: Callable[[Rig], None] | None = None) -> list[dict]:
    """Run the checks (those named in `test_filter`, or all) and judge them on each path there is."""
    known = {check.name for check in checks}
    if test_filter:
        unknown = sorted(set(test_filter) - known)
        if unknown:
            raise ValueError(f"no such test: {', '.join(unknown)} (there are: {', '.join(sorted(known))})")
    chosen = [check for check in checks if not test_filter or check.name in test_filter]
    rig = Rig(adapter)
    results: list[dict] = []
    played: list[tuple[Check, dict]] = []

    for index, check in enumerate(chosen, 1):
        print(f"\n  [{index}/{len(chosen)}] {check.name}" + (f": {check.about}" if check.about else ""), flush=True)
        if check.not_built is not None:
            why, issue = check.not_built
            result = not_built(check.name, check.gate, why, issue)
            print(f"    {result['detail']}")
            results.append(result)
            continue
        adapter.reset()
        rig.test = check.name
        if prepare is not None:
            prepare(rig)
        try:
            check.play(rig)
        finally:
            adapter.ws_send(json.dumps({"cmd": "midi_panic"}))
        try:
            result = _judged(check, Takes(INTERNAL, calibration))
        except MissingTake as missing:
            result = no_verdict(check.name, check.gate, str(missing))
        result["internal_score"] = result["objective_score"]
        result["internal_detail"] = result["detail"]
        print(f"    {result['objective_score']:g}  {result['detail']}", flush=True)
        results.append(result)
        if check.not_over_the_loop:
            result["not_over_the_loop"] = check.not_over_the_loop
        if "not_run" not in result:
            played.append((check, result))

    # The same judgement on the copies that came back through the UR22,
    # after all of them are on disk.
    from .ur22 import get_ur22_start_time
    if played and get_ur22_start_time() is not None:
        for check, result in played:
            if check.not_over_the_loop:
                continue
            try:
                analog = _judged(check, Takes(UR22, calibration))
            except MissingTake as missing:
                result["ur22_score"] = None
                result["ur22_passed"] = False
                result["ur22_detail"] = str(missing)
                continue
            result["ur22_score"] = analog["objective_score"]
            result["ur22_passed"] = analog["passed"]
            result["ur22_detail"] = analog["detail"]
            result["ur22_readings"] = analog["readings"]
            print(f"    UR22 {check.name}: {analog['objective_score']:g}  {analog['detail']}", flush=True)
    return results


def recording_map(checks: list[Check]) -> dict[str, list[str]]:
    """Which recordings stand for which test (what the run compares with their UR22 copies)."""
    return {check.name: list(check.takes) for check in checks if check.takes and check.not_built is None}
