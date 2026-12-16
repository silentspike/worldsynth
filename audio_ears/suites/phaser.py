"""Phaser test suite — what the phaser of the engine does to a sound.

All tests drive engine parameters 75 to 77, 153 and 154 (Phaser Rate, Depth,
Stages, Mix, Feedback). The source is a sine held at one frequency while the
phaser sweeps at 1 Hz: every time a notch passes the tone, its level drops.
How deep, how often and when says nearly everything about a phaser:

  1-Notch        a notch takes the tone out completely
  2-Sweep        the notch passes two other tones exactly when an exponential
                 sweep of 2.5 octaves either way of 800 Hz would bring it there
  3-Stereo       the right channel sweeps a quarter of a cycle behind the left
  4-Stages       six stages have three notches: six dips per cycle, on time
  5-Feedback     with feedback the tone lies as low between the peaks as the
                 closed form says, and the notch is still complete
  6-NeverLouder  with the phaser the tone is never louder than without it
  7-KnobRide     mix, stages and feedback can be turned without steps
  8-OnOff        switching the phaser on and off does not click

Nothing here is what a run happened to measure. Where a dip has to be, and
how low the tone lies in between, comes from the response of the phaser,

    H = 1 - m (1 + k)/2 + m (1 - k²)/2 * A/(1 - k A)

with A the product of its allpass stages at the frequency of the tone, the
sweep at f(t) = 800 Hz * 2^(2.5 d sin(2 pi r t)) (src/dsp/effects/phaser.zig).

Every quantity is measured twice: on the capture of the engine and on what
came back through the UR22 loopback (`score_ur22_semantic`).
"""
import threading
import time

import numpy as np

from ..core.capture import record_raw, load_capture
from ..core import reference_take
from ..core.transport import TransportAdapter
from ..core.reading import TARGET
from .chorus_flanger_phaser import _note_hz, _steady, far_energy_db

_RECORDING_MAP: dict[str, list[str]] = {}

SINE = 0
CENTRE_HZ = 800.0
MAX_SWEEP_OCTAVES = 2.5
MAX_FEEDBACK = 0.9
RATE_HZ = 1.0

TONE_MID = 79   # G5, 784.0 Hz: next to the centre of the sweep
TONE_LOW = 67   # G4, 392.0 Hz
TONE_HIGH = 91  # G6, 1568.0 Hz
TONE_RIDE = 83  # B5, 987.8 Hz

RECORDINGS: dict[str, list[str]] = {
    "1-Notch": ["pha_dry_mid", "pha_mid"],
    "2-Sweep": ["pha_low", "pha_high"],
    "3-Stereo": ["pha_mid"],
    "4-Stages": ["pha_dry_mid", "pha_six"],
    "5-Feedback": ["pha_dry_mid", "pha_feedback"],
    "6-NeverLouder": ["pha_dry_mid", "pha_dry_low", "pha_dry_high", "pha_mid", "pha_low", "pha_high", "pha_six", "pha_feedback"],
    "7-KnobRide": ["pha_static", "pha_ride"],
    "8-OnOff": ["pha_static", "pha_onoff"],
}


def get_result_recording_map() -> dict[str, list[str]]:
    return dict(_RECORDING_MAP)


# ── What the phaser should do ─────────────────────────────────────────

def response(tone_hz: float, lfo, stages: float, depth: float, feedback: float, mix: float, sr: float) -> np.ndarray:
    """Response of one channel to a sine of `tone_hz` with its LFO at `lfo` (-1 to 1)."""
    lfo = np.asarray(lfo, dtype=np.float64)
    sweep_hz = np.minimum(CENTRE_HZ * 2.0 ** (depth * MAX_SWEEP_OCTAVES * lfo), 0.45 * sr)
    a = np.tan(np.pi * sweep_hz / sr - np.pi / 4.0)
    z1 = np.exp(-2j * np.pi * tone_hz / sr)
    allpass = (a + z1) / (1.0 + a * z1)
    chain = np.ones_like(allpass)
    for stage in range(int(np.ceil(stages))):
        part = min(max(stages - stage, 0.0), 1.0)
        share = part * part * (3.0 - 2.0 * part)  # a stage comes in on an S-curve
        chain = chain * (1.0 - share + share * allpass)
    k = feedback * MAX_FEEDBACK
    return 1.0 - 0.5 * mix * (1.0 + k) + 0.5 * mix * (1.0 - k * k) * chain / (1.0 - k * chain)


