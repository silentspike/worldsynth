"""The reverb: how long each octave rings against what Decay and Damping say, whether each type is built as its tables say, the colour and the width of its tail, and what is left when it has died away.

A burst of pink noise goes in, and each octave of what comes out is
integrated backwards and read as T30 (analyzers/objective/room.py). What a
control promises is what is measured: Decay d is a decay time of
0.2 + 9.8 d seconds for the low frequencies (src/engine/engine.zig,
fx_run_reverb), and the damping shortens the highs by the reverb's own law
of absorption (src/dsp/effects/reverb_fdn.zig: set_damping,
aim_absorption, shelf_for), whose decay time at each frequency the judge
computes from the engine's tables. The colour of the tail is read from the
reverb's answer to a single sample, which a click on one side and a mix of
a half give in one take (click_and_answer).

Until 2026-11-25 the five tests of this suite could not fail on any of
this: a decay of 0.3 s or more was a 10 (7.06 s were set), the colour was
counted against an absolute level the tail never reached, a tail whose
sides cancel was wide, and the floor was a density per hertz read as a
level (audit of the effect suites, B1 and B2).

Every reading names the place in reverb_fdn.zig its value comes from.
"""
from __future__ import annotations

import math

import numpy as np
from scipy.signal import butter, sosfilt

from ..analyzers.objective.echoes import burst_onset, level_db
from ..analyzers.objective.room import (
    OCTAVES_HZ, band_level_db, channel_correlation, decay_time, jot_t60_hz, lines_over_envelope,
    model_band_fall_db, model_band_t60, mono_loss_db, octave_band, response_from,
)
from ..analyzers.objective.spectrum import audible_rms_db
from ..analyzers.objective.transient import sine_bend, turned_without_step
from ..core.checks import INTERNAL, UR22, Check, MissingTake, Rig, Takes, recording_map, run_checks
from ..core.path_scoring import FLOORS, unmeasured_floors
from ..core.reading import Reading, at_least, at_most, near
from ..core.transport import TransportAdapter

WHERE = "src/dsp/effects/reverb_fdn.zig"
RUN = "src/engine/engine.zig (fx_run_reverb)"

# ParamIDs (src/engine/param.zig).
OSC_WAVE, OSC_LEVEL, OSC_PAN, FILTER_BYPASS = 10, 13, 14, 28
ENV_ATTACK, ENV_DECAY, ENV_SUSTAIN, ENV_RELEASE = 40, 41, 42, 43
MIX, SIZE, DECAY, DAMPING, TYPE = 61, 62, 63, 64, 83
NOISE_COLOR = 191

WAVE_SINE, WAVE_NOISE = 0, 4
WHITE, PINK = 0, 1

# ── What the engine does with the controls (reverb_fdn.zig, engine.zig) ──

TYPES = ("hall", "room", "plate", "chamber", "spring", "cathedral")  # ReverbType
# TYPE_DELAYS and ER_TAP_POSITIONS (reverb_fdn.zig:56-81).
TYPE_DELAYS = (
    (1087, 1283, 1481, 1693, 1879, 2089, 2293, 2503),
    (601, 719, 827, 947, 1061, 1187, 1301, 1423),
    (241, 307, 373, 439, 503, 571, 641, 709),
    (443, 541, 643, 739, 839, 941, 1039, 1151),
    (149, 199, 251, 311, 367, 431, 491, 557),
    (1823, 2099, 2377, 2699, 3001, 3307, 3571, 3889),
)
ER_TAPS = (
    (113, 197, 311, 431, 577, 719, 887, 1049, 1223, 1399, 1579, 1759),
    (53, 97, 151, 211, 281, 353, 433, 521, 601, 691, 773, 863),
    (23, 43, 67, 97, 127, 157, 191, 229, 263, 307, 347, 389),
    (37, 71, 109, 157, 211, 269, 331, 397, 461, 523, 593, 659),
    (11, 23, 41, 61, 83, 107, 131, 163, 191, 223, 257, 293),
    (151, 307, 461, 617, 773, 941, 1109, 1279, 1451, 1621, 1801, 1979),
)
# set_size keeps the last 17 samples of a line of MAX_DELAY for the modulation.
LONGEST_LINE = 8192 - 17
MIN_HF_RATIO = 0.05      # the decay at Nyquist at full damping, as a share of the decay at DC
DAMP_SHELF_HZ = 2000.0   # where the damping's shelf turns
GAIN_CAP = 0.9995        # aim_absorption: no line keeps more than this a pass


def decay_s(knob: float) -> float:
    """What Decay promises for the lows: set_decay(0.2 + rev_decay * 9.8), "0.2s-10.0s RT60" (engine.zig, fx_run_reverb)."""
    return 0.2 + 9.8 * knob


def hf_ratio(damping: float) -> float:
    """The decay at Nyquist over the decay at DC: 1 to 1/20, evenly in ratio (set_damping)."""
    return MIN_HF_RATIO ** min(max(damping, 0.0), 1.0)


def _is_prime(n: int) -> bool:
    return n >= 2 and all(n % d for d in range(2, int(math.isqrt(n)) + 1))


def lengths(kind: int, size: float) -> list[int]:
    """The lines of a type at a size: each the first prime from its table's length times 0.25 to 2.5 on, none
    above LONGEST_LINE and no two alike (reverb_fdn.zig: line_lengths). The factor is a float of 32 bits there."""
    scale = np.float32(0.25) + np.float32(min(max(size, 0.0), 1.0)) * np.float32(2.25)
    out = []
    for base in TYPE_DELAYS[kind]:
        n = int(np.float32(base) * scale)
        while not _is_prime(n):
            n += 1
        out.append(n)
    limit = LONGEST_LINE
    for i in range(len(out) - 1, -1, -1):
        n = min(out[i], limit)
        while not _is_prime(n):
            n -= 1
        out[i] = n
        limit = n - 1
    return out


