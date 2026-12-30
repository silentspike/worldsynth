"""The MSEGs and the step sequencer (#540): what they play, measured in what comes out.

An MSEG is routed through the matrix to the pitch of a sine. Its shape then
is the pitch: the instantaneous frequency (the analytic signal's phase)
gives it to a few cents, and the shape is held to mseg.zig's own curve
(value_at, unit_curve) point by point: the bend family, the S, the hold,
the sustain, the loop, the release from where the key was let go, and the
length in the tempo.

The sequencer plays short notes on a sine (the envelope falls to nothing
within a step), so each step is an onset: when it falls against the grid,
the swing and the micro-timing, how many a ratchet makes, which pitch its
note offset gives, how often a step of 50 % chance plays, and what a lock
of the cutoff does to its step alone.

Shapes and patterns are not parameters: they go to the engine as its own
messages (mseg_set, seq_set, src/io/ws_shapes.zig) on every path; that the
UI sends the same is test_ui_mod_shapes.py's to show. Every check names the
place in the engine its value comes from.
"""
from __future__ import annotations

import json
import math

import numpy as np

from ..analyzers.objective.echoes import burst_onset
from ..core.checks import Check, Rig, Takes, recording_map, run_checks
from ..core.reading import Reading, at_least, at_most, near
from ..core.transport import TransportAdapter

MSEG_WHERE = "src/dsp/mseg.zig"
SEQ_WHERE = "src/dsp/sequencer.zig"

# ParamIDs (src/engine/param.zig).
PHASE_MODE, OSC_ENGINE, OSC_LEVEL = 7, 10, 13
OSC_WAVEFORM = 10  # engine 0 is the sine
FILTER_BYPASS, FILTER_CUTOFF = 28, 31
ENV_ATTACK, ENV_DECAY, ENV_SUSTAIN, ENV_RELEASE = 40, 41, 42, 43
TEMPO = 126
MSEG1 = 316  # trigger, sync, time, beats, smooth, bipolar, phase
SEQ_ON, SEQ_PLAY, SEQ_RATE, SEQ_SWING, SEQ_PATTERN, SEQ_FILL, SEQ_SLIDE, SEQ_GATE = range(344, 352)
MATRIX_BASE, MATRIX_STRIDE, MATRIX_SLOTS = 220, 3, 8
SOURCE_MSEG1, TARGET_PITCH = 19, 2
ENGINE_SINE, ENGINE_SAW = 0, 1
PHASE_FIXED = 0

# A route of the pitch: an amount of 1 is 200 cents (voice_mod.zig,
# PITCH_PER_AMOUNT). Six give an octave for an MSEG at 1.
PITCH_AMOUNT = 6.0
CENTS_PER_UNIT = 200.0 * PITCH_AMOUNT
A4 = 69
BPM = 120.0
LEAD_S = 0.3

# The bend family of the envelopes (mod_envelope.zig, shape; CURVE_C).
CURVE_C = 10.0
LINEAR_C = 1e-4


def _hz(note: int) -> float:
    return 440.0 * 2.0 ** ((note - 69) / 12.0)


def bend(t: float, c: float) -> float:
    if abs(c) < LINEAR_C:
        return t
    return (1.0 - math.exp(-c * t)) / (1.0 - math.exp(-c))


def unit_curve(kind: int, curve: float, t: float) -> float:
    c = curve * CURVE_C
    if kind == 1:
        return 0.5 * bend(2 * t, c) if t < 0.5 else 0.5 + 0.5 * bend(2 * t - 1, -c)
    if kind == 2:
        return 0.0 if t < 1.0 else 1.0
    return bend(t, c)


def value_at(points: list[list[float]], phase: float) -> float:
    """mseg.value_at: the shape's nominal value at a phase from 0 to 1."""
    x = min(1.0, max(0.0, phase))
    i = 1
    while i < len(points) - 1 and points[i][0] <= x:
        i += 1
    a, b = points[i - 1], points[i]
    span = b[0] - a[0]
    if span <= 0:
        return b[1]
    t = min(1.0, max(0.0, (x - a[0]) / span))
    return a[1] + (b[1] - a[1]) * unit_curve(int(b[4]), b[2], t)


