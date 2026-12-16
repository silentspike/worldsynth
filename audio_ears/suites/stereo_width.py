"""Stereo width test suite — what the width control of the engine does.

All tests drive engine parameter 74 (Stereo Width), an offset around unity:
-1 is mono, 0 leaves the signal as it is, +1 doubles the side signal.

  1-Mono      at -1 nothing is left of the side signal
  2-Half      at -0.5 the side signal is half of what it was
  3-Wide      at +1 the side signal is twice what it was
  4-MonoSum   the sum of both channels is the same at every width
  5-KnobRide  the width can be turned without steps
  6-Jump      a jump from one end to the other does not click

The source is a sine on the left channel alone: mid and side signal are
then equal, so the ratio of the two is the width itself. The limits follow
from what the stage is (mid/side, the mid untouched, the width gliding over
8 ms): they are not what a run happened to measure.

Every quantity is measured twice: on the capture of the engine and on what
came back through the UR22 loopback (`score_ur22_semantic`). The two inputs
of an interface are never matched exactly, and an unequal pair turns part of
the mid signal into side signal; each path therefore measures its own
balance first, on a recording of the same sine in the centre, and corrects
the right channel by it.
"""
import threading
import time

import numpy as np

from ..core.capture import record_raw, load_capture
from ..core import reference_take
from ..core.transport import TransportAdapter
from ..core.reading import TARGET
from .chorus_flanger_phaser import _note_hz, _rms_db, _steady, far_energy_db

_RECORDING_MAP: dict[str, list[str]] = {}

SINE = 0
NOTE = 83  # B5, 987.8 Hz

RECORDINGS: dict[str, list[str]] = {
    "1-Mono": ["ste_centre", "ste_plain", "ste_mono"],
    "2-Half": ["ste_centre", "ste_plain", "ste_half"],
    "3-Wide": ["ste_centre", "ste_plain", "ste_wide"],
    "4-MonoSum": ["ste_centre", "ste_plain", "ste_mono", "ste_half", "ste_wide"],
    "5-KnobRide": ["ste_static", "ste_ride"],
    "6-Jump": ["ste_static", "ste_jump"],
}


def get_result_recording_map() -> dict[str, list[str]]:
    return dict(_RECORDING_MAP)


def channel_balance(left: np.ndarray, right: np.ndarray) -> float:
    """Gain of the right channel against the left, from a source in the centre."""
    l = float(np.sqrt(np.mean(np.square(left, dtype=np.float64))))
    r = float(np.sqrt(np.mean(np.square(right, dtype=np.float64))))
    return r / l if l > 0 else 1.0


def side_over_mid(left: np.ndarray, right: np.ndarray) -> float:
    """Level of the side signal against the mid signal, as a factor."""
    mid = (left + right) * 0.5
    side = (left - right) * 0.5
    mid_rms = float(np.sqrt(np.mean(np.square(mid))))
    side_rms = float(np.sqrt(np.mean(np.square(side))))
    return side_rms / mid_rms if mid_rms > 0 else float("inf")


def _judge(load) -> list[dict]:
    """Measure and score all tests on one path.

    `load(name)` returns (left, right, sample_rate) of a recording, or None
    when that path has no such recording; a test without its recordings is
    left out.
    """
    judged: list[dict] = []

    def add(name: str, score: float, detail: str, **values):
        judged.append({"name": name, "objective_score": score, "passed": score >= TARGET,
                       "detail": detail, "gate": "quality", **values})

    centre, plain = load("ste_centre"), load("ste_plain")
    if centre is not None and plain is not None:
        centre_l, centre_r, sr = centre
        balance = channel_balance(_steady(centre_l, sr), _steady(centre_r, sr))

        def balanced(recording):
            left, right, rate = recording
            return _steady(left, rate), _steady(right, rate) / balance

        plain_l, plain_r = balanced(plain)
        plain_width = side_over_mid(plain_l, plain_r)
        plain_sum_db = _rms_db(plain_l + plain_r)

        def width_of(name: str):
            recording = load(name)
            if recording is None:
                return None
            left, right = balanced(recording)
            return side_over_mid(left, right) / plain_width, _rms_db(left + right) - plain_sum_db

        mono = width_of("ste_mono")
        if mono is not None:
            width, _ = mono
            # 0.03 is 30 dB below the side signal that was there.
            score = 10 if width <= 0.03 else 7 if width <= 0.1 else 3
            add("1-Mono", score, f"side signal x{width:.4f} of the plain one (balance {20 * np.log10(balance):+.2f}dB)",
                width_factor=float(width), channel_balance_db=float(20 * np.log10(balance)))

        for name, recording, target in (("2-Half", "ste_half", 0.5), ("3-Wide", "ste_wide", 2.0)):
            measured = width_of(recording)
            if measured is None:
                continue
            width, _ = measured
            off = abs(width / target - 1.0)
            score = 10 if off <= 0.05 else 7 if off <= 0.15 else 3
            add(name, score, f"side signal x{width:.3f} of the plain one (should be x{target:g})",
                width_factor=float(width), width_target=target)

        sums = {name: width_of(name) for name in ("ste_mono", "ste_half", "ste_wide")}
        if all(value is not None for value in sums.values()):
            worst = max(abs(value[1]) for value in sums.values())
            score = 10 if worst <= 0.3 else 7 if worst <= 1.0 else 3
            detail = " ".join(f"{name[4:]} {value[1]:+.2f}dB" for name, value in sums.items())
            add("4-MonoSum", score, f"sum of the channels against plain: {detail}", mono_sum_worst_db=float(worst))

    tone_hz = _note_hz(NOTE)
    static = load("ste_static")
    if static is not None:
        left, _, sr = static
        far_static = far_energy_db(_steady(left, sr), sr, tone_hz)
        rest = _steady(left, sr), sr

        for name, recording, label in (("5-KnobRide", "ste_ride", "far_ride_db"),
                                       ("6-Jump", "ste_jump", "far_jump_db")):
            moved = load(recording)
            if moved is None:
                continue
            left, _, sr = moved
            blind = reference_take.blind([rest], (_steady(left, sr), sr), tone_hz, far_static)
            if blind:
                judged.append(reference_take.not_judged(name, blind))
                continue
            far = far_energy_db(_steady(left, sr), sr, tone_hz)
            add(name, reference_take.moved_score(far, far_static), f"far energy {far:.1f}dB (steady {far_static:.1f}dB)",
                **{"far_static_db": far_static, label: far})

    return judged