def predelay(size: float) -> int:
    """Samples of predelay: size * 2400, "0-50ms at 48kHz" (set_size)."""
    return int(min(max(size, 0.0), 1.0) * 2400.0)


def mod_depth(size: float) -> float:
    """How far the modulation moves the read point of a line, in samples: 4 to 16 (set_size)."""
    return 4.0 + min(max(size, 0.0), 1.0) * 12.0


def law(kind: int, size: float, knob: float, damping: float, sr: int):
    """The decay time at each frequency by the reverb's law, from its tables and controls."""
    corner = min(DAMP_SHELF_HZ, 0.45 * sr)
    lines = lengths(kind, size)
    return lambda f: jot_t60_hz(f, lines, decay_s(knob), hf_ratio(damping), corner, sr, gain_cap=GAIN_CAP)


# ── Playing ─────────────────────────────────────────────────────────────

BURST_AT_S = 0.4
BURST_S = 0.02
RELEASE_S = 0.005
# The release falls by exp(-5) in RELEASE_S and stops at 1e-4 (envelope.zig): 1.84 releases.
RELEASE_TAIL_S = 1.84 * RELEASE_S
# How much later than the burst and its release a decay is read from: a block or two of the engine, and the onset found late.
TIMING_S = 0.012
# A decay read from past the early part of the answer begins at the highest
# block within this of where that part ends (one pass of a short line).
LATE_PEAK_S = 0.03
NOTE = 60


def prepare(rig: Rig) -> None:
    """Pink noise straight into the reverb: no filter in the voice, an envelope of a millisecond in and five out."""
    rig.set(OSC_WAVE, WAVE_NOISE)
    rig.set(NOISE_COLOR, PINK)
    rig.set(FILTER_BYPASS, 1)
    rig.set(ENV_ATTACK, 0.001)
    rig.set(ENV_DECAY, 0.05)
    rig.set(ENV_SUSTAIN, 1.0)
    rig.set(ENV_RELEASE, RELEASE_S)
    rig.set(MIX, 0.0)
    rig.settle(0.3)


def room(rig: Rig, *, kind: int = 0, size: float = 0.5, knob: float = 0.1, damping: float = 0.0, mix: float = 1.0) -> None:
    """The reverb for one take: at rest first (at a mix of zero it is cleared), then woken with its controls in place.

    A reverb that wakes from rest takes its controls at once, nothing glides
    (reverb_fdn.zig, process_sample: settled), and starts empty: no tail of
    an earlier take is in the next.
    """
    rig.set(MIX, 0.0)
    rig.settle(0.3)
    rig.set(TYPE, kind)
    rig.set(SIZE, size)
    rig.set(DECAY, knob)
    rig.set(DAMPING, damping)
    rig.settle(0.05)
    rig.set(MIX, mix)
    rig.settle(0.3)


def burst(rig: Rig, started: float, hold: float = BURST_S) -> None:
    """Noise for `hold`, both ends in one message to the engine. Sent one by one, the release came later than that by the
    pause after a note-on and the way of the message: the burst was about twice as long as the decays take it to be."""
    rig.at(started, BURST_AT_S)
    rig.press(NOTE, 100, hold)


def decay_take_s(t60: float) -> float:
    """A take that holds the burst and its tail down to -69 dB (1.15 decay times)."""
    return BURST_AT_S + BURST_S + RELEASE_TAIL_S + 1.15 * t60 + 0.1


def _hz(centre: float) -> str:
    return f"{centre / 1000:g} kHz" if centre >= 1000 else f"{centre:g} Hz"


# ── Reading a decay ─────────────────────────────────────────────────────

def early_s(kind: int = 0, size: float = 0.5) -> float:
    """How long after a burst begins the early part of the reverb's answer lasts (at 48 kHz): the burst and its
    release, the predelay, and the last early reflection. They are not damped, and in a band the damping
    cuts short they stand far above the late reverb: a decay read from the burst on reads them. By then the
    lines have given their first pass, which is not damped either: the decay of the late reverb begins here,
    and the model of a band (room.model_band_t60) begins with it."""
    return BURST_S + RELEASE_TAIL_S + TIMING_S + (predelay(size) + ER_TAPS[kind][-1]) / 48000.0


def grain_s(kind: int = 0, size: float = 0.5) -> float:
    """A quarter of the time the longest line takes (at 48 kHz): the sound comes back in passes of the lines, and
    a decay time is not there to be read more finely than a part of a pass."""
    return 0.25 * lengths(kind, size)[-1] / 48000.0


def octave_decays(takes: Takes, name: str, bands=OCTAVES_HZ, *, kind: int = 0, size: float = 0.5) -> tuple[dict, int]:
    """T30 (or T20, where the band does not stand 45 dB above the floor of the path) of each octave of a take,
    both sides together, read from where the early part of the answer has ended (`early_s`)."""
    left, right, sr = takes.stereo(name)
    burst_at = burst_onset(np.abs(left) + np.abs(right), sr)
    onset = burst_at + int(early_s(kind, size) * sr)
    # The floor from before the burst; the first 0.1 s is the band filters starting.
    before = slice(int(0.1 * sr), max(int(0.1 * sr) + 1, burst_at - int(0.02 * sr)))
    out = {}
    for centre in bands:
        band_l, band_r = octave_band(left, sr, centre), octave_band(right, sr, centre)
        power = band_l * band_l + band_r * band_r
        floor = float(np.mean(power[before]))
        got = decay_time(power, sr, onset, floor_power=floor, peak_within_s=LATE_PEAK_S)
        got["span"] = 30
        if not math.isfinite(got["t60_s"]) and math.isfinite(got["range_db"]) and got["range_db"] >= 35.0:
            got = decay_time(power, sr, onset, floor_power=floor, span_db=20.0, peak_within_s=LATE_PEAK_S)
            got["span"] = 20
        out[centre] = got
    return out, sr