def pitch_cents(signal: np.ndarray, sr: int, ref_hz: float, smooth_s: float = 0.002) -> np.ndarray:
    """The instantaneous frequency of a sine against `ref_hz`, in cents, sample by sample."""
    from scipy.signal import hilbert
    phase = np.unwrap(np.angle(hilbert(np.asarray(signal, dtype=np.float64))))
    freq = np.diff(phase) * sr / (2.0 * np.pi)
    n = max(1, int(smooth_s * sr))
    freq = np.convolve(freq, np.ones(n) / n, mode="same")
    return 1200.0 * np.log2(np.maximum(freq, 1.0) / ref_hz)


def _send(rig: Rig, message: dict) -> None:
    rig.adapter.ws_send(json.dumps(message))


def set_shape(rig: Rig, points: list[list[float]], loop=None, release: int = 0, idx: int = 0) -> None:
    _send(rig, {"cmd": "mseg_set", "layer": 0, "idx": idx, "points": points, "loop": loop, "release": release})


def route(rig: Rig, source: int, target: int, amount: float, slot: int = 0) -> None:
    base = MATRIX_BASE + slot * MATRIX_STRIDE
    rig.set(base, source)
    rig.set(base + 1, target)
    rig.set(base + 2, amount)


def clear_routes(rig: Rig) -> None:
    for slot in range(MATRIX_SLOTS):
        rig.set(MATRIX_BASE + slot * MATRIX_STRIDE + 2, 0.0)


def prepare(rig: Rig) -> None:
    """A sine straight to the output, the envelope open at once and held, no route, the sequencer off."""
    rig.set(SEQ_ON, 0)
    clear_routes(rig)
    rig.set(OSC_ENGINE, ENGINE_SINE)
    rig.set(OSC_LEVEL, 1.0)
    rig.set(FILTER_BYPASS, 1)
    rig.set(ENV_ATTACK, 0.001)
    rig.set(ENV_DECAY, 0.05)
    rig.set(ENV_SUSTAIN, 1.0)
    rig.set(ENV_RELEASE, 0.01)
    rig.set(PHASE_MODE, PHASE_FIXED)
    rig.set(TEMPO, BPM)
    rig.settle(0.3)


def _mseg(rig: Rig, *, time_s: float = 1.0, sync: bool = False, beats: int = 14) -> None:
    rig.set(MSEG1 + 0, 0)            # by each voice's note
    rig.set(MSEG1 + 1, 1 if sync else 0)
    if sync:  # the window shows the one that counts
        rig.set(MSEG1 + 3, beats)
    else:
        rig.set(MSEG1 + 2, time_s)
    rig.set(MSEG1 + 4, 0.0)          # no smoothing
    rig.set(MSEG1 + 5, 0)            # 0 to 1
    rig.set(MSEG1 + 6, 0.0)          # from the start
    route(rig, SOURCE_MSEG1, TARGET_PITCH, PITCH_AMOUNT)


def hold(rig: Rig, name: str, seconds: float, held_s: float, note: int = A4) -> None:
    """A take of `seconds` in which `note` is held for `held_s`, from LEAD_S on."""
    def strike(started: float) -> None:
        rig.at(started, LEAD_S)
        rig.press(note, 100, held_s)

    try:
        rig.record(name, seconds, during=strike, from_onset=True)
    finally:
        rig.note_off(note)
    rig.settle(0.2)


def _track(takes: Takes, name: str, note: int = A4) -> tuple[np.ndarray, int, int]:
    """The pitch track in cents against `note`, and the onset."""
    x, sr = takes.mono(name)
    onset = burst_onset(x, sr, rel_threshold=0.05)
    return pitch_cents(x, sr, _hz(note)), sr, onset


# ── 1: the shape ────────────────────────────────────────────────────────