def level_over_cycle(tone_hz: float, stages: float, feedback: float, sr: float, channel: int = 0,
                     depth: float = 1.0, points: int = 20000) -> np.ndarray:
    """Level in dB over one cycle of the LFO, in `points` equal steps of time.

    The left channel (0) starts its cycle at zero going up; the right (1) is
    a quarter of a cycle behind.
    """
    phase = np.arange(points) / points
    lfo = np.sin(2.0 * np.pi * (phase - 0.25 * channel))
    return 20.0 * np.log10(np.abs(response(tone_hz, lfo, stages, depth, feedback, 1.0, sr)) + 1e-12)


def dips_in(level_db: np.ndarray, below_db: float, apart: int) -> np.ndarray:
    """Indices of the local minima below `below_db`, the lowest within `apart` samples."""
    lower = level_db < below_db
    candidates = np.flatnonzero(lower[1:-1] & (level_db[1:-1] <= level_db[:-2]) & (level_db[1:-1] < level_db[2:])) + 1
    chosen: list[int] = []
    for index in candidates[np.argsort(level_db[candidates])]:
        if all(abs(int(index) - other) >= apart for other in chosen):
            chosen.append(int(index))
    return np.array(sorted(chosen), dtype=np.int64)


def expected_dips(tone_hz: float, stages: float, feedback: float, sr: float, channel: int = 0) -> np.ndarray:
    """When in a cycle of the LFO (0 to 1) a notch passes the tone."""
    level = level_over_cycle(tone_hz, stages, feedback, sr, channel)
    # Around once more, so that a dip at the seam is found once.
    wrapped = np.concatenate([level[-200:], level, level[:200]])
    found = dips_in(wrapped, -12.0, 100) - 200
    return np.unique(np.mod(found, len(level))) / len(level)


# ── What a recording shows ────────────────────────────────────────────

def level_curve(signal: np.ndarray, sr: int, tone_hz: float, cycles_s: float = 0.004, hop_s: float = 0.001):
    """RMS level in dB over windows of whole cycles of the tone, and the centre time of each."""
    window = max(1, int(round(round(cycles_s * tone_hz) * sr / tone_hz)))
    hop = max(1, int(hop_s * sr))
    squares = np.concatenate([[0.0], np.cumsum(np.square(signal, dtype=np.float64))])
    starts = np.arange(0, len(signal) - window, hop)
    mean = (squares[starts + window] - squares[starts]) / window
    return 10.0 * np.log10(mean + 1e-30), (starts + window / 2.0) / sr


def measured_dips(signal: np.ndarray, sr: int, tone_hz: float, dry_db: float) -> tuple[np.ndarray, np.ndarray]:
    """Times and depths (dB against dry) of the dips in a recording."""
    level, at = level_curve(signal, sr, tone_hz)
    level = level - dry_db
    found = dips_in(level, -12.0, 25)
    return at[found], level[found]