def model_curvature(by_law, centre: float, sr: int) -> float:
    """The curvature (T30 / T20 - 1, in per cent) a band reads where every frequency decays as the law says.

    Not 0 where the decay time changes across the band: the slower
    frequencies hold the end of the curve.
    """
    return 100.0 * (model_band_t60(by_law, centre, sr) / model_band_t60(by_law, centre, sr, span_db=20.0) - 1.0)


def band_readings(setting: str, centre: float, got: dict, wanted: float, *, where: str, hint: str,
                  curvature: float | None, grain: float = 0.0) -> list[Reading]:
    """A band's decay time against what it should be, and how straight its decay is against `curvature` (None: not read).

    `grain` (grain_s) is added to what a 9 allows, half of it to a 10: of a
    decay of 0.2 s a pass of the hall's longest line takes 22 dB, and the
    curve it is read from is steps.
    """
    span = got["span"]
    if not math.isfinite(got["t60_s"]):
        if math.isfinite(got["range_db"]):
            return [at_least(f"{setting}: {_hz(centre)} above the floor of the path", got["range_db"],
                             nine=45.0, ten=50.0, unit="dB", where="the path (the floor of the loop, the length of the take)",
                             hint=got["reason"])]
        return [near(f"{setting}: T{span} at {_hz(centre)}", math.nan, wanted, nine=0.1 * wanted, ten=0.05 * wanted,
                     unit="s", where=where, hint=got["reason"])]
    # One step of the just noticeable difference of a decay time (about 5 %,
    # ISO 3382-1 Annex A) for a 10, two for a 9: a single decay scatters by
    # 0.55 / sqrt(B T) on its own (ISO 3382-2 Annex A; 4 % at 125 Hz and
    # 1.2 s over both sides). T20 scatters 1.6 times as much.
    wide = 1.0 if span == 30 else 1.6
    readings = [near(f"{setting}: T{span} at {_hz(centre)}", got["t60_s"], wanted,
                     nine=0.10 * wide * wanted + grain, ten=0.05 * wide * wanted + 0.5 * grain, unit="s",
                     where=where, hint=hint)]
    if curvature is not None and span == 30 and centre >= 1000.0:
        # ISO 3382-2: a curvature above 10 % is a decay that is not straight;
        # from 1 kHz up T20 and T30 scatter by 2 % at most. The target is
        # what the band reads if each frequency decays by one rate.
        steps = 100.0 * grain / wanted
        readings.append(near(f"{setting}: curvature of the decay at {_hz(centre)} (T30 / T20 - 1)",
                             got["curvature_pct"], curvature, nine=10.0 + steps, ten=5.0 + 0.5 * steps, unit="%",
                             where=f"{WHERE} (aim_absorption, shelf_for)",
                             hint="more than one rate of decay at a frequency: the lines lose at different rates "
                                  "here (a deeper shelf is wider: the shelves are one curve at different depths "
                                  "only nearly)"))
    return readings


# ── 1: the decay time Decay sets ────────────────────────────────────────

DECAYS = (0.1, 0.3)


def play_decay(rig: Rig) -> None:
    for knob in DECAYS:
        room(rig, knob=knob, damping=0.0)
        rig.record(f"rev_decay_{round(knob * 100)}", decay_take_s(decay_s(knob)), during=lambda started: burst(rig, started), from_onset=True)


def judge_decay(takes: Takes) -> list[Reading]:
    readings = []
    for knob in DECAYS:
        wanted = decay_s(knob)
        bands, _sr = octave_decays(takes, f"rev_decay_{round(knob * 100)}")
        for centre, got in bands.items():
            readings += band_readings(f"decay {knob:g}, no damping", centre, got, wanted,
                                      where=f"{WHERE} (set_decay, aim_absorption: g = 0.001^(d / (T fs)))",
                                      hint=f"Decay {knob:g} is {wanted:.2f} s ({RUN}: 0.2 + 9.8 d); "
                                           "without damping every band rings that long", curvature=0.0,
                                      grain=grain_s())
    return readings


# ── 2: the damping shortens the highs and leaves the lows ───────────────

DAMPED = ((0.1, 0.4), (0.1, 0.9), (0.3, 0.4), (0.3, 0.9))
# An octave and more below the shelf's corner, the decay is to be what
# Decay says ("leaves the band below DAMP_SHELF_HZ as it is", aim_absorption):
# 125, 250 and 500 Hz reach up to 707 Hz.
LOW_BANDS = (125.0, 250.0, 500.0)


# The tail that rings while the damping is turned: the level of a band in a
# tenth of a second before the turn and in one after it, from the burst on.
RINGING, RINGING_KNOB, RINGING_DAMPING, RINGING_TURN_S = "rev_damp_ringing", 0.3, 0.9, 0.3
RINGING_BEFORE_S, RINGING_AFTER_S = (0.15, 0.25), (0.6, 0.7)
# How far from the law the highs may fall for a 9: a turn that comes a tenth of a second late is 6 dB off it at 4 kHz and
# 5 at 8 kHz, a damping that settles at 0.7 instead of 0.9 is 13 off it at 8 kHz.
RINGING_NINE_DB = 8.0


def _damped_name(knob: float, damping: float) -> str:
    return f"rev_damp_{round(knob * 100)}_{round(damping * 100)}"