# Every kind of segment: a line, a bend, an S with a bend, a hold.
SHAPE = [
    [0.0, 0.0, 0.0, 0.0, 0],
    [0.2, 1.0, 0.0, 0.0, 0],
    [0.45, 0.4, 0.7, 0.0, 0],
    [0.65, 0.8, -0.5, 0.0, 1],
    [0.8, 0.3, 0.0, 0.0, 2],
    [1.0, 0.0, 0.0, 0.0, 0],
]
SHAPE_S = 1.0
# The pitch tracker smears a step and rounds a corner by its window (a
# corner of the shape came out 7.9 cents off at its point, 0.8 cents RMS in
# the segments around it): around every point of a shape the comparison
# leaves this much out on either side; the segments between the points tell
# where the points lie.
STEP_GUARD_S = 0.006
# A cent is heard nowhere; the octave the shape spans is 1200. A 9 within
# 6 cents (0.5 % of the span), a 10 within 3.
SHAPE_NINE, SHAPE_TEN = 6.0, 3.0


def play_shape(rig: Rig) -> None:
    set_shape(rig, SHAPE)
    _mseg(rig, time_s=SHAPE_S)
    rig.settle(0.2)
    hold(rig, "ms_shape", LEAD_S + SHAPE_S + 0.6, SHAPE_S + 0.3)


def _compare(cents: np.ndarray, sr: int, onset: int, model, t0: float, t1: float, steps=()) -> tuple[float, float]:
    """Worst and RMS difference of the track from `model(t)` (cents) between t0 and t1 after the onset."""
    t = np.arange(len(cents)) / sr - onset / sr
    keep = (t >= t0) & (t <= t1)
    for s in steps:
        keep &= np.abs(t - s) > STEP_GUARD_S
    want = np.array([model(v) for v in t[keep]])
    diff = cents[keep] - want
    return float(np.max(np.abs(diff))), float(np.sqrt(np.mean(diff ** 2)))


def judge_shape(takes: Takes) -> list[Reading]:
    cents, sr, onset = _track(takes, "ms_shape")
    steps = [p[0] * SHAPE_S for p in SHAPE]
    worst, rms = _compare(cents, sr, onset, lambda t: CENTS_PER_UNIT * value_at(SHAPE, t / SHAPE_S),
                          0.01, SHAPE_S - 0.01, steps)
    return [
        near("the pitch against the shape (line, bend 0.7, S -0.5, hold), the furthest off", worst, 0.0,
             nine=SHAPE_NINE, ten=SHAPE_TEN, unit="cents", where=f"{MSEG_WHERE} (Player.render, unit_curve)",
             hint=f"RMS {rms:.2f} cents over the shape of {SHAPE_S:g} s; a route of the pitch, 200 cents an amount "
                  "(src/engine/voice_mod.zig PITCH_PER_AMOUNT)"),
    ]


# ── 2: sustain and release ──────────────────────────────────────────────

SUSTAIN = [[0.0, 0.0, 0.0, 0.0, 0], [0.3, 1.0, 0.0, 0.0, 0], [0.6, 0.5, 0.0, 0.0, 0], [1.0, 0.0, 0.0, 0.0, 0]]
SUSTAIN_HELD_S = 1.5
SUSTAIN_RELEASE_S = 3.0


def play_sustain(rig: Rig) -> None:
    set_shape(rig, SUSTAIN, loop=[2, 2], release=0)
    _mseg(rig, time_s=SHAPE_S)
    rig.set(ENV_RELEASE, SUSTAIN_RELEASE_S)  # the sound stays while the MSEG releases
    rig.settle(0.2)
    try:
        hold(rig, "ms_sustain", LEAD_S + SUSTAIN_HELD_S + 0.7, SUSTAIN_HELD_S)
    finally:
        rig.set(ENV_RELEASE, 0.01)
        rig.settle(0.1)


def held_for_s(cents: np.ndarray, sr: int, onset: int, level: float, tail: float) -> float:
    """How long the key was really held, from the sound: the pitch falls by a straight line from the moment it is let
    go, and where a line laid through the fall meets `level` is that moment. nan where nothing falls.

    A key let go late makes the whole fall late: 7 ms were 10.6 cents, and the curve looked wrong."""
    t = np.arange(len(cents)) / sr - onset / sr
    fall = (t > SUSTAIN_HELD_S + 0.1 * tail) & (t < SUSTAIN_HELD_S + 0.9 * tail)
    if np.count_nonzero(fall) < 2:
        return math.nan
    slope, at_zero = np.polyfit(t[fall], cents[fall], 1)
    return float((level - at_zero) / slope) if slope < -0.1 * level / tail else math.nan


