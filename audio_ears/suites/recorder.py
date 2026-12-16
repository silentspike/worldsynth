"""The mod recorder and the tempo, on the running engine.

  Once        a gesture on the level (Macro 1 to the level): the level follows it and holds its end
  Loop        in a loop the level comes round with the length of the gesture, and the way back does not click
  Tempo       a loop of two beats lasts a second at 120 and half a second at 240
  Key         with "key start" a key starts the gesture again
  Synced-LFO  at 90 beats a minute a synced LFO swings one and a half times a second

Until WP-497 the REC panel of the UI drew "the last parameter" and sent
nothing the engine knew, and nothing could set the tempo of the engine: it
ran at 120.
"""
import threading
import time

import numpy as np
from scipy.signal import hilbert

from ..core.capture import record_raw, load_capture
from ..core.transport import TransportAdapter
from ..core.reading import TARGET

_RECORDING_MAP: dict[str, list[str]] = {}

SINE = 0
NOTE = 84  # 1047 Hz: the level is read within a few milliseconds
PARAM_REC_PLAY, PARAM_REC_LOOP, PARAM_REC_LENGTH = 123, 124, 125
PARAM_TEMPO, PARAM_REC_BEATS, PARAM_REC_TRIGGER = 126, 127, 128
PARAM_LFO2_RATE, PARAM_LFO2_DEPTH, PARAM_LFO2_SYNC = 131, 132, 133
PARAM_MACRO_1 = 250
REC_BASE, REC_KNOTS = 464, 66
MATRIX_SLOT_0 = 220  # source, target, amount
SOURCE_LFO_2, SOURCE_MACRO_1 = 1, 6
TARGET_LEVEL = 3
# The matrix moves the level of a voice by its amount: with -0.8, Macro 1 at 1
# takes the level to this part of what it is at 0.
LEVEL_AMOUNT = -0.8
FLOOR = 0.2
# The way back to the beginning of a loop takes this long in the engine.
SEAM_S = 0.030

# name: recording, its length, when the move happens, the gesture (corners: when, Macro 1) and its length
TESTS = {
    "Once": dict(recording="rec_once", record_s=2.8, move_at_s=1.0, length_s=1.0,
                 corners=((0.0, 0.0), (0.2, 0.0), (0.8, 1.0), (1.0, 1.0))),
    "Loop": dict(recording="rec_loop", record_s=3.0, move_at_s=0.5, length_s=0.5,
                 corners=((0.0, 0.0), (1.0, 1.0))),
    "Tempo": dict(recording="rec_tempo", record_s=5.4, move_at_s=2.7, length_s=1.3, beats=2,
                  corners=((0.0, 0.0), (1.0, 1.0))),
    "Key": dict(recording="rec_key", record_s=3.0, move_at_s=1.2, length_s=0.6,
                corners=((0.0, 0.0), (1.0, 1.0))),
    "Synced-LFO": dict(recording="rec_synced_lfo", record_s=4.4, move_at_s=0.0, tempo=90.0),
}
RECORDINGS = {name: spec["recording"] for name, spec in TESTS.items()}


def get_result_recording_map() -> dict[str, list[str]]:
    return dict(_RECORDING_MAP)


# ── measurements ─────────────────────────────────────────────────────

def level_of(signal: np.ndarray, sr: int, smooth_s: float = 0.003) -> np.ndarray:
    """The level of a tone over time: its envelope, smoothed over a few of its cycles."""
    envelope = np.abs(hilbert(np.asarray(signal, dtype=np.float64)))
    width = max(1, int(smooth_s * sr))
    return np.convolve(envelope, np.ones(width) / width, mode="same")


def gesture_at(corners, phase: np.ndarray) -> np.ndarray:
    """Macro 1 of a gesture at the phases (0 to 1): straight lines between its corners."""
    when = np.array([corner[0] for corner in corners], dtype=np.float64)
    value = np.array([corner[1] for corner in corners], dtype=np.float64)
    return np.interp(np.clip(phase, 0.0, 1.0), when, value)


def level_for(macro: np.ndarray) -> np.ndarray:
    """The level (1 = full) the matrix gives for Macro 1."""
    return 1.0 - (1.0 - FLOOR) * macro


def rises(level: np.ndarray, sr: int, start_s: float, end_s: float) -> np.ndarray:
    """When the level comes up through the middle of its swing, in seconds."""
    piece = level[int(start_s * sr): int(end_s * sr)]
    if len(piece) < 10 or piece.max() <= 0.0:
        return np.array([])
    middle = 0.5 * (piece.max() + piece.min())
    at = np.nonzero((piece[:-1] <= middle) & (piece[1:] > middle))[0] / sr + start_s
    if len(at) == 0:
        return at
    # One rise for each time up: ripples around the middle count once.
    return at[np.concatenate(([True], np.diff(at) > 0.05))]