def timing_error_ms(times_s: np.ndarray, expected: np.ndarray, period_s: float, offset_s: float | None = None):
    """How far the dips lie from where they are expected, at the best start of the cycle.

    Returns (largest distance in ms, the start used). With `offset_s` given
    that start is used as it is: the right channel is measured against the
    cycle the left channel fixed.
    """
    if len(times_s) == 0 or len(expected) == 0:
        return float("inf"), 0.0

    def worst(offset: float) -> float:
        phase = np.mod((times_s - offset) / period_s, 1.0)
        distance = np.abs(phase[:, None] - expected[None, :])
        distance = np.minimum(distance, 1.0 - distance)
        return float(np.max(np.min(distance, axis=1))) * period_s * 1000.0

    if offset_s is not None:
        return worst(offset_s), offset_s
    offsets = np.arange(0.0, period_s, 0.0005)
    errors = np.array([worst(offset) for offset in offsets])
    best = int(np.argmin(errors))
    return float(errors[best]), float(offsets[best])


def _dry_db(recording, tone_hz: float, channel: int = 0) -> float:
    sr = recording[2]
    level, _ = level_curve(_steady(recording[channel], sr), sr, tone_hz)
    return float(np.median(level))


def _pattern(recording, tone_hz: float, dry_db: float, stages: float, feedback: float, channel: int = 0,
             offset_s: float | None = None):
    """Dips of one channel against the expected pattern.

    Returns (timing error in ms, dips per cycle, expected per cycle, deepest dip in dB, start of the cycle).
    """
    signal = recording[channel]
    sr = recording[2]
    times, depths = measured_dips(signal, sr, tone_hz, dry_db)
    expected = expected_dips(tone_hz, stages, feedback, sr, channel)
    period = 1.0 / RATE_HZ
    error, offset = timing_error_ms(times, expected, period, offset_s)
    seconds = len(signal) / sr
    per_cycle = len(times) / (seconds / period) if seconds > 0 else 0.0
    deepest = float(np.min(depths)) if len(depths) else 0.0
    return error, per_cycle, len(expected), deepest, offset