def judge_sustain(takes: Takes) -> list[Reading]:
    cents, sr, onset = _track(takes, "ms_sustain")
    level = 0.5 * CENTS_PER_UNIT
    held, _ = _compare(cents, sr, onset, lambda t: level, 0.65 * SHAPE_S, SUSTAIN_HELD_S - 0.02)
    # Let go: from the value it holds into the segment after the loop, 0.4 of the length, no step (Release.adaptive).
    tail = (1.0 - 0.6) * SHAPE_S
    released, _ = _compare(cents, sr, onset, lambda t: level * max(0.0, 1.0 - (t - SUSTAIN_HELD_S) / tail),
                           SUSTAIN_HELD_S + 0.01, SUSTAIN_HELD_S + tail - 0.01)
    held_ms = 1000.0 * held_for_s(cents, sr, onset, level, tail)
    return [
        near("held: the pitch on the sustain point (0.5, 600 cents), the furthest off", held, 0.0,
             nine=SHAPE_NINE, ten=SHAPE_TEN, unit="cents", where=f"{MSEG_WHERE} (Shape.sustain, Player)"),
        near(f"let go after {held_ms:.2f} ms (asked: {1000.0 * SUSTAIN_HELD_S:.0f}): the segment after the loop from where it stood, "
             "the furthest off", released, 0.0,
             nine=SHAPE_NINE, ten=SHAPE_TEN, unit="cents", where=f"{MSEG_WHERE} (Player.release, Release.adaptive)",
             hint="the key let go leaves the loop at once, from the value it has, without a step"),
    ]


# ── 3: the loop ─────────────────────────────────────────────────────────

LOOP = SUSTAIN
LOOP_PERIOD_S = (0.6 - 0.3) * SHAPE_S


def play_loop(rig: Rig) -> None:
    set_shape(rig, LOOP, loop=[1, 2], release=0)
    _mseg(rig, time_s=SHAPE_S)
    rig.settle(0.2)
    hold(rig, "ms_loop", LEAD_S + 2.2, 2.0)


def judge_loop(takes: Takes) -> list[Reading]:
    cents, sr, onset = _track(takes, "ms_loop")
    # Once in the loop (from point 2 at 0.6 of the length on), the pitch
    # repeats every pass of it: the track against itself one period later.
    shift = int(round(LOOP_PERIOD_S * sr))
    a = onset + int(0.65 * SHAPE_S * sr)
    b = onset + int(1.9 * sr) - shift
    diff = cents[a:b] - cents[a + shift:b + shift]
    t = (np.arange(a, b) - onset) / sr
    # The loop's wrap is a step from point 2 back to point 1: left out.
    wraps = np.abs(((t - 0.6 * SHAPE_S) % LOOP_PERIOD_S)) < STEP_GUARD_S
    wraps |= np.abs(((t - 0.6 * SHAPE_S) % LOOP_PERIOD_S) - LOOP_PERIOD_S) < STEP_GUARD_S
    worst = float(np.max(np.abs(diff[~wraps]))) if np.any(~wraps) else math.nan
    span = float(np.max(cents[a:b]) - np.min(cents[a:b]))
    return [
        near(f"in the loop: a pass against the next, {LOOP_PERIOD_S * 1000:.0f} ms on, the furthest off", worst, 0.0,
             nine=SHAPE_NINE, ten=SHAPE_TEN, unit="cents", where=f"{MSEG_WHERE} (Player, Shape.loops)"),
        near("in the loop: the span of a pass (1 to 0.5 of the shape, 600 cents)", span, 0.5 * CENTS_PER_UNIT,
             nine=2 * SHAPE_NINE, ten=2 * SHAPE_TEN, unit="cents", where=f"{MSEG_WHERE} (Player, Shape.loops)"),
    ]


# ── 4: the length in the tempo ──────────────────────────────────────────