def play_damping(rig: Rig) -> None:
    for knob, damping in DAMPED:
        room(rig, knob=knob, damping=damping)
        rig.record(_damped_name(knob, damping), decay_take_s(decay_s(knob)), during=lambda started: burst(rig, started), from_onset=True)
    # Turned while the room rings, and no note after it: in the takes above the
    # control stands before the reverb wakes, which takes it at once.
    room(rig, knob=RINGING_KNOB, damping=0.0)

    def turned(started: float) -> None:
        burst(rig, started)
        rig.at(started, BURST_AT_S + RINGING_TURN_S)
        rig.set(DAMPING, RINGING_DAMPING)

    rig.record(RINGING, BURST_AT_S + RINGING_AFTER_S[1] + 0.1, during=turned, from_onset=True)


def ringing_fall_db(centre: float, sr: int, damping: float = RINGING_DAMPING, late_s: float = 0.0) -> float:
    """What the law takes off a band from before the turn to after it, the turn `late_s` later than asked for."""
    return model_band_fall_db(law(0, 0.5, RINGING_KNOB, 0.0, sr), law(0, 0.5, RINGING_KNOB, damping, sr),
                              RINGING_TURN_S + late_s, RINGING_BEFORE_S, RINGING_AFTER_S, centre, sr)


def judge_ringing(takes: Takes) -> list[Reading]:
    """Damping reaches a tail that rings: the highs fall as its law says from there on, the lows go on as Decay says."""
    left, right, sr = takes.stereo(RINGING)
    begins = burst_onset(np.abs(left) + np.abs(right), sr)
    before, after = (slice(begins + int(a * sr), begins + int(b * sr)) for a, b in (RINGING_BEFORE_S, RINGING_AFTER_S))
    # As in octave_decays: the floor of the path from before the burst.
    quiet = slice(int(0.1 * sr), max(int(0.1 * sr) + 1, begins - int(0.02 * sr)))
    readings = []
    for centre in (500.0, 4000.0, 8000.0):
        power = sum(octave_band(side, sr, centre) ** 2 for side in (left, right))
        was, now = float(np.mean(power[before])), float(np.mean(power[after]))
        if len(power[after]) < int(0.09 * sr) or was <= 0.0:
            raise MissingTake(f"'{RINGING}' holds no tail before and after the turn at {_hz(centre)}")
        floor = float(np.mean(power[quiet])) / was

        def over_the_floor(damping: float) -> float:
            return 10.0 * math.log10(10.0 ** (ringing_fall_db(centre, sr, damping) / 10.0) + floor)

        fell = 10.0 * math.log10(max(now, 1e-30) / was)
        wanted, undamped = over_the_floor(RINGING_DAMPING), over_the_floor(0.0)
        what = f"damping 0 to {RINGING_DAMPING:g} while the room rings: {_hz(centre)} after the turn against before it"
        where = f"{WHERE} (set_damping, aim_absorption, settle2 of damp_now)"
        hint = (f"by the law {ringing_fall_db(centre, sr):.1f} dB, undamped {ringing_fall_db(centre, sr, 0.0):.1f} dB; "
                f"the floor of the path is at {10.0 * math.log10(max(floor, 1e-30)):.0f} dB")
        if centre in LOW_BANDS:
            # A tenth of a second of an octave at 500 Hz, both sides, scatters by 0.5 dB, the difference of two by 0.7:
            # three and a half times that for a 10, between five and six times for a 9.
            readings.append(near(what, fell, wanted, nine=4.0, ten=2.5, unit="dB", where=where, hint=hint))
            continue
        if undamped - wanted < 2.0 * RINGING_NINE_DB:
            raise MissingTake(f"'{RINGING}': the floor of the path hides what the damping takes at {_hz(centre)}")
        readings.append(near(what, fell, wanted, nine=RINGING_NINE_DB, ten=0.5 * RINGING_NINE_DB, unit="dB", where=where, hint=hint))
    return readings


def judge_damping(takes: Takes) -> list[Reading]:
    readings = []
    for knob, damping in DAMPED:
        bands, sr = octave_decays(takes, _damped_name(knob, damping))
        by_law = law(0, 0.5, knob, damping, sr)
        setting = f"decay {knob:g}, damping {damping:g}"
        for centre, got in bands.items():
            lawful = model_band_t60(by_law, centre, sr)
            if centre in LOW_BANDS:
                readings += band_readings(setting, centre, got, decay_s(knob),
                                          where=f"{WHERE} (shelf_for, aim_absorption, apply_damping)",
                                          hint=f"the damping is to leave the lows at Decay's {decay_s(knob):.2f} s; "
                                               f"by the engine's own law (the shelves' knee at {DAMP_SHELF_HZ:g} Hz) "
                                               f"this band rings {lawful:.2f} s", curvature=None, grain=grain_s())
            else:
                readings += band_readings(setting, centre, got, lawful,
                                          where=f"{WHERE} (set_damping, aim_absorption, shelf_for)",
                                          hint=f"by the law: Nyquist rings {hf_ratio(damping):.3f} of {decay_s(knob):.2f} s "
                                               f"(0.05^damping), between the shelves' knee at {DAMP_SHELF_HZ:g} Hz",
                                          curvature=model_curvature(by_law, centre, sr), grain=grain_s())
    return readings + judge_ringing(takes)


# ── 3: the colour of the tail ───────────────────────────────────────────

HOLD_S = 1.0     # noise held this long for the tail of 4-Stereo (how alike its sides are, not which lines it holds)
LATE_AFTER_S = 0.1
LATE_S = 1.5     # 29 dB of a decay of 3.14 s


def _held_take_s() -> float:
    return BURST_AT_S + HOLD_S + LATE_AFTER_S + LATE_S + 0.1