def _timing_score(error_ms: float, per_cycle: float, expected_per_cycle: int) -> int:
    # A recording of four seconds begins and ends somewhere in a cycle: up to
    # one dip may be cut off at either end.
    count_ok = abs(per_cycle - expected_per_cycle) <= 0.5
    if count_ok and error_ms <= 15.0:
        return 10
    if count_ok and error_ms <= 40.0:
        return 7
    return 3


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

    mid_hz, low_hz, high_hz = _note_hz(TONE_MID), _note_hz(TONE_LOW), _note_hz(TONE_HIGH)
    dry_mid = load("pha_dry_mid")
    mid = load("pha_mid")
    dry_mid_db = _dry_db(dry_mid, mid_hz) if dry_mid is not None else None

    if dry_mid_db is not None and mid is not None:
        error, per_cycle, expected, deepest, offset = _pattern(mid, mid_hz, dry_mid_db, 2.0, 0.0)
        # Averaged over the 4 ms it is measured in, a complete notch passing
        # at this speed leaves 38 dB; one that only reaches 90 % leaves 20.
        score = 10 if deepest <= -30.0 else 7 if deepest <= -24.0 else 3
        add("1-Notch", score, f"deepest dip {deepest:.1f}dB below the dry tone", notch_db=deepest)

        # The right channel against the cycle the left channel fixed.
        right_error, right_per_cycle, right_expected, _, _ = _pattern(
            mid, mid_hz, dry_mid_db, 2.0, 0.0, channel=1, offset_s=offset)
        add("3-Stereo", _timing_score(right_error, right_per_cycle, right_expected),
            f"right channel a quarter cycle behind: dips {right_error:.1f}ms off, {right_per_cycle:.1f} per cycle "
            f"(left {error:.1f}ms off)",
            stereo_timing_ms=right_error, left_timing_ms=error)

    low, high = load("pha_low"), load("pha_high")
    dry_low, dry_high = load("pha_dry_low"), load("pha_dry_high")
    if all(item is not None for item in (low, high, dry_low, dry_high)):
        results = [_pattern(low, low_hz, _dry_db(dry_low, low_hz), 2.0, 0.0),
                   _pattern(high, high_hz, _dry_db(dry_high, high_hz), 2.0, 0.0)]
        score = min(_timing_score(error, per_cycle, expected) for error, per_cycle, expected, _, _ in results)
        add("2-Sweep", score,
            f"notch passes {low_hz:.0f}Hz {results[0][0]:.1f}ms and {high_hz:.0f}Hz {results[1][0]:.1f}ms "
            f"from where the sweep puts it",
            sweep_timing_low_ms=results[0][0], sweep_timing_high_ms=results[1][0])

    six = load("pha_six")
    if dry_mid_db is not None and six is not None:
        error, per_cycle, expected, _, _ = _pattern(six, mid_hz, dry_mid_db, 6.0, 0.0)
        add("4-Stages", _timing_score(error, per_cycle, expected),
            f"six stages: {per_cycle:.1f} dips per cycle (should be {expected}), {error:.1f}ms off",
            stages_dips_per_cycle=per_cycle, stages_timing_ms=error)

    feedback = load("pha_feedback")
    if dry_mid_db is not None and feedback is not None:
        left, _, sr = feedback
        level, _ = level_curve(_steady(left, sr), sr, mid_hz)
        median = float(np.median(level)) - dry_mid_db
        expected_median = float(np.median(level_over_cycle(mid_hz, 2.0, 0.8, sr)))
        _, _, _, deepest, _ = _pattern(feedback, mid_hz, dry_mid_db, 2.0, 0.8)
        off = abs(median - expected_median)
        if off <= 1.5 and deepest <= -30.0:
            score = 10
        elif off <= 3.0 and deepest <= -24.0:
            score = 7
        else:
            score = 3
        add("5-Feedback", score,
            f"with feedback the tone lies at {median:.1f}dB for half the time (should be {expected_median:.1f}dB), "
            f"deepest dip {deepest:.1f}dB",
            feedback_median_db=median, feedback_expected_db=expected_median, feedback_notch_db=deepest)

    loudest = None
    for name, tone_hz, dry in (("pha_mid", mid_hz, dry_mid), ("pha_six", mid_hz, dry_mid),
                               ("pha_feedback", mid_hz, dry_mid), ("pha_low", low_hz, dry_low),
                               ("pha_high", high_hz, dry_high)):
        recording = load(name)
        if recording is None or dry is None:
            continue
        for channel in (0, 1):
            level, _ = level_curve(_steady(recording[channel], recording[2]), recording[2], tone_hz, cycles_s=0.02)
            # Each channel against its own dry level: the two inputs of an
            # interface are not matched, and neither need the outputs be.
            over = float(np.max(level)) - _dry_db(dry, tone_hz, channel)
            loudest = over if loudest is None else max(loudest, over)
    if loudest is not None:
        score = 10 if loudest <= 0.3 else 7 if loudest <= 1.0 else 3
        add("6-NeverLouder", score, f"loudest moment {loudest:+.2f}dB against the dry tone", loudest_db=loudest)

    ride_hz = _note_hz(TONE_RIDE)
    static = load("pha_static")
    if static is not None:
        left, right, sr = static
        far_static = far_energy_db(_steady(left + right, sr), sr, ride_hz)
        rest = _steady(left + right, sr), sr

        for name, recording, label in (("7-KnobRide", "pha_ride", "far_ride_db"),
                                       ("8-OnOff", "pha_onoff", "far_onoff_db")):
            moved = load(recording)
            if moved is None:
                continue
            left, right, sr = moved
            blind = reference_take.blind([rest], (_steady(left + right, sr), sr), ride_hz, far_static)
            if blind:
                judged.append(reference_take.not_judged(name, blind))
                continue
            far = far_energy_db(_steady(left + right, sr), sr, ride_hz)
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