TRIANGLE = [[0.0, 0.0, 0.0, 0.0, 0], [0.5, 1.0, 0.0, 0.0, 0], [1.0, 0.0, 0.0, 0.0, 0]]
SYNC_BEATS_INDEX = 8  # mseg.BEATS: 1/4, one beat
SYNC_S = 60.0 / BPM


def play_sync(rig: Rig) -> None:
    set_shape(rig, TRIANGLE)
    _mseg(rig, sync=True, beats=SYNC_BEATS_INDEX)
    rig.settle(0.2)
    hold(rig, "ms_sync", LEAD_S + SYNC_S + 0.5, SYNC_S + 0.2)


def judge_sync(takes: Takes) -> list[Reading]:
    cents, sr, onset = _track(takes, "ms_sync")
    worst, _ = _compare(cents, sr, onset, lambda t: CENTS_PER_UNIT * value_at(TRIANGLE, t / SYNC_S), 0.01, SYNC_S - 0.01,
                        [p[0] * SYNC_S for p in TRIANGLE])
    a, b = onset + int(0.05 * SYNC_S * sr), onset + int(0.95 * SYNC_S * sr)
    peak_ms = 1000.0 * (a + int(np.argmax(cents[a:b])) - onset) / sr
    return [
        near(f"1/4 at {BPM:g} BPM: the triangle's top, {SYNC_S * 500:.0f} ms after the note", peak_ms, SYNC_S * 500.0,
             nine=2.0, ten=1.0, unit="ms", where=f"{MSEG_WHERE} (length_samples, BEATS)"),
        near("the pitch against the triangle of one beat, the furthest off", worst, 0.0,
             nine=SHAPE_NINE, ten=SHAPE_TEN, unit="cents", where=f"{MSEG_WHERE} (length_samples)"),
    ]


# ── 5 to 8: the sequencer ───────────────────────────────────────────────

RATE_SIXTEENTH = 2  # sequencer.RATE_BEATS: 1/16
STEP_S = 0.25 * 60.0 / BPM
SEQ_NOTE = 57  # A3: the steps' offsets are counted from the key held


def step(trig=1, note=0, velocity=100, length=0.5, chance=100, cond=0, a=1, b=2, micro=0, ratchet=1, rvel=0, slide=0):
    return [trig, note, velocity, length, chance, cond, a, b, micro, ratchet, rvel, slide]


def _sequencer(rig: Rig, steps: list, locks=(), swing: float = 0.0, length: int = 16) -> None:
    rig.set(ENV_ATTACK, 0.001)
    rig.set(ENV_DECAY, 0.03)
    rig.set(ENV_SUSTAIN, 0.0)
    rig.set(ENV_RELEASE, 0.005)
    _send(rig, {"cmd": "seq_set", "layer": 0, "pattern": 0, "length": length, "next": -1,
                "steps": steps, "locks": [list(l) for l in locks]})
    rig.set(SEQ_PATTERN, 0)
    rig.set(SEQ_RATE, RATE_SIXTEENTH)
    rig.set(SEQ_SWING, swing)
    rig.set(SEQ_GATE, 1.0)
    rig.set(SEQ_FILL, 0)
    rig.set(SEQ_PLAY, 0)   # with the keys
    rig.set(SEQ_ON, 1)
    rig.settle(0.2)


def _sequencer_off(rig: Rig) -> None:
    rig.set(SEQ_ON, 0)
    rig.set(ENV_DECAY, 0.05)
    rig.set(ENV_SUSTAIN, 1.0)
    rig.set(ENV_RELEASE, 0.01)
    rig.settle(0.2)


def onsets(signal: np.ndarray, sr: int, quiet_s: float = 0.004) -> np.ndarray:
    """The samples where a note begins: the first over a tenth of the peak
    after at least `quiet_s` under it. A sine started at its zero crosses
    the tenth within a fraction of its period, the same for every note; a
    smoothed envelope dipped in each half wave and counted a note twice."""
    x = np.abs(np.asarray(signal, dtype=np.float64))
    above = np.flatnonzero(x > 0.1 * np.max(x))
    if len(above) == 0:
        return above
    gaps = np.diff(above) > quiet_s * sr
    return np.concatenate(([above[0]], above[1:][gaps]))