def _late(takes: Takes, name: str) -> tuple[np.ndarray, np.ndarray, int, slice]:
    """The late tail after held noise: from LATE_AFTER_S after the noise ends, LATE_S long."""
    left, right, sr = takes.stereo(name)
    start = burst_onset(np.abs(left) + np.abs(right), sr) + int((HOLD_S + RELEASE_TAIL_S + LATE_AFTER_S) * sr)
    stop = start + int(LATE_S * sr)
    if stop > len(left):
        raise MissingTake(f"'{name}' ends {(stop - len(left)) / sr:.2f} s before the late tail does")
    return left, right, sr, slice(start, stop)


# A click of white noise, on the left side only, through a reverb at a mix
# of a half: the left side holds the click and, from the first reflection
# on, what the reverb makes of it; the right side holds the reverb alone.
# So one take has what went in and what came out, and the reverb's answer
# to a single sample is the one over the other (room.response_from).
CLICK_ATTACK_S = 0.001   # the shortest the envelope has
CLICK_DECAY_S = 0.001    # 43 dB down after this, 59 dB when the first reflection comes
CLICK_HOLD_S = 0.05      # the note is let go long after its envelope has ended it
CLICK_LEAD = 16          # samples before the click is found that are taken with it
CLICK_MIX = 0.5
HARD_LEFT = -1.0


def _colour_take_s() -> float:
    return BURST_AT_S + LATE_AFTER_S + LATE_S + 0.3


def play_colour(rig: Rig) -> None:
    # No damping: every frequency decays alike, so the tail flattened in time is even in every band.
    rig.set(NOISE_COLOR, WHITE)
    rig.set(OSC_PAN, HARD_LEFT)
    rig.set(ENV_ATTACK, CLICK_ATTACK_S)
    rig.set(ENV_DECAY, CLICK_DECAY_S)
    rig.set(ENV_SUSTAIN, 0.0)
    try:
        room(rig, knob=0.3, damping=0.0, mix=CLICK_MIX)
        rig.record("rev_colour", _colour_take_s(), during=lambda started: burst(rig, started, hold=CLICK_HOLD_S), from_onset=True)
    finally:
        rig.set(NOISE_COLOR, PINK)
        rig.set(OSC_PAN, 0.0)
        rig.set(ENV_DECAY, 0.05)
        rig.set(ENV_SUSTAIN, 1.0)


def click_and_answer(takes: Takes, name: str, kind: int = 0) -> dict:
    """The click of a take and what the reverb answered a single sample with, on each side.

    `click` (the left side up to the first reflection of the click's first
    sample), `left` and `right` (the answers, from the click's start on),
    `sr`, and for the judge `click_end_db` (the click's level where it is
    cut, against its peak) and `right_dry_db` (the right side while the
    click sounds, against the click: the dry sound must not be there).
    """
    left, right, sr = takes.stereo(name)
    found = burst_onset(np.abs(left), sr)
    start = max(0, found - CLICK_LEAD)
    # The click's first sample lies a few samples before where it is found;
    # its first reflection comes ER_TAPS[kind][0] samples after it.
    stop = found + ER_TAPS[kind][0] - 8
    click = left[start:stop]
    peak = float(np.max(np.abs(click)))
    wet_left = left[start:].copy()
    wet_left[:stop - start] = 0.0
    wet_right = right[start:]
    return {
        "click": click, "sr": sr,
        "left": response_from(click, wet_left, sr), "right": response_from(click, wet_right, sr),
        "click_end_db": 20.0 * math.log10(max(float(np.max(np.abs(click[-8:]))), 1e-12) / peak),
        "right_dry_db": 20.0 * math.log10(max(float(np.max(np.abs(wet_right[:stop - start]))), 1e-12) / peak),
    }


def judge_colour(takes: Takes) -> list[Reading]:
    got = click_and_answer(takes, "rev_colour")
    sr = got["sr"]
    late = slice(int(LATE_AFTER_S * sr), int((LATE_AFTER_S + LATE_S) * sr))
    if late.stop > len(got["left"]):
        raise MissingTake(f"'rev_colour' ends {(late.stop - len(got['left'])) / sr:.2f} s before the late tail does")
    modes_per_hz = sum(lengths(0, 0.5)) / sr
    bin_hz = 1.5 * sr / 4096  # what a bin of lines_over_envelope holds (Hann, 4096 samples)
    here = "audio_ears/suites/reverb.py (play_colour, click_and_answer)"
    readings = [
        # The controls: what is taken for the click is the click, whole, and
        # the right side holds none of it. Through the loop the floor of the
        # path lies under both.
        at_most("the click has ended where it is cut (before its first reflection)", got["click_end_db"],
                nine=takes.limit(-40.0, -30.0), ten=takes.limit(-50.0, -40.0), unit="dB", where=here,
                hint="against its peak; what is left of it there is taken for the reverb's"),
        at_most("the right side while the click sounds (the dry sound is on the left only)", got["right_dry_db"],
                nine=takes.limit(-40.0, -30.0), ten=takes.limit(-60.0, -40.0), unit="dB", where=here,
                hint="against the click's peak; dry sound on the right would be read as an answer at once"),
    ]
    for side in ("left", "right"):
        lines = lines_over_envelope(got[side][late], sr)
        # A colourless tail (noise of a smooth spectrum) passes `chance_db`
        # in one run of a hundred, from the degrees of freedom of the Welch
        # average alone: a 10 up to there, a 9 up to a line twice that power.
        # The hall as it is built read 3.5 to 4.1 dB (its lines move with
        # the modulation; 2026-11-26), with diffusers that were combs 10 to
        # 14 dB.
        readings.append(at_most(
            f"{side}: the strongest line of the late tail over its neighbours (at {lines['at_hz']:.0f} Hz)",
            lines["strongest_db"], nine=lines["chance_db"] + 3.0, ten=lines["chance_db"], unit="dB",
            where=f"{WHERE} (apply_input_diffusion, mix_lines, line_lengths)",
            hint=f"a colourless tail reaches {lines['chance_db']:.1f} dB in one of {lines['bins']:.0f} bins by chance "
                 f"({lines['dof']:.0f} degrees of freedom); lines all over: too few modes (the hall holds "
                 f"{modes_per_hz:.2f} a hertz at size 0.5, {modes_per_hz * bin_hz:.0f} in a bin); lines in a row "
                 "of even steps: a comb in front of the lines (a diffuser that is no allpass); one line: a mode "
                 "that rings on (lines of a common length)"))
    return readings


