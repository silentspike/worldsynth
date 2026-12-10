"""MIDI at its sample (#537): notes sent at equal intervals sound at equal intervals.

  Equal-Intervals  24 notes sent 100 ms apart: the onsets in the recording
                   are 100 ms apart to within half a millisecond.

The standalone handed every MIDI message to the engine at the start of a
block: a note sounded up to a period after it came, so notes sent at equal
intervals sounded up to a period off them (2.7 ms at 128 frames). Now each
message is stamped when it comes and sounds one period later at the same
place. The notes go over the engine's own WebSocket on every path: what is
measured is the engine, not the network or the UI.
"""
import json
import threading
import time

import numpy as np

from ..core.capture import record_raw, load_capture
from ..core.transport import TransportAdapter

_RECORDING_MAP: dict[str, list[str]] = {}
# When each note_on left the sender (perf_counter, s): the reference the
# onsets are held to, so that a sender put aside by the scheduler of the
# host is not counted against the engine.
_SENT: list[float] = []

NAME = "Equal-Intervals"
RECORDING = "midi_timing_equal"
NOTE = 81  # A5, 880 Hz: the first quarter period is 0.28 ms
COUNT = 24
INTERVAL_S = 0.100
HOLD_S = 0.040
LEAD_S = 0.3
RECORD_S = LEAD_S + COUNT * INTERVAL_S + 0.3
# The deviation of the intervals, in ms: a note at the start of its block
# is off by up to a period on every interval (half of them by half a
# period at 100 ms and 128 frames). A host that puts the engine's
# WebSocket thread aside now and then makes single intervals late; those
# are counted (largest) but judged by the share of the intervals.
PASS_MEDIAN_MS = 0.25
PASS_P90_MS = 0.5
TOP_P90_MS = 0.3


# The last part of a wait spent spinning: a sleep wakes up to a millisecond late.
SPIN_S = 0.002


def wait_until(t: float, spin_s: float = SPIN_S) -> None:
    """Until time.perf_counter() reaches `t`: asleep for all but the last
    `spin_s`, spinning for those. Spinning through the whole wait kept a
    core busy for the length of the test, and the engine's WebSocket thread
    waited for a slice of the scheduler when it shared that core (intervals
    0.6 to 0.9 ms off while the median was 0.005 ms)."""
    remaining = t - time.perf_counter() - spin_s
    if remaining > 0:
        time.sleep(remaining)
    while time.perf_counter() < t:
        pass


def get_result_recording_map() -> dict[str, list[str]]:
    return dict(_RECORDING_MAP)


def onsets(signal: np.ndarray, sr: int, threshold: float = 0.1, quiet_s: float = 0.02) -> list[float]:
    """When each note starts (s): the first sample over `threshold` of the
    peak after at least `quiet_s` under it."""
    x = np.abs(np.asarray(signal, dtype=np.float64))
    if x.size == 0:
        return []
    level = threshold * float(np.percentile(x, 99.9))
    above = np.flatnonzero(x > level)
    if above.size == 0:
        return []
    gap = int(quiet_s * sr)
    starts = above[np.concatenate(([True], np.diff(above) > gap))]
    return [float(i) / sr for i in starts]


def judge(load, sent: list[float] | None = None) -> dict:
    """The intervals between the onsets against the intervals the notes were
    sent at (`sent`, or 100 ms where it is not known)."""
    loaded = load(RECORDING)
    if loaded is None:
        return {"name": NAME, "gate": "quality", "objective_score": 0, "passed": False, "detail": "no recording"}
    left, right, sr = loaded
    mono = 0.5 * (np.asarray(left, dtype=np.float64) + np.asarray(right, dtype=np.float64))
    found = onsets(mono, sr)
    if len(found) < COUNT - 1:
        return {"name": NAME, "gate": "quality", "objective_score": 0, "passed": False,
                "detail": f"{len(found)} onsets of {COUNT} notes"}
    if sent is not None and len(sent) == len(found):
        reference = np.diff(sent)
        against = "the intervals they were sent at"
    else:
        reference = INTERVAL_S
        against = "100 ms"
    deviations_ms = (np.diff(found) - reference) * 1000.0
    off = np.abs(deviations_ms)
    median = float(np.median(off))
    p90 = float(np.percentile(off, 90))
    largest = ", ".join(f"{d:+.3f}" for d in sorted(deviations_ms, key=abs, reverse=True)[:3])
    ok = median <= PASS_MEDIAN_MS and p90 <= PASS_P90_MS and len(found) == COUNT
    score = 10 if ok and p90 <= TOP_P90_MS else 9 if ok else 3
    return {"name": NAME, "gate": "quality", "objective_score": score, "passed": ok,
            "detail": f"{len(found)} of {COUNT} onsets, intervals off {against}: median {median:.3f} ms, "
                      f"P90 {p90:.3f} ms (pass <= {PASS_MEDIAN_MS} / {PASS_P90_MS}); largest {largest}"}


def score_ur22_semantic(results: list[dict], calibration: dict) -> None:
    """The intervals on the loopback as on the capture; the lower score stands."""
    from ..core.capture import load_ur22_segment
    judged = judge(lambda name: load_ur22_segment(name, calibration=calibration), list(_SENT))
    for result in results:
        if result.get("name") != NAME:
            continue
        score = float(judged["objective_score"])
        verify = result.get("ur22_verify_score")
        if verify is not None:
            score = min(score, float(verify))
        result["ur22_score"] = round(score, 1)
        result["ur22_detail"] = judged["detail"]
        result["ur22_semantic"] = True


def run_midi_timing_suite(adapter: TransportAdapter, calibration: dict) -> list[dict]:
    """Send the notes at equal intervals while the engine records, and judge the onsets."""
    fixture = adapter.fixture
    ws_send = adapter.ws_send
    _RECORDING_MAP.clear()
    _SENT.clear()

    def sp(name_or_id, value):
        adapter.set_param(name_or_id, value)

    def note(cmd: str, velocity: int) -> None:
        ws_send(json.dumps({"cmd": cmd, "id": NOTE, "val": velocity}))

    adapter.reset()
    sp(fixture.get("osc_engine", 10), 0)  # sine
    sp(fixture.get("osc_level", 13), 1.0)
    sp(28, 1.0)  # filter_bypass
    sp(fixture.get("env_attack", 40), 0.001)
    sp(fixture.get("env_sustain", 42), 1.0)
    sp(fixture.get("env_release", 43), 0.005)
    sp(fixture.get("master_volume", 5), 0.5)
    time.sleep(0.2)

    print(f"\n  [1/1] {NAME}: {COUNT} notes {INTERVAL_S * 1000:.0f} ms apart...")
    box: dict = {}
    recorder = threading.Thread(target=lambda: box.update(path=record_raw(ws_send, RECORDING, RECORD_S)))
    recorder.start()
    start = time.perf_counter() + LEAD_S
    for k in range(COUNT):
        on_at = start + k * INTERVAL_S
        wait_until(on_at)
        note("note_on", 100)
        _SENT.append(time.perf_counter())
        wait_until(on_at + HOLD_S)
        note("note_off", 0)
    recorder.join()
    _RECORDING_MAP[NAME] = [RECORDING]
    path = box.get("path")
    loaded = load_capture(path) if path is not None and path.exists() else None
    result = judge(lambda name: loaded, list(_SENT))
    print(f"    {result['detail']}")
    return [result]