SWING = 0.4
TIMING_STEPS = 16


def play_timing(rig: Rig) -> None:
    _sequencer(rig, [step() for _ in range(16)], swing=SWING)
    try:
        hold(rig, "seq_timing", LEAD_S + TIMING_STEPS * STEP_S + 0.3, TIMING_STEPS * STEP_S - 0.01, note=SEQ_NOTE)
    finally:
        _sequencer_off(rig)


def judge_timing(takes: Takes) -> list[Reading]:
    x, sr = takes.mono("seq_timing")
    on = onsets(x, sr)
    readings = [near(f"steps played while the key was held ({TIMING_STEPS} at 1/16)", float(len(on)), TIMING_STEPS,
                     nine=0.5, ten=0.25, unit="", where=f"{SEQ_WHERE} (advance)")]
    if len(on) < 4:
        return readings
    t = (on - on[0]) / sr
    # Swing: the odd steps later by up to half a step (param.zig seq_swing).
    want = np.array([k * STEP_S + (SWING * 0.5 * STEP_S if k % 2 else 0.0) for k in range(len(t))])
    off_ms = 1000.0 * (t - want)
    worst = float(np.max(np.abs(off_ms)))
    readings.append(near(f"every step on its grid at 1/16 and {BPM:g} BPM, swing {SWING:g} (the odd ones "
                         f"{SWING * 0.5 * STEP_S * 1000:.1f} ms late), the furthest off", worst, 0.0,
                         nine=0.5, ten=0.2, unit="ms", where=f"{SEQ_WHERE} (advance, swing) and src/engine/step_seq.zig "
                         "(the block cut at the step)", hint="a note begins on its own sample"))
    return readings


RATCHET_STEP, RATCHETS = 4, 3
MICRO_STEP, MICRO = 8, 32       # +32/128 of a step
NOTE_STEPS = {0: 0, 4: 7, 8: 12, 12: -5}


def _event_steps() -> list:
    steps = [step(trig=0) for _ in range(16)]
    for k, n in NOTE_STEPS.items():
        steps[k] = step(note=n, length=0.9)
    steps[RATCHET_STEP] = step(note=NOTE_STEPS[RATCHET_STEP], length=0.9, ratchet=RATCHETS)
    steps[MICRO_STEP] = step(note=NOTE_STEPS[MICRO_STEP], length=0.9, micro=MICRO)
    return steps


def play_events(rig: Rig) -> None:
    # When: short notes, each an onset of its own. Which pitch: held notes.
    _sequencer(rig, _event_steps())
    try:
        hold(rig, "seq_events", LEAD_S + 16 * STEP_S + 0.3, 16 * STEP_S - 0.01, note=SEQ_NOTE)
        rig.set(ENV_DECAY, 0.2)
        rig.set(ENV_SUSTAIN, 0.6)
        rig.settle(0.1)
        hold(rig, "seq_events_pitch", LEAD_S + 16 * STEP_S + 0.3, 16 * STEP_S - 0.01, note=SEQ_NOTE)
    finally:
        _sequencer_off(rig)