def period_score(off_s: float) -> int:
    return 10 if off_s <= 0.0015 else 9 if off_s <= 0.003 else 8 if off_s <= 0.006 else 5 if off_s <= 0.02 else 0


def judge_one(name: str, signal: np.ndarray, sr: int) -> dict:
    spec = TESTS[name]
    result = {"name": name, "gate": "quality"}
    level = level_of(signal, sr)
    move = spec["move_at_s"]
    end = spec["record_s"]
    if level[int(0.1 * sr): -int(0.1 * sr)].max() <= 1e-5:
        return {**result, "objective_score": 0, "passed": False, "detail": "no tone"}

    if name == "Once":
        full = float(np.median(level[int(0.3 * sr): int((move - 0.1) * sr)]))
        if full <= 0.0:
            return {**result, "objective_score": 0, "passed": False, "detail": "no tone before the gesture"}
        heard = level / full
        length = spec["length_s"]
        # The gesture starts when PLAY arrives: find that moment (to the millisecond) by the best fit.
        best = (np.inf, move)
        for start in np.arange(move - 0.05, move + 0.3, 0.001):
            at = np.arange(int(start * sr), min(int((start + length + 0.2) * sr), len(heard) - 1), max(1, sr // 500))
            asked = level_for(gesture_at(spec["corners"], (at / sr - start) / length))
            off = float(np.mean(np.abs(heard[at] - asked)))
            if off < best[0]:
                best = (off, start)
        start = best[1]
        at = np.arange(int(start * sr), min(int((start + length + 0.2) * sr), len(heard) - 1), max(1, sr // 500))
        asked = level_for(gesture_at(spec["corners"], (at / sr - start) / length))
        worst = float(np.max(np.abs(heard[at] - asked)))
        held = float(np.median(heard[int((end - 0.4) * sr): int((end - 0.1) * sr)]))
        off = max(worst, abs(held - FLOOR))
        score = 10 if off <= 0.03 else 9 if off <= 0.05 else 8 if off <= 0.08 else 5 if off <= 0.15 else 0
        return {**result, "objective_score": score, "passed": score >= TARGET, "worst_off": worst, "held": held,
                "detail": f"the level follows the gesture within {100 * worst:.1f} % of the full level and holds {held:.3f} at its end ({FLOOR:.3f} asked)"}

    if name == "Loop":
        length = spec["length_s"]
        times = rises(level, sr, move + 0.3, end - 0.1)
        if len(times) < 3:
            return {**result, "objective_score": 0, "passed": False, "detail": "the level does not come round"}
        period = float(np.median(np.diff(times)))
        heard = level / level[int((move + 0.3) * sr): int((end - 0.1) * sr)].max()
        piece = heard[int((move + 0.3) * sr): int((end - 0.1) * sr)]
        low = float(piece.min())
        # The way back: the most the level rises within 5 ms. Over 30 ms it is
        # at most pi/2 * swing * 5/30 = 0.21 of the full level; a jump is the whole swing.
        step = int(0.005 * sr)
        steepest = float(np.max(piece[step:] - piece[:-step]))
        score = period_score(abs(period - length))
        if steepest > 0.3:
            score = min(score, 5 if steepest <= 0.45 else 0)
        if low > FLOOR + 0.06:
            score = min(score, 5)
        return {**result, "objective_score": score, "passed": score >= TARGET, "period_s": period, "steepest": steepest,
                "detail": f"the level comes round every {period * 1000:.1f} ms ({length * 1000:.0f} asked), goes down to {low:.3f} and comes back by at most {steepest:.3f} of the full level in 5 ms"}

    if name == "Tempo":
        beat_s = 60.0 / 120.0
        before = rises(level, sr, 0.2, move - 0.05)
        after = rises(level, sr, move + 0.6, end - 0.1)
        if len(before) < 2 or len(after) < 3:
            return {**result, "objective_score": 0, "passed": False,
                    "detail": f"the level does not come round ({len(before)} times before the tempo changes, {len(after)} after)"}
        slow, fast = float(np.median(np.diff(before))), float(np.median(np.diff(after)))
        asked_slow, asked_fast = spec["beats"] * beat_s, spec["beats"] * beat_s / 2.0
        score = min(period_score(abs(slow - asked_slow)), period_score(abs(fast - asked_fast)))
        return {**result, "objective_score": score, "passed": score >= TARGET, "period_120": slow, "period_240": fast,
                "detail": f"two beats: {slow * 1000:.1f} ms at 120 ({asked_slow * 1000:.0f} asked), {fast * 1000:.1f} ms at 240 ({asked_fast * 1000:.0f} asked)"}

    if name == "Key":
        top = float(level[int(move * sr): int((move + 0.5) * sr)].max())
        if top <= 0.0:
            return {**result, "objective_score": 0, "passed": False, "detail": "no tone after the key"}
        before = float(np.median(level[int((move - 0.4) * sr): int((move - 0.1) * sr)])) / top
        after = float(np.median(level[int((end - 0.4) * sr): int((end - 0.1) * sr)])) / top
        off = max(abs(before - FLOOR), abs(after - FLOOR))
        score = 10 if off <= 0.02 else 9 if off <= 0.03 else 8 if off <= 0.05 else 5 if off <= 0.1 else 0
        return {**result, "objective_score": score, "passed": score >= TARGET, "before": before, "after": after,
                "detail": f"at its end the level is {before:.3f} of the full level; a key takes it up to the full level, and it falls to {after:.3f} again ({FLOOR:.3f} asked)"}

    if name == "Synced-LFO":
        times = rises(level, sr, 0.5, end - 0.1)
        if len(times) < 3:
            return {**result, "objective_score": 0, "passed": False, "detail": "the level does not swing"}
        period = float(np.median(np.diff(times)))
        asked = 60.0 / spec["tempo"]
        score = period_score(abs(period - asked))
        return {**result, "objective_score": score, "passed": score >= TARGET, "period_s": period,
                "detail": f"a synced LFO at {spec['tempo']:.0f} beats a minute: a swing every {period * 1000:.1f} ms ({asked * 1000:.1f} asked)"}

    return {**result, "objective_score": 0, "passed": False, "detail": "unknown test"}


def judge(load) -> list[dict]:
    results = []
    for name, recording in RECORDINGS.items():
        loaded = load(recording)
        if loaded is None:
            results.append({"name": name, "gate": "quality", "objective_score": 0, "passed": False, "detail": "no recording"})
            continue
        left, right, sr = loaded
        results.append(judge_one(name, 0.5 * (np.asarray(left, dtype=np.float64) + np.asarray(right, dtype=np.float64)), sr))
    return results


def score_ur22_semantic(results: list[dict], calibration: dict) -> None:
    """Judge the loopback recordings by the same measurements as the captures; the lower score stands."""
    from ..core.capture import load_ur22_segment

    def load(name: str):
        return load_ur22_segment(name, calibration=calibration)

    by_name = {result.get("name"): result for result in results}
    for judged in judge(load):
        result = by_name.get(judged["name"])
        if result is None:
            continue
        verify = result.get("ur22_verify_score")
        score = float(judged["objective_score"])
        if verify is not None:
            score = min(score, float(verify))
        result["ur22_score"] = round(score, 1)
        result["ur22_detail"] = judged["detail"]
        result["ur22_semantic"] = True


def run_recorder_suite(adapter: TransportAdapter, calibration: dict) -> list[dict]:
    """Run the tests of the mod recorder and of the tempo."""
    fixture = adapter.fixture
    ws_send = adapter.ws_send
    _RECORDING_MAP.clear()
    _RECORDING_MAP.update({name: [recording] for name, recording in RECORDINGS.items()})
    captures: dict[str, tuple] = {}

    def sp(param_id, value):
        adapter.set_param(param_id, value)

    def slot(source: int, target: int, amount: float):
        sp(MATRIX_SLOT_0, source)
        sp(MATRIX_SLOT_0 + 1, target)
        sp(MATRIX_SLOT_0 + 2, amount)

    def gesture(corners):
        """The corners into the engine: (when, Macro 1, Macro 2); what is left over stands at the end."""
        for knot in range(REC_KNOTS):
            when, value = corners[knot] if knot < len(corners) else (1.0, corners[-1][1])
            for field, number in enumerate((when, value, 0.0)):
                sp(REC_BASE + 3 * knot + field, number)

    def record(name: str, move, note_held: bool = True) -> None:
        """Hold the note, record, and call `move` when the test says so."""
        spec = TESTS[name]
        if note_held:
            adapter.note_on(NOTE, 100)
            time.sleep(0.3)
        box: dict = {}
        recorder = threading.Thread(target=lambda: box.update(path=record_raw(ws_send, spec["recording"], spec["record_s"])))
        started = time.time()
        recorder.start()
        time.sleep(max(0.0, started + spec["move_at_s"] - time.time()))
        move()
        recorder.join()
        adapter.note_off(NOTE)
        time.sleep(0.3)
        captures[spec["recording"]] = load_capture(box["path"])

    def plain_sine():
        adapter.reset()
        sp(fixture.get("osc_engine", 10), SINE)
        sp(fixture.get("osc_level", 13), 1.0)
        sp(28, 1.0)  # filter_bypass
        sp(fixture.get("env_attack", 40), 0.005)
        sp(fixture.get("env_sustain", 42), 1.0)
        sp(fixture.get("env_release", 43), 0.005)
        sp(fixture.get("master_volume", 5), 0.5)
        sp(PARAM_MACRO_1, 0.0)
        for param_id in (PARAM_REC_PLAY, PARAM_REC_LOOP, PARAM_REC_BEATS, PARAM_REC_TRIGGER):
            sp(param_id, 0.0)
        sp(PARAM_TEMPO, 120.0)
        time.sleep(0.1)

    total = len(TESTS)
    print(f"\n  [1/{total}] Once...")
    plain_sine()
    slot(SOURCE_MACRO_1, TARGET_LEVEL, LEVEL_AMOUNT)
    gesture(TESTS["Once"]["corners"])
    sp(PARAM_REC_LENGTH, TESTS["Once"]["length_s"])
    time.sleep(0.1)
    record("Once", lambda: sp(PARAM_REC_PLAY, 1.0))
    sp(PARAM_REC_PLAY, 0.0)

    print(f"\n  [2/{total}] Loop...")
    gesture(TESTS["Loop"]["corners"])
    sp(PARAM_REC_LENGTH, TESTS["Loop"]["length_s"])
    sp(PARAM_REC_LOOP, 1.0)
    time.sleep(0.1)
    record("Loop", lambda: sp(PARAM_REC_PLAY, 1.0))
    sp(PARAM_REC_PLAY, 0.0)

    print(f"\n  [3/{total}] Tempo...")
    sp(PARAM_REC_LENGTH, TESTS["Tempo"]["length_s"])
    sp(PARAM_REC_BEATS, TESTS["Tempo"]["beats"])
    sp(PARAM_REC_PLAY, 1.0)
    time.sleep(0.1)
    record("Tempo", lambda: sp(PARAM_TEMPO, 240.0))
    sp(PARAM_REC_PLAY, 0.0)
    sp(PARAM_REC_BEATS, 0.0)
    sp(PARAM_TEMPO, 120.0)

    print(f"\n  [4/{total}] Key...")
    sp(PARAM_REC_LOOP, 0.0)
    sp(PARAM_REC_LENGTH, TESTS["Key"]["length_s"])
    sp(PARAM_REC_TRIGGER, 1.0)
    time.sleep(0.1)
    adapter.note_on(NOTE, 100)
    time.sleep(0.2)
    sp(PARAM_REC_PLAY, 1.0)
    time.sleep(TESTS["Key"]["length_s"] + 0.3)  # it has played once and holds its end

    def strike():
        adapter.note_off(NOTE)
        time.sleep(0.05)
        adapter.note_on(NOTE, 100)

    record("Key", strike, note_held=False)
    sp(PARAM_REC_PLAY, 0.0)
    sp(PARAM_REC_TRIGGER, 0.0)
    sp(PARAM_REC_LENGTH, 0.0)
    slot(0, 0, 0.0)

    print(f"\n  [5/{total}] Synced-LFO...")
    plain_sine()
    sp(PARAM_TEMPO, TESTS["Synced-LFO"]["tempo"])
    sp(PARAM_LFO2_RATE, 4.0)
    sp(PARAM_LFO2_DEPTH, 1.0)
    sp(PARAM_LFO2_SYNC, 1.0)
    slot(SOURCE_LFO_2, TARGET_LEVEL, 0.5)
    time.sleep(0.1)
    record("Synced-LFO", lambda: None)
    slot(0, 0, 0.0)
    sp(PARAM_LFO2_SYNC, 0.0)
    sp(PARAM_LFO2_DEPTH, 0.0)
    sp(PARAM_LFO2_RATE, 1.0)
    sp(PARAM_TEMPO, 120.0)
    adapter.reset()

    results = judge(lambda recording: captures.get(recording))
    for result in results:
        print(f"    {result['name']:<12} {result['objective_score']:>4}  {result['detail']}")
    passed = sum(1 for result in results if result["passed"])
    print(f"\n  ═══ MOD RECORDER AND TEMPO: {passed}/{len(results)} passed ═══")
    return results