# ── 4: the two sides of the tail ────────────────────────────────────────

def play_stereo(rig: Rig) -> None:
    room(rig, knob=0.3, damping=0.3)
    rig.record("rev_stereo", _held_take_s(), during=lambda started: burst(rig, started, hold=HOLD_S), from_onset=True)


def judge_stereo(takes: Takes) -> list[Reading]:
    left, right, sr, late = _late(takes, "rev_stereo")
    corr = channel_correlation(left[late], right[late], sr)
    where = (f"{WHERE} (mix_lines; process_sample: the output taps, l = t0 + t1 - t2 + t3 + 0.2 t5, "
             "r = t4 - t5 + t6 + t7 + 0.2 t1)")
    readings = [
        # In the late field of a good hall the sides correlate by 0.1 to 0.3
        # (IACC_late); the just noticeable difference is about 0.075. A tail
        # that does not correlate reads about 0.1 over 97 lags by chance.
        at_most("late tail: the largest correlation of the sides within 1 ms (IACC)", corr["iacc"],
                nine=0.3, ten=0.2, unit="", where=where,
                hint=f"at {corr['lag_ms']:+.2f} ms; the sides are sums of different lines, and are to be apart"),
        # Below zero the mono sum loses: -0.1 is 0.46 dB, -0.2 is 0.97 dB.
        at_least("late tail: the correlation of the sides at the same moment", corr["at_zero"],
                 nine=-0.2, ten=-0.1, unit="", where=where,
                 hint="below zero the sides cancel in mono: a line taken with a minus on one side and a plus on the other"),
    ]
    for centre in OCTAVES_HZ:
        loss = mono_loss_db(octave_band(left, sr, centre)[late], octave_band(right, sr, centre)[late])
        # One step of a level's just noticeable difference (1 dB) for a 9; a
        # band of sides that do not correlate scatters by 1 / sqrt(2 B D)
        # in correlation, 0.27 dB at 125 Hz over 1.5 s.
        readings.append(at_most(f"late tail: what the mono sum loses at {_hz(centre)}", loss,
                                nine=1.0, ten=0.5, unit="dB", where=where,
                                hint="L + R against L^2 + R^2: the sides cancel in this band"))
    return readings


# ── 5: what is left when the tail has died away ─────────────────────────

IDLE_KNOB = 0.1          # 1.18 s
IDLE_AFTER_S = 3.0       # 150 dB of that decay
IDLE_S = 1.0


def play_idle(rig: Rig) -> None:
    room(rig, knob=IDLE_KNOB, damping=0.0)
    rig.record("rev_idle", BURST_AT_S + BURST_S + IDLE_AFTER_S + IDLE_S + 0.1, during=lambda started: burst(rig, started), from_onset=True)


def judge_idle(takes: Takes) -> list[Reading]:
    left, right, sr = takes.stereo("rev_idle")
    start = burst_onset(np.abs(left) + np.abs(right), sr) + int((BURST_S + IDLE_AFTER_S) * sr)
    quiet = slice(start, min(len(left), start + int(IDLE_S * sr)))
    if quiet.stop - quiet.start < int(0.5 * sr):
        raise MissingTake("'rev_idle' ends before the reverb has died away")
    left_by_law = 60.0 * IDLE_AFTER_S / decay_s(IDLE_KNOB)
    if takes.path == UR22:
        calibration = takes.calibration or {}
        if missing := unmeasured_floors(calibration):
            raise MissingTake(f"the calibration holds no floor of the UR22 loop ({', '.join(missing)})")
        # Each side by its own floor, and the mean: what is left on one side is 6 dB less in the mean, and what is
        # left on one against the other is nothing there.
        over, floor, where = max((audible_rms_db(part, sr) - float(calibration[FLOORS[side]]), float(calibration[FLOORS[side]]), side) for side, part in (
            ("mean", (left[quiet] + right[quiet]) * 0.5), ("left", left[quiet]), ("right", right[quiet])))
        where = "mean of both sides" if where == "mean" else f"{where} side"
        # The loop's own floor is the limit of what it resolves: a 10 where
        # the reverb adds less than a tenth of it (0.5 dB), a 9 a quarter (1 dB).
        return [at_most("the reverb after its tail has died away, over the floor of the loop", over,
                        nine=1.0, ten=0.5, unit="dB", where=f"{WHERE} (process_sample)",
                        hint=f"{where}; the loop alone reads {floor:.1f} dB there (calibration, cal_silence); the tail is "
                             f"{left_by_law:.0f} dB down by Decay")]
    level = max(band_level_db(left[quiet], sr), band_level_db(right[quiet], sr))
    # A resting reverb gives digital silence. Below -140 dBFS nothing reaches
    # a 24-bit converter (its last bit is -144), below -120 nothing is above
    # the noise of the best of them.
    return [at_most(f"level 20 Hz-20 kHz of the louder side {IDLE_AFTER_S:g} s after the burst "
                    f"(the tail is {left_by_law:.0f} dB down by Decay)", level,
                    nine=-120.0, ten=-140.0, unit="dBFS", where=f"{WHERE} (process_sample; set_decay)",
                    hint="what does not die away: a loop that holds, a constant offset, denormals; or the tail "
                         "rings longer than Decay says (1-DecayTime)")]


# ── 6: the controls turned under a held sine ────────────────────────────