def judge_events(takes: Takes) -> list[Reading]:
    x, sr = takes.mono("seq_events")
    on = onsets(x, sr)
    if len(on) == 0:
        return [near("notes of the pattern", 0.0, 6.0, nine=0.5, ten=0.25, unit="", where=SEQ_WHERE)]
    start = on[0]
    t_steps = (on - start) / sr / STEP_S
    in_ratchet = [v for v in t_steps if RATCHET_STEP - 0.05 <= v < RATCHET_STEP + 0.95]
    readings = [near(f"step {RATCHET_STEP + 1}: notes of its ratchet of {RATCHETS}", float(len(in_ratchet)), RATCHETS,
                     nine=0.5, ten=0.25, unit="", where=f"{SEQ_WHERE} (Step.ratchet)")]
    if len(in_ratchet) == RATCHETS:
        spacing = np.diff(in_ratchet) * STEP_S * 1000.0
        readings.append(near("the ratchet's notes a third of a step apart, the furthest off", float(np.max(np.abs(spacing - STEP_S * 1000.0 / RATCHETS))),
                             0.0, nine=0.5, ten=0.2, unit="ms", where=f"{SEQ_WHERE} (Step.ratchet)"))
    micro = [v for v in t_steps if MICRO_STEP - 0.3 <= v < MICRO_STEP + 0.9]
    if micro:
        readings.append(near(f"step {MICRO_STEP + 1}: {MICRO}/128 of a step late ({MICRO / 128 * STEP_S * 1000:.1f} ms)",
                             (micro[0] - MICRO_STEP) * STEP_S * 1000.0, MICRO / 128 * STEP_S * 1000.0,
                             nine=0.5, ten=0.2, unit="ms", where=f"{SEQ_WHERE} (Step.micro)"))
    # Each note step's pitch against the key held plus its offset, from its
    # middle, in the take of held notes (its first onset is step 1).
    x, sr = takes.mono("seq_events_pitch")
    held = onsets(x, sr)
    if len(held) == 0:
        return readings
    start = held[0]
    cents = pitch_cents(x, sr, _hz(SEQ_NOTE))
    worst = 0.0
    for k, n in NOTE_STEPS.items():
        a = start + int((k + 0.3 + (MICRO / 128 if k == MICRO_STEP else 0)) * STEP_S * sr)
        b = start + int((k + 0.75) * STEP_S * sr)
        if k == RATCHET_STEP:  # the last of its ratchet's notes
            a = start + int((k + 0.72) * STEP_S * sr)
            b = start + int((k + 0.95) * STEP_S * sr)
        worst = max(worst, abs(float(np.median(cents[a:b])) - 100.0 * n))
    readings.append(near("each step's pitch, the key held plus its offset (0, +7, +12, -5), the furthest off", worst, 0.0,
                         nine=3.0, ten=1.0, unit="cents", where=f"{SEQ_WHERE} (Step.note) and src/engine/step_seq.zig"))
    return readings


CHANCE_PASSES = 4


def play_chance(rig: Rig) -> None:
    _sequencer(rig, [step(chance=50) for _ in range(16)])
    try:
        hold(rig, "seq_chance", LEAD_S + CHANCE_PASSES * 16 * STEP_S + 0.3, CHANCE_PASSES * 16 * STEP_S - 0.01, note=SEQ_NOTE)
    finally:
        _sequencer_off(rig)


def judge_chance(takes: Takes) -> list[Reading]:
    x, sr = takes.mono("seq_chance")
    played = len(onsets(x, sr))
    n = CHANCE_PASSES * 16
    # Binomial: 64 steps of 50 % play 32 ± 4 (one sigma); 3 sigma is 12.
    sigma = math.sqrt(n * 0.25)
    return [near(f"steps of 50 % chance that played, of {n}", float(played), n / 2.0,
                 nine=3.0 * sigma, ten=2.0 * sigma, unit="", where=f"{SEQ_WHERE} (Step.prob, the draw of a trig)",
                 hint="a draw: within 2 sigma a 10, within 3 a 9; never all and never none")]


LOCK_STEP, LOCK_CUTOFF, BASE_CUTOFF = 2, 300.0, 8000.0


def play_lock(rig: Rig) -> None:
    rig.set(OSC_ENGINE, ENGINE_SAW)
    rig.set(FILTER_BYPASS, 0)
    rig.set(FILTER_CUTOFF, BASE_CUTOFF)
    _sequencer(rig, [step(length=0.9) for _ in range(4)], locks=[(LOCK_STEP, FILTER_CUTOFF, LOCK_CUTOFF)], length=4)
    rig.set(ENV_DECAY, 0.2)
    rig.set(ENV_SUSTAIN, 0.6)
    try:
        hold(rig, "seq_lock", LEAD_S + 4 * STEP_S + 0.3, 4 * STEP_S - 0.01, note=SEQ_NOTE)
    finally:
        _sequencer_off(rig)
        rig.set(OSC_ENGINE, ENGINE_SINE)
        rig.set(FILTER_BYPASS, 1)
        rig.settle(0.1)