def run_phaser_suite(adapter: TransportAdapter, calibration: dict) -> list[dict]:
    """Run the phaser tests."""
    fixture = adapter.fixture
    ws_send = adapter.ws_send
    _RECORDING_MAP.clear()
    _RECORDING_MAP.update(RECORDINGS)
    captures: dict[str, tuple] = {}

    rate_id = fixture.get("fx_phaser_rate", 75)
    depth_id = fixture.get("fx_phaser_depth", 76)
    stages_id = fixture.get("fx_phaser_stages", 77)
    mix_id = fixture.get("fx_phaser_mix", 153)
    feedback_id = fixture.get("fx_phaser_feedback", 154)

    def sp(param_id, value):
        adapter.set_param(param_id, value)

    def flush():
        flush_ui = getattr(adapter, "flush_ui", None)
        if callable(flush_ui):
            flush_ui()
        time.sleep(0.05)

    def phaser(mix: float, stages: float = 2.0, feedback: float = 0.0):
        sp(stages_id, stages)
        sp(feedback_id, feedback)
        sp(mix_id, mix)

    def record(name: str, note: int, duration_s: float = 4.0, during=None):
        """Hold a note and record it in stereo. `during(t0)` runs meanwhile."""
        flush()
        adapter.note_on(note, 100)
        time.sleep(0.5)  # attack, and the phaser has faded in
        box: dict = {}
        thread = threading.Thread(target=lambda: box.update(path=record_raw(ws_send, name, duration_s)))
        started = time.time()
        thread.start()
        if during is not None:
            during(started)
        thread.join()
        adapter.note_off(note)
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
    sp(rate_id, RATE_HZ)
    sp(depth_id, 1.0)

    print("\n  [dry] the three tones without the phaser...")
    phaser(0.0)
    for name, note in (("pha_dry_mid", TONE_MID), ("pha_dry_low", TONE_LOW), ("pha_dry_high", TONE_HIGH)):
        record(name, note, duration_s=1.5)

    print("  [1/8] Notch, [3/8] Stereo: two stages, the notch passing 784 Hz...")
    phaser(1.0)
    record("pha_mid", TONE_MID)

    print("  [2/8] Sweep: the same notch passing 392 Hz and 1568 Hz...")
    record("pha_low", TONE_LOW)
    record("pha_high", TONE_HIGH)

    print("  [4/8] Stages: six stages, three notches...")
    phaser(1.0, stages=6.0)
    record("pha_six", TONE_MID)

    print("  [5/8] Feedback: two stages with feedback...")
    phaser(1.0, stages=2.0, feedback=0.8)
    record("pha_feedback", TONE_MID)

    print("  [7/8] Knob ride, [8/8] On/off: a 988 Hz tone while the knobs move...")
    phaser(1.0, stages=4.0, feedback=0.0)
    record("pha_static", TONE_RIDE)

    def ride(started: float, duration_s: float = 4.0, steps: int = 160):
        for step in range(steps + 1):
            t = step / steps
            knob = 1.0 - abs(2.0 * t - 1.0)  # 0 -> 1 -> 0
            sp(mix_id, 0.3 + 0.7 * knob)
            sp(stages_id, 2.0 + 10.0 * knob)
            sp(feedback_id, 1.6 * knob - 0.8)
            wait = started + t * duration_s - time.time()
            if wait > 0:
                time.sleep(wait)

    record("pha_ride", TONE_RIDE, during=ride)

    def on_off(started: float):
        for at, mix in ((1.0, 0.0), (2.0, 1.0), (3.0, 0.0)):
            wait = started + at - time.time()
            if wait > 0:
                time.sleep(wait)
            sp(mix_id, mix)

    phaser(1.0, stages=4.0, feedback=0.0)
    record("pha_onoff", TONE_RIDE, during=on_off)
    phaser(0.0, stages=4.0, feedback=0.0)
    sp(28, 0.0)
    flush()

    results = _judge(captures.get)
    for result in results:
        print(f"    {result['name']:<14} {result['objective_score']:>4.1f}  {result['detail']}")
    total = sum(r["objective_score"] for r in results)
    print(f"\n  Phaser Suite: {total:.1f}/{len(RECORDINGS) * 10}")
    return results