def score_ur22_semantic(results: list[dict], calibration: dict) -> None:
    """Judge the loopback recordings by the same measurements as the captures.

    The runner has already checked that each loopback recording is the
    capture (level, position, added clicks). The lower of the two scores
    stands.
    """
    from ..core.capture import load_ur22_segment

    def load(name: str):
        return load_ur22_segment(name, calibration=calibration)

    by_name = {result.get("name"): result for result in results}
    for judged in _judge(load):
        result = by_name.get(judged["name"])
        if result is None:
            continue
        verify = result.get("ur22_verify_score")
        score = float(judged["objective_score"])
        if verify is not None:
            score = min(score, float(verify))
        result["ur22_score"] = round(score, 1)
        result["ur22_detail"] = judged["detail"] + (
            f" | capture match {float(verify):.1f}" if verify is not None else "")
        result["ur22_semantic"] = True


def run_stereo_width_suite(adapter: TransportAdapter, calibration: dict) -> list[dict]:
    """Run the stereo width tests."""
    fixture = adapter.fixture
    ws_send = adapter.ws_send
    _RECORDING_MAP.clear()
    _RECORDING_MAP.update(RECORDINGS)
    captures: dict[str, tuple] = {}

    width_id = fixture.get("fx_stereo_width", 74)
    pan_id = fixture.get("osc1_pan", 14)

    def sp(param_id, value):
        adapter.set_param(param_id, value)

    def flush():
        flush_ui = getattr(adapter, "flush_ui", None)
        if callable(flush_ui):
            flush_ui()
        time.sleep(0.05)

    def record(name: str, duration_s: float = 3.0, during=None):
        """Hold the note and record it in stereo. `during(t0)` runs meanwhile."""
        flush()
        adapter.note_on(NOTE, 100)
        time.sleep(0.5)  # attack, and the width has arrived
        box: dict = {}
        thread = threading.Thread(target=lambda: box.update(path=record_raw(ws_send, name, duration_s)))
        started = time.time()
        thread.start()
        if during is not None:
            during(started)
        thread.join()
        adapter.note_off(NOTE)
        time.sleep(0.4)
        captures[name] = load_capture(box["path"])

    adapter.reset()
    sp(fixture.get("osc_engine", 10), SINE)
    sp(fixture.get("osc_level", 13), 1.0)
    sp(28, 1.0)  # filter_bypass: the plain oscillator
    sp(fixture.get("fx_reverb_mix", 61), 0.0)
    sp(fixture.get("fx_delay_mix", 65), 0.0)
    sp(fixture.get("fx_chorus_mix", 68), 0.0)
    sp(fixture.get("fx_distortion_mix", 72), 0.0)

    print("\n  [balance] the sine in the centre: what this path does to the two channels...")
    sp(pan_id, 0.0)
    sp(width_id, 0.0)
    record("ste_centre")

    print("  [1/6] Mono, [2/6] Half, [3/6] Wide, [4/6] Mono sum: the sine on the left alone...")
    sp(pan_id, -1.0)
    for name, width in (("ste_plain", 0.0), ("ste_mono", -1.0), ("ste_half", -0.5), ("ste_wide", 1.0)):
        sp(width_id, width)
        record(name)

    print("  [5/6] Knob ride, [6/6] Jump: the same sine while the width moves...")
    sp(width_id, 0.5)
    record("ste_static", duration_s=4.0)

    def ride(started: float, duration_s: float = 4.0, steps: int = 160):
        for step in range(steps + 1):
            t = step / steps
            sp(width_id, 1.0 - 2.0 * abs(2.0 * t - 1.0))  # +1 -> -1 -> +1
            wait = started + t * duration_s - time.time()
            if wait > 0:
                time.sleep(wait)

    sp(width_id, 1.0)
    record("ste_ride", duration_s=4.0, during=ride)

    def jump(started: float):
        for at, width in ((1.0, -1.0), (2.0, 1.0), (3.0, 0.0)):
            wait = started + at - time.time()
            if wait > 0:
                time.sleep(wait)
            sp(width_id, width)

    sp(width_id, 1.0)
    record("ste_jump", duration_s=4.0, during=jump)
    sp(width_id, 0.0)
    sp(pan_id, 0.0)
    sp(28, 0.0)
    flush()

    results = _judge(captures.get)
    for result in results:
        print(f"    {result['name']:<12} {result['objective_score']:>4.1f}  {result['detail']}")
    total = sum(r["objective_score"] for r in results)
    print(f"\n  Stereo Width Suite: {total:.1f}/{len(RECORDINGS) * 10}")
    return results