def _centroid(x: np.ndarray, sr: int) -> float:
    w = np.hanning(len(x))
    p = np.abs(np.fft.rfft(x * w)) ** 2
    f = np.fft.rfftfreq(len(x), 1.0 / sr)
    return float(np.sum(f * p) / max(np.sum(p), 1e-30))


def judge_lock(takes: Takes) -> list[Reading]:
    x, sr = takes.mono("seq_lock")
    on = onsets(x, sr)
    if len(on) < 4:
        return [near("notes of the four steps", float(len(on)), 4.0, nine=0.5, ten=0.25, unit="", where=SEQ_WHERE)]
    cents = []
    for k in range(4):
        a = on[0] + int((k + 0.2) * STEP_S * sr)
        b = on[0] + int((k + 0.8) * STEP_S * sr)
        cents.append(_centroid(x[a:b], sr))
    others = [c for k, c in enumerate(cents) if k != LOCK_STEP]
    ratio = 1200.0 * math.log2(min(others) / max(cents[LOCK_STEP], 1.0))
    after = 1200.0 * math.log2(cents[LOCK_STEP + 1] / cents[0]) if LOCK_STEP + 1 < 4 else 0.0
    return [
        at_least(f"step {LOCK_STEP + 1}, cutoff locked to {LOCK_CUTOFF:g} Hz: its centroid under the others'",
                 ratio, nine=1200.0, ten=2400.0, unit="cents", where="src/engine/step_seq.zig (set_locks)",
                 hint=f"centroids {', '.join(f'{c:.0f}' for c in cents)} Hz; a saw at {BASE_CUTOFF:g} Hz against {LOCK_CUTOFF:g} Hz"),
        near("the step after it has the cutoff back (its centroid against the first step's)", after, 0.0,
             nine=100.0, ten=50.0, unit="cents", where="src/engine/step_seq.zig (restore at the next trig)"),
    ]


CHECKS = [
    Check("1-MsegShape", "quality", play_shape, judge_shape, ("ms_shape",),
          about="an MSEG of a line, a bend, an S and a hold as the pitch of a sine, against mseg.zig's curve"),
    Check("2-MsegSustain", "quality", play_sustain, judge_sustain, ("ms_sustain",),
          about="held on its sustain point; let go, from there into the segment after the loop"),
    Check("3-MsegLoop", "quality", play_loop, judge_loop, ("ms_loop",),
          about="a loop of two points: every pass the same, of the span the points give"),
    Check("4-MsegSync", "quality", play_sync, judge_sync, ("ms_sync",),
          about="the length in the tempo: a triangle of 1/4 at 120 BPM peaks after 250 ms"),
    Check("5-SeqTiming", "quality", play_timing, judge_timing, ("seq_timing",),
          about="16 steps at 1/16 with swing: every onset on its grid"),
    Check("6-SeqEvents", "quality", play_events, judge_events, ("seq_events", "seq_events_pitch"),
          about="a ratchet of 3, micro-timing of +32/128, note offsets 0/+7/+12/-5 from the key held"),
    Check("7-SeqChance", "quality", play_chance, judge_chance, ("seq_chance",),
          about="64 steps of 50 % chance: about half of them play"),
    Check("8-SeqLock", "quality", play_lock, judge_lock, ("seq_lock",),
          about="a lock of the cutoff on one step: that step alone is darker"),
]


def get_result_recording_map() -> dict[str, list[str]]:
    return recording_map(CHECKS)


def run_mod_shapes_suite(adapter: TransportAdapter, calibration: dict, test_filter: set[str] | None = None) -> list[dict]:
    """Run the checks of the MSEGs and the step sequencer (all, or those named in `test_filter`)."""
    rig_cleanup: list = []

    def prepared(rig: Rig) -> None:
        prepare(rig)
        rig_cleanup.append(rig)

    try:
        return run_checks(adapter, calibration, CHECKS, test_filter=test_filter, prepare=prepared)
    finally:
        # The engine as the other suites expect it: no route, the sequencer off.
        for rig in rig_cleanup[-1:]:
            rig.set(SEQ_ON, 0)
            clear_routes(rig)