TURNS = ((1.0, SIZE, 0.3, "size 0.8 to 0.3", "set_size, process_sample: size_fade"),
         (2.0, DECAY, 0.9, "decay 0.7 to 0.9", "aim_absorption, settle2 of gains_now"),
         (3.0, DAMPING, 0.8, "damping 0.3 to 0.8", "aim_absorption, settle2 of damp_now"),
         (4.0, TYPE, 1, "type hall to room", "process_sample: switch_now"))
SINE_NOTE = 76  # 659 Hz


# The room rings up on a held sine, by how much depends on where its modulation
# stands. Above 0.9 the output stage of the engine rounds the tops (engine.zig,
# process): a bend as well, but not the reverb's, which is what is measured.
TURNED_LEVEL = 0.5
KNEE = 0.90


def play_turned(rig: Rig) -> None:
    rig.set(OSC_WAVE, WAVE_SINE)
    rig.set(OSC_LEVEL, TURNED_LEVEL)
    room(rig, size=0.8, knob=0.7, damping=0.3)
    rig.note_on(SINE_NOTE, 100)
    try:
        rig.settle(2.0)  # the tail has built up

        def turn(started: float) -> None:
            for at, param, value, *_ in TURNS:
                rig.at(started, at)
                rig.set(param, value)

        rig.record("rev_turned", 5.2, during=turn, from_onset=False)
    finally:
        rig.note_off(SINE_NOTE)


def judge_turned(takes: Takes) -> list[Reading]:
    left, right, sr = takes.stereo("rev_turned")
    peak = max(float(np.max(np.abs(side))) for side in (left, right))
    if peak >= KNEE:
        raise MissingTake(f"'rev_turned' reaches {peak:.2f}: from {KNEE:g} on the output stage rounds the tops, "
                          "and what bends then is not the reverb alone")
    # Not a share of the peak that is asked for, only that there is a sine: the floor of a loop stands near 1e-4.
    silent = [name for name, side in (("left", left), ("right", right)) if float(np.max(np.abs(side))) < 0.01]
    if silent:
        raise MissingTake(f"'rev_turned' holds no sine on the {' and the '.join(silent)}")
    moments = [at for at, *_ in TURNS]
    # Held against what a sine bends by, not against the start of the take: the
    # room has not rung up there, and over a loop its floor bends more than the
    # sine does. Each side by itself: a step on one is half as high in their sum.
    steady = sine_bend(440.0 * 2.0 ** ((SINE_NOTE - 69) / 12.0), sr)
    sides = [turned_without_step(side, sr, moments, steady=steady)["against"] for side in (left, right)]
    # A sine bends by its level times the square of its frequency and no
    # more; 15 % over that is the measurement (step_score), a
    # half more is a step that can be seen and not yet heard.
    return [at_most(f"{label} under a held 659 Hz sine, {side}: the sharpest bend against that of the sine", ratio,
                    nine=1.5, ten=1.15, unit="x", where=f"{WHERE} ({place})",
                    hint="a control that jumps instead of gliding or fading")
            for side, against in zip(("left", "right"), sides)
            for (_at, _param, _value, label, place), ratio in zip(TURNS, against)]


# ── 7-12: each type as its tables say ───────────────────────────────────

TYPE_KNOB, TYPE_DAMPING = 0.1, 0.5
TYPE_BANDS = (250.0, 500.0, 1000.0, 2000.0, 4000.0, 8000.0)
ONSET_SIZE = 1.0         # the late reverb sets in after the early reflections have ended
ONSET_TAKE_S = BURST_AT_S + 0.4


def play_type(kind: int):
    name = TYPES[kind]

    def play(rig: Rig) -> None:
        # The structure: white noise hard left, half dry. The right holds
        # only the reverb, the left the dry burst first.
        rig.set(NOISE_COLOR, WHITE)
        rig.set(OSC_PAN, -1.0)
        room(rig, kind=kind, size=ONSET_SIZE, knob=TYPE_KNOB, damping=TYPE_DAMPING, mix=0.5)
        rig.record(f"rev_type_{name}_onset", ONSET_TAKE_S, during=lambda started: burst(rig, started), from_onset=True)
        # The decay: pink noise in the middle, all wet, at the size of the default.
        rig.set(NOISE_COLOR, PINK)
        rig.set(OSC_PAN, 0.0)
        room(rig, kind=kind, size=0.5, knob=TYPE_KNOB, damping=TYPE_DAMPING)
        rig.record(f"rev_type_{name}_decay", decay_take_s(decay_s(TYPE_KNOB)), during=lambda started: burst(rig, started), from_onset=True)

    return play


def _first_above(signal: np.ndarray, level: float, start: int = 0) -> int | None:
    hits = np.nonzero(np.abs(signal[start:]) > level)[0]
    return start + int(hits[0]) if len(hits) else None


def type_structure(takes: Takes, kind: int) -> list[Reading]:
    """Where the first early reflection and the late reverb come, after the burst."""
    name = TYPES[kind]
    left, right, sr = takes.stereo(f"rev_type_{name}_onset")
    before = int((BURST_AT_S - 0.1) * sr)
    # Before the burst both sides are digital silence; a level there is the threshold.
    dry = _first_above(left, max(1e-12, 4.0 * float(np.max(np.abs(left[:before])))))
    wet = _first_above(right, max(1e-12, 4.0 * float(np.max(np.abs(right[:before])))))
    if dry is None or wet is None:
        raise MissingTake(f"'rev_type_{name}_onset' holds no burst")
    taps = ER_TAPS[kind]
    first = taps[0]
    dry_only = slice(dry, dry + first - 1)
    readings = [
        near(f"{name}: the first early reflection on the right, after the burst", wet - dry, first,
             nine=0.5, ten=0.1, unit="samples", where=f"{WHERE} (process_early_reflections, ER_TAP_POSITIONS)",
             hint="a tap of t is to read the sample t behind the one just written; the write position moves on before the taps are read"),
        # The control: hard left, the right is silent until the reverb answers.
        at_most(f"{name}: right against left while only the dry burst sounds", level_db(right[dry_only]) - level_db(left[dry_only]),
                nine=-100.0, ten=-120.0, unit="dB", where="src/engine/engine.zig (equal-power pan of oscillator 1)"),
    ]
    # The late reverb on the left: line 0, the shortest, after the predelay.
    # Above 1 kHz, where the early reflections of the burst's last samples
    # (through the input's DC blocker, slow) do not reach.
    p, d0, wobble = predelay(ONSET_SIZE), lengths(kind, ONSET_SIZE)[0], mod_depth(ONSET_SIZE)
    expected = p + d0
    high = sosfilt(butter(4, 1000.0, btype="high", fs=sr, output="sos"), left)
    early_end = dry + int((BURST_S + RELEASE_TAIL_S + TIMING_S + 0.005) * sr) + taps[-1]
    gap_end = dry + expected - int(wobble) - 50
    where = f"{WHERE} (set_size: predelay and TYPE_DELAYS; read_delay_modulated)"
    hint = (f"predelay {p} and the shortest line {d0} at size {ONSET_SIZE:g}; the modulation moves the read point by up "
            f"to {wobble:g} samples, the millisecond the burst takes to rise a few more")
    if gap_end - early_end < 64:
        return readings + [near(f"{name}: the late reverb on the left, after the burst", math.nan, expected,
                                nine=wobble + 24, ten=wobble + 12, unit="samples", where=where,
                                hint="the early reflections still sound where the late reverb is to begin")]
    quiet = max(1e-12, 4.0 * float(np.max(np.abs(high[early_end:gap_end]))))
    late = _first_above(high, quiet, gap_end)
    # A type built from another type's table is 230 samples off at least.
    readings.append(near(f"{name}: the late reverb on the left, after the burst", math.nan if late is None else late - dry,
                         expected, nine=wobble + 24, ten=wobble + 12, unit="samples", where=where, hint=hint))
    return readings


def judge_type(kind: int):
    name = TYPES[kind]

    def judge(takes: Takes) -> list[Reading]:
        # The structure is read to the sample, which the converters of the
        # loop smear (their filters ring ahead of an edge): engine only.
        readings = type_structure(takes, kind) if takes.path == INTERNAL else []
        bands, sr = octave_decays(takes, f"rev_type_{name}_decay", TYPE_BANDS, kind=kind)
        by_law = law(kind, 0.5, TYPE_KNOB, TYPE_DAMPING, sr)
        setting = f"{name}, decay {TYPE_KNOB:g}, damping {TYPE_DAMPING:g}"
        for centre, got in bands.items():
            lawful = model_band_t60(by_law, centre, sr)
            low = centre in LOW_BANDS
            readings += band_readings(setting, centre, got, decay_s(TYPE_KNOB) if low else lawful,
                                      where=f"{WHERE} (take_type, set_size, aim_absorption)",
                                      hint=f"every type decays by the same law with its own lines; the law gives {lawful:.2f} s here",
                                      curvature=None if low else model_curvature(by_law, centre, sr),
                                      grain=grain_s(kind))
        return readings

    return judge


TYPE_CHECKS = [
    Check(f"{7 + kind}-Type{name.capitalize()}", "quality", play_type(kind), judge_type(kind),
          (f"rev_type_{name}_onset", f"rev_type_{name}_decay"),
          about=f"{name}: early reflection and late reverb where its tables put them, and the law of decay")
    for kind, name in enumerate(TYPES)
]


CHECKS = [
    Check("1-DecayTime", "hard", play_decay, judge_decay, tuple(f"rev_decay_{round(k * 100)}" for k in DECAYS),
          about="every octave from 125 Hz to 8 kHz rings 0.2 + 9.8 d seconds without damping"),
    Check("2-Damping", "quality", play_damping, judge_damping, (*(_damped_name(k, d) for k, d in DAMPED), RINGING),
          about="the lows ring as Decay says, the highs by the damping's law"),
    Check("3-Colour", "quality", play_colour, judge_colour, ("rev_colour",),
          about="no line of the reverb's answer to a click stands out of its neighbours more than chance allows"),
    Check("4-Stereo", "quality", play_stereo, judge_stereo, ("rev_stereo",),
          about="the sides of the late tail are apart and do not cancel in mono"),
    Check("5-IdleFloor", "hard", play_idle, judge_idle, ("rev_idle",),
          about="silence once the tail has died away"),
    Check("6-Turned", "hard", play_turned, judge_turned, ("rev_turned",),
          about="size, decay, damping and type turned under a held sine leave no step"),
    *TYPE_CHECKS,
    Check("13-TypeCharacter", "quality",
          not_built=("the six types differ only in the lengths of their lines, diffusers and early taps (tables from "
                     "March, reverb_fdn.zig:56-81); what makes a spring (the dispersion of its coils), a plate (no "
                     "room, dense at once) or a cathedral (late, slow to build), and the colour and echo density "
                     "of each, are not built", 531)),
    Check("14-Convolution", "quality",
          not_built=("the convolution reverb (src/dsp/effects/reverb_conv.zig) is not taken into the engine and "
                     "has no control", None)),
]


def get_result_recording_map() -> dict[str, list[str]]:
    return recording_map(CHECKS)


def run_reverb_suite(adapter: TransportAdapter, calibration: dict, test_filter: set[str] | None = None) -> list[dict]:
    """Run the checks of the reverb (all, or those named in `test_filter`)."""
    return run_checks(adapter, calibration, CHECKS, test_filter=test_filter, prepare=prepare)
