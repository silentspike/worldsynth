"""What a voice has of its own (#541): filter and mod envelope, velocity, mono and glide, MPE.

Every value here follows from the specification of #541 and is written
down for every sample (analyzers/objective/courses.py); a check holds what
the engine plays against it:

- the filter envelope moves the cutoff of a voice by `amount` octaves at
  its top: cutoff 2^(amount_eff fenv(t)), amount_eff = amount (1 - fv + fv vel_c).
  A sine above the cutoff of the SVF at resonance 0 names the cutoff by its
  level (|H| = 1 / (1 + x^2)), 9 to 12 dB for each octave;
- the mod envelope moves the pitch through the matrix (an amount of 1 is
  200 cents): the pitch of every period of a sine against the course;
- velocity: vel_c = (v/127)^(4^-k), the level 1 - va + va vel_c, and each
  note of a chord its own (they all had the last note's);
- mono and legato: one voice, envelopes again from where they are (mono)
  or not at all (legato), the note the priority names;
- glide: a segment from the old pitch to the new, in semitones, c = 5 curve,
  in its time (or its time an octave);
- MPE: what comes on a member channel belongs to its note alone.

Notes and controllers that need a channel, pressure or the velocity prefix
go to the engine as MIDI bytes (core/midi_wire.py); the rest as every suite
plays. Every reading names where in the engine its value comes from.
"""
from __future__ import annotations

import math

import numpy as np

from ..analyzers.objective import courses as co
from ..core import midi_wire as mw
from ..core.checks import INTERNAL, UR22, Check, Rig, Takes, recording_map, run_checks
from ..core.reading import Reading, at_least, at_most, near
from ..core.transport import TransportAdapter

# ParamIDs (src/engine/param.zig; 273 to 296 from #541).
OSC_WAVE, OSC_LEVEL = 10, 13
FILTER_BYPASS, FILTER_TYPE, CUTOFF, RESONANCE, DRIVE = 28, 30, 31, 32, 33
FILTER_MODE, FILTER_MORPH = 38, 39
AMP_ATTACK, AMP_DECAY, AMP_SUSTAIN, AMP_RELEASE = 40, 41, 42, 43
KEYTRACK = 48
BEND_RANGE = 216
MATRIX = 220  # slot s: source 220 + 3 s, target + 1, amount + 2
FENV_AMOUNT, FENV_ATTACK, FENV_DECAY, FENV_SUSTAIN, FENV_RELEASE, FENV_VELOCITY, FENV_CURVE = range(273, 280)
FENV_ATTACK_CURVE = 295
MENV_ATTACK, MENV_DECAY, MENV_SUSTAIN, MENV_RELEASE, MENV_CURVE = range(280, 285)
MENV_ATTACK_CURVE = 296
VEL_CURVE, VEL_AMP = 285, 286
VOICE_MODE, MONO_PRIORITY, GLIDE_TIME, GLIDE_LEGATO, GLIDE_RATE, GLIDE_CURVE = range(287, 293)
MPE_ON, MPE_BEND_RANGE = 293, 294

WAVE_SINE = 0
POLY, MONO, LEGATO = 0, 1, 2
LAST, LOW, HIGH = 0, 1, 2
# Sources and targets of the matrix (src/engine/voice_mod.zig).
SRC_VELOCITY, SRC_PRESSURE, SRC_MOD_ENV, SRC_SLIDE, SRC_NOTE, SRC_RANDOM = 4, 5, 15, 16, 17, 18
TGT_CUTOFF, TGT_PITCH, TGT_LEVEL = 0, 2, 3
PITCH_CENTS_PER_AMOUNT = 200.0
# The attack curve whose c is ln 3, the charge of a capacitor towards 1.5 (param.ATTACK_CURVE_ANALOG).
ATTACK_CURVE_ANALOG = math.log(3.0) / co.CURVE_C

# Where the values come from.
MOD_ENV = "src/dsp/mod_envelope.zig"
FILTER_TRACK = "src/dsp/filter_track.zig"
VOICE_MOD = "src/engine/voice_mod.zig"
MONO_ZIG = "src/engine/mono.zig"
MPE_ZIG = "src/engine/mpe.zig"
VOICE_ENVELOPE = "src/dsp/envelope.zig"

NOTE_AT_S = 0.15  # every recording begins with this much silence


# ── how a check plays ──────────────────────────────────────────────────

ATTACK_S = 0.001
# The period measure (a zero-phase band of 300 to 1200 Hz, then the
# crossings) settles 3 ms after a note's attack: an ideal sine gliding from
# C5, its attack of 1 ms, measured from 2 ms after the strike up to 13 ct off
# (the period that held the attack, as 15-PolyGlide measured -14 ct on both
# paths), from 4 ms within 1.8 ct, whatever its phase (the test of it).
MEASURE_SETTLE_S = 0.003


def prepare(rig: Rig) -> None:
    """A sine, no filter, a quick envelope; everything of #541 at rest."""
    rig.set(OSC_WAVE, WAVE_SINE)
    rig.set(OSC_LEVEL, 0.5)
    rig.set(FILTER_BYPASS, 1)
    rig.set(KEYTRACK, 0.0)
    rig.set(DRIVE, 0.0)
    amp(rig, ATTACK_S, 0.05, 1.0, 0.01)
    for pid, value in ((FENV_AMOUNT, 0.0), (FENV_VELOCITY, 0.0), (FENV_CURVE, 1.0), (FENV_ATTACK_CURVE, ATTACK_CURVE_ANALOG),
                       (MENV_CURVE, 1.0), (MENV_ATTACK_CURVE, ATTACK_CURVE_ANALOG), (VEL_CURVE, 0.0), (VEL_AMP, 1.0),
                       (VOICE_MODE, POLY), (MONO_PRIORITY, LAST), (GLIDE_TIME, 0.0), (GLIDE_LEGATO, 0), (GLIDE_RATE, 0),
                       (GLIDE_CURVE, 0.0), (MPE_ON, 0), (MPE_BEND_RANGE, 48.0), (BEND_RANGE, 2.0)):
        rig.set(pid, value)
    rig.settle(0.3)


def amp(rig: Rig, attack: float, decay: float, sustain: float, release: float) -> None:
    rig.set(AMP_ATTACK, attack)
    rig.set(AMP_DECAY, decay)
    rig.set(AMP_SUSTAIN, sustain)
    rig.set(AMP_RELEASE, release)


def route(rig: Rig, slot: int, source: int, target: int, amount: float) -> None:
    base = MATRIX + 3 * slot
    rig.set(base, source)
    rig.set(base + 1, target)
    rig.set(base + 2, amount)


def lowpass(rig: Rig, cutoff_hz: float) -> None:
    """Filter 1 as the SVF low-pass at resonance 0, nothing else in the way."""
    rig.set(FILTER_BYPASS, 0)
    rig.set(FILTER_TYPE, 0)
    rig.set(FILTER_MODE, 0)
    rig.set(FILTER_MORPH, 0.0)
    rig.set(RESONANCE, 0.0)
    rig.set(CUTOFF, cutoff_hz)


def score(rig: Rig, started: float, events) -> None:
    """Each (seconds into the recording, action) in turn."""
    for at, action in events:
        rig.at(started, at)
        action()


def held(rig: Rig, name: str, note: int, velocity: int, hold_s: float, seconds: float) -> None:
    """One note from NOTE_AT_S for `hold_s`."""
    rig.record(name, seconds, during=lambda started: score(rig, started, (
        (NOTE_AT_S, lambda: rig.note_on(note, velocity)),
        (NOTE_AT_S + hold_s, lambda: rig.note_off(note)))))


def keys(rig: Rig, name: str, seconds: float, events) -> None:
    """Keys struck and let go at their times: (seconds, note, velocity or None to let go)."""
    def play(started: float) -> None:
        score(rig, started, [(at, (lambda n=note, v=vel: rig.note_on(n, v)) if vel is not None else
                                   (lambda n=note: rig.note_off(n))) for at, note, vel in events])
    rig.record(name, seconds, during=play)


def midi_score(rig: Rig, name: str, seconds: float, events) -> None:
    """MIDI bytes at their times, over the MIDI connection (one order for all of them)."""
    wire = mw.shared()
    rig.record(name, seconds, during=lambda started: score(
        rig, started, [(at, (lambda m=messages: wire.send(*m))) for at, *messages in events]))


# ── how a check reads ──────────────────────────────────────────────────

def capture_onset(takes: Takes, name: str) -> int | None:
    """The first sample of the note in the engine's own capture.

    The UR22 copy is aligned to the capture sample for sample
    (capture.load_ur22_segment); before the note it holds the converter's
    noise, the capture holds digital silence.
    """
    internal = takes if takes.path == INTERNAL else Takes(INTERNAL, takes.calibration, takes.sr)
    mono, sr = internal.mono(name)
    return co.first_sound(mono, sr)


def capture_starts(takes: Takes, name: str) -> list[int]:
    internal = takes if takes.path == INTERNAL else Takes(INTERNAL, takes.calibration, takes.sr)
    mono, sr = internal.mono(name)
    return co.sound_starts(mono, sr)


def periods(takes: Takes, name: str, mono: np.ndarray, sr: int, low: float, high: float) -> tuple[np.ndarray, np.ndarray]:
    """The periods of a take: the capture as it is; the copy through the loop
    through a band-pass (its noise), each period's frequency then corrected
    by what the same band-pass does to the capture at that moment.

    The band-pass rings where a note starts and where its pitch moves fast:
    the capture of a glide from C5 read through 300 to 1200 Hz is 13.8
    cents off 2 ms after the strike, read as it is 0.08 (15-PolyGlide, UR22
    7.8 for an engine right to a tenth of a cent). What the loop itself does
    to the pitch (a clock off, samples lost) is in the copy, not in the
    capture, and stays.
    """
    if takes.path != UR22:
        return co.periods(mono, sr)
    edges, hz = co.periods(mono, sr, (low, high))
    internal = Takes(INTERNAL, takes.calibration, takes.sr)
    x, _ = internal.mono(name)
    raw_edges, raw_hz = co.periods(x, sr)
    banded_edges, banded_hz = co.periods(x, sr, (low, high))
    if len(hz) == 0 or len(raw_hz) == 0 or len(banded_hz) == 0:
        return edges, hz
    middle = lambda e: (e[:-1] + e[1:]) / 2.0
    at = middle(edges)
    ratio = np.interp(at, middle(raw_edges), raw_hz) / np.interp(at, middle(banded_edges), banded_hz)
    return edges, hz * ratio


def amplitude(x: np.ndarray) -> float:
    """The amplitude of a single sine from its rms (over a hundred periods and more: to a thousandth of a dB).

    About the mean of the window: the analog loop wanders below 20 Hz, and
    an offset of -89 dBFS beside the softest note (-75 dBFS) read 0.17 dB
    too loud, more than the 0.15 dB the velocity curve is held to.
    """
    x = np.asarray(x, dtype=np.float64)
    return math.sqrt(2.0) * float(np.std(x)) if len(x) else math.nan


def window(x: np.ndarray, sr: int, start: int | None, from_s: float, to_s: float) -> np.ndarray:
    if start is None:
        return np.zeros(0)
    return x[start + int(from_s * sr): start + int(to_s * sr)]


def db(ratio: float) -> float:
    """A ratio in dB; nothing (0) is minus infinity, which scores 0 as NaN does."""
    ratio = float(ratio)
    if math.isnan(ratio):
        return math.nan
    return 20.0 * math.log10(ratio) if ratio > 0.0 and math.isfinite(ratio) else -math.inf


def db_of(a: float, b: float) -> float:
    """a against b in dB; NaN where there is no b to hold it against."""
    a, b = float(a), float(b)
    if not (math.isfinite(a) and math.isfinite(b)) or b <= 0.0:
        return math.nan
    return db(a / b)


def cents_off(hz: float, target_hz: float) -> float:
    return 1200.0 * math.log2(hz / target_hz) if hz > 0.0 and target_hz > 0.0 else math.nan


def vel_c(velocity: int, curve: float = 0.0) -> float:
    """A MIDI velocity bent by the velocity curve: (v/127)^(4^-k)."""
    return (velocity / 127.0) ** (4.0 ** (-curve))


def heard_against(heard: list[dict], expected: list[int], what: str, where: str, takes: Takes) -> list[Reading]:
    """The notes heard one after the other against those expected, position by position."""
    readings = []
    for k, note in enumerate(expected):
        if k < len(heard):
            off = (heard[k]["note"] - note) * 100.0 + heard[k]["cents"]
        else:
            off = math.nan
        readings.append(near(f"{what}: note {k + 1} heard against key {note}", off, 0.0,
                             nine=takes.limit(5.0, 8.0), ten=takes.limit(1.0, 2.0), unit="ct", where=where,
                             hint="one voice, the key the priority names" if math.isfinite(off)
                             else "fewer single notes heard than played: two at once, or none"))
    readings.append(at_most(f"{what}: notes heard beyond the {len(expected)} expected", max(0, len(heard) - len(expected)),
                            nine=0.5, ten=0.1, unit="notes", where=where))
    return readings


# ── 1: the filter envelope moves the cutoff along its course ────────────

SWEEP_CUTOFF_HZ = 200.0
SWEEP_OCTAVES = 5.0           # 200 Hz to 6400 Hz at the top
SWEEP_A, SWEEP_D, SWEEP_R = 0.001, 0.3, 0.3
# Sines above the cutoff, each where the course puts it 1.5 to 13 times
# above (3.5 to 45 dB down): together they cover 200 Hz to 5.6 kHz.
SWEEP_PROBES = (84, 96, 108, 120)   # 1046.5, 2093, 4186, 8372 Hz
# Held at a sustain: the cutoff stands still and is read over 400 ms. The
# decay is short there (10 ms), so the envelope is at its sustain from the start.
SWEEP_HOLDS = (("full", 1.0, 120), ("half", 0.5, 96))
HOLD_DECAY = 0.01


def fenv(rig: Rig, amount: float, attack: float, decay: float, sustain: float, release: float,
         velocity: float = 0.0, curve: float = 1.0) -> None:
    rig.set(FENV_AMOUNT, amount)
    rig.set(FENV_ATTACK, attack)
    rig.set(FENV_DECAY, decay)
    rig.set(FENV_SUSTAIN, sustain)
    rig.set(FENV_RELEASE, release)
    rig.set(FENV_VELOCITY, velocity)
    rig.set(FENV_CURVE, curve)
    rig.set(FENV_ATTACK_CURVE, ATTACK_CURVE_ANALOG)


def probe_pair(rig: Rig, name: str, note: int, velocity: int = 100, hold_s: float = 0.5) -> None:
    """The probe through the filter, and the same note with the filters out (its level as it is)."""
    rig.set(FILTER_BYPASS, 1)
    rig.settle(0.1)
    held(rig, f"{name}_ref", note, velocity, hold_s, NOTE_AT_S + hold_s + 0.15)
    rig.set(FILTER_BYPASS, 0)
    rig.settle(0.1)
    held(rig, name, note, velocity, hold_s, NOTE_AT_S + hold_s + 0.15)


def play_fenv_sweep(rig: Rig) -> None:
    lowpass(rig, SWEEP_CUTOFF_HZ)
    fenv(rig, SWEEP_OCTAVES, SWEEP_A, SWEEP_D, 0.0, SWEEP_R)
    rig.settle(0.2)
    for probe in SWEEP_PROBES:
        probe_pair(rig, f"vr_fenv_sweep_{probe}", probe)
    rig.set(FENV_DECAY, HOLD_DECAY)
    for tag, sustain, probe in SWEEP_HOLDS:
        rig.set(FENV_SUSTAIN, sustain)
        rig.settle(0.2)
        held(rig, f"vr_fenv_{tag}_{probe}", probe, 100, 0.6, NOTE_AT_S + 0.75)


def reference_amplitude(takes: Takes, name: str) -> float:
    """The level of the probe with the filters out, from 50 ms after its start to 400 ms."""
    mono, sr = takes.mono(name)
    onset = capture_onset(takes, name)
    piece = window(mono, sr, onset, 0.05, 0.4)
    return amplitude(piece) if len(piece) else math.nan


def held_cutoff(takes: Takes, name: str, probe: int, ref_amp: float) -> float:
    """The cutoff that the level of the probe names while the envelope holds."""
    mono, sr = takes.mono(name)
    piece = window(mono, sr, capture_onset(takes, name), 0.15, 0.55)
    if not len(piece) or not ref_amp > 0.0:
        return math.nan
    gain = amplitude(piece) / ref_amp
    if not 0.0 < gain < 1.0:
        return math.nan
    return float(co.svf_lowpass_cutoff(gain, co.note_hz(probe), sr))


def judge_fenv_sweep(takes: Takes) -> list[Reading]:
    """The course 200 * 2^(5 v(t)), v the envelope (attack 1 ms, c = ln 3; decay 300 ms to 0, c = 5).

    Held at a sustain of 1 the cutoff is 200 * 2^5 = 6400 Hz, at 0.5 it is
    200 * 2^2.5 = 1131.4 Hz (an envelope that moved the cutoff in Hz, not in
    octaves, would be at 3300 Hz there). Against the course: the deviation
    in octaves, largest and mean, from 2 ms to the end of the decay. A decay
    10 % too long is 0.18 octave off, one in straight lines 2.4 (the
    reading on a modelled SVF: tests/test_voice_range_courses.py).
    """
    sr = takes.sr
    course = lambda t: SWEEP_CUTOFF_HZ * 2.0 ** (SWEEP_OCTAVES * co.envelope(t, SWEEP_A, SWEEP_D, 0.0))
    worst, weighted, count = 0.0, 0.0, 0
    for probe in SWEEP_PROBES:
        name = f"vr_fenv_sweep_{probe}"
        mono, sr = takes.mono(name)
        onset = capture_onset(takes, name)
        found = co.cutoff_against(mono, reference_amplitude(takes, f"{name}_ref"), sr, co.note_hz(probe),
                                  onset, course, 0.002, SWEEP_A + SWEEP_D) if onset is not None else {"count": 0}
        if found["count"] == 0 or not math.isfinite(found["worst_oct"]):
            worst = math.nan
            continue
        if math.isfinite(worst) and abs(found["worst_oct"]) > abs(worst):
            worst = found["worst_oct"]
        weighted += found["mean_oct"] * found["count"]
        count += found["count"]
    mean = weighted / count if count and math.isfinite(worst) else math.nan
    where = f"{MOD_ENV} (decay: enter_decay, shape); {FILTER_TRACK} (cutoff_hz: base 2^oct)"
    readings = [
        at_most("decay 300 ms of 5 octaves from 6400 Hz: largest deviation from 200 * 2^(5 v(t))", abs(worst),
                nine=takes.limit(0.05, 0.08), ten=takes.limit(0.015, 0.03), unit="oct", where=where,
                hint="the cutoff is the part's times 2^(amount * envelope), sample by sample"),
        near("decay: mean deviation from the course", mean, 0.0, nine=takes.limit(0.02, 0.03),
             ten=takes.limit(0.005, 0.01), unit="oct", where=where),
    ]
    for tag, sustain, probe in SWEEP_HOLDS:
        wanted = SWEEP_CUTOFF_HZ * 2.0 ** (SWEEP_OCTAVES * sustain)
        found = held_cutoff(takes, f"vr_fenv_{tag}_{probe}", probe, reference_amplitude(takes, f"vr_fenv_sweep_{probe}_ref"))
        readings.append(near(f"cutoff held at a sustain of {sustain:g} (200 Hz * 2^{SWEEP_OCTAVES * sustain:g} = {wanted:.1f} Hz)",
                             cents_off(found, wanted), 0.0, nine=takes.limit(10.0, 15.0), ten=takes.limit(3.0, 5.0),
                             unit="ct", where=f"{FILTER_TRACK} (cutoff_hz); {VOICE_MOD} (fenv amount in octaves)",
                             hint="the amount is in octaves: 2^(amount * level)"))
    return readings


# ── 2: the velocity decides how far the filter envelope goes ────────────

FENV_VEL_CASES = (("v120", 120, 1.0, 120), ("v40", 40, 1.0, 96), ("v40_half", 40, 0.5, 108))


def fenv_vel_cutoff(velocity: int, share: float) -> float:
    return SWEEP_CUTOFF_HZ * 2.0 ** (SWEEP_OCTAVES * (1.0 - share + share * vel_c(velocity)))


def play_fenv_velocity(rig: Rig) -> None:
    lowpass(rig, SWEEP_CUTOFF_HZ)
    fenv(rig, SWEEP_OCTAVES, 0.001, 0.3, 1.0, 0.3, velocity=1.0)
    for tag, velocity, share, probe in FENV_VEL_CASES:
        rig.set(FENV_VELOCITY, share)
        rig.settle(0.2)
        probe_pair(rig, f"vr_fenvvel_{tag}", probe, velocity=velocity, hold_s=0.6)


def judge_fenv_velocity(takes: Takes) -> list[Reading]:
    """amount_eff = 5 (1 - fv + fv v/127), held at a sustain of 1.

    fv 1: velocity 120 is 4.724 octaves (5287 Hz), velocity 40 is 1.575
    (596 Hz); fv 0.5 at velocity 40 is 3.287 (1953 Hz). The probe is read
    against the same note at the same velocity with the filters out, so the
    level the velocity gives the voice cancels.
    """
    readings = []
    for tag, velocity, share, probe in FENV_VEL_CASES:
        wanted = fenv_vel_cutoff(velocity, share)
        found = held_cutoff(takes, f"vr_fenvvel_{tag}", probe, reference_amplitude(takes, f"vr_fenvvel_{tag}_ref"))
        readings.append(near(f"velocity {velocity}, filter velocity {share:g}: cutoff (wanted {wanted:.1f} Hz)",
                             cents_off(found, wanted), 0.0, nine=takes.limit(10.0, 15.0), ten=takes.limit(3.0, 5.0),
                             unit="ct", where=f"{VOICE_MOD} (fenv: amount * (1 - fv + fv vel_c))",
                             hint="the velocity of this voice, bent by the velocity curve"))
    return readings


# ── 3: the mod envelope through the matrix moves the pitch ──────────────

MENV_A, MENV_D, MENV_S, MENV_R = 0.1, 0.2, 0.25, 0.3
MENV_NOTE = 69                 # 440 Hz, to 880 Hz at the top
MENV_AMOUNT = 6.0              # 6 * 200 cents: an octave at the top
MENV_HOLD_S = 0.7
# The level holds through the release of the mod envelope (18 dB down 250 ms
# after the key) and is gone (1e-4, src/dsp/envelope.zig) 1.1 s after it.
MENV_AMP_RELEASE = 0.6


def play_menv_pitch(rig: Rig) -> None:
    amp(rig, 0.001, 0.05, 1.0, MENV_AMP_RELEASE)
    route(rig, 0, SRC_MOD_ENV, TGT_PITCH, MENV_AMOUNT)
    rig.set(MENV_ATTACK, MENV_A)
    rig.set(MENV_DECAY, MENV_D)
    rig.set(MENV_SUSTAIN, MENV_S)
    rig.set(MENV_RELEASE, MENV_R)
    for tag, curve, attack_curve in (("analog", 1.0, ATTACK_CURVE_ANALOG), ("straight", 0.0, 0.0)):
        rig.set(MENV_CURVE, curve)
        rig.set(MENV_ATTACK_CURVE, attack_curve)
        rig.settle(0.2)
        held(rig, f"vr_menv_{tag}", MENV_NOTE, 100, MENV_HOLD_S, NOTE_AT_S + MENV_HOLD_S + 0.45)
        rig.settle(1.5)  # the level has died away before the next note: silence to find its start in


def judge_menv_pitch(takes: Takes) -> list[Reading]:
    """Pitch = 440 Hz * 2^(env(t)): A 100 ms, D 200 ms to 0.25, R 300 ms.

    The attack bends with c = ln 3 (an analog charge), decay and release with
    c = 5; with both curves at 0 every segment is straight. The release
    goes from 0.25 the rest of a release from full: it lasts
    0.3 s * (1 - S^-1(0.75)) = 218 ms, and its start (the key let go, at a
    time the recording does not know) is placed where the pitch passes
    0.2 octave on the way down. Each period of the sine is held against the
    mean of the course over it. Decay 10 % long: 31 cents off; attack
    straight where it should bend: 162 cents; the course updated a block
    at a time: 26 to 35 cents.
    """
    readings = []
    for tag, fall_c, attack_c in (("analog", co.CURVE_C, co.ATTACK_C), ("straight", 0.0, 0.0)):
        name = f"vr_menv_{tag}"
        mono, sr = takes.mono(name)
        onset = capture_onset(takes, name)
        edges, hz = periods(takes, name, mono, sr, 200.0, 2000.0)
        if onset is None or len(hz) == 0:
            readings.append(at_most(f"{tag}: the note", math.nan, nine=5.0, ten=2.0, unit="ct", where=MOD_ENV))
            continue
        octaves = np.log2(np.maximum(hz, 1e-9) / co.note_hz(MENV_NOTE))
        down = co.crossing_time(edges, octaves, sr, 0.2, onset, after_s=MENV_A + MENV_D + 0.05, rising=False)
        x0 = float(co.segment_inverse(1.0 - MENV_S, fall_c))
        x_at = float(co.segment_inverse(0.8, fall_c))
        released_at = down - (x_at - x0) * MENV_R
        rest = co.release_rest(MENV_S, MENV_R, fall_c)
        course = lambda t: co.note_hz(MENV_NOTE) * 2.0 ** (MENV_AMOUNT * PITCH_CENTS_PER_AMOUNT / 1200.0 * co.envelope(
            t, MENV_A, MENV_D, MENV_S, fall_c, attack_c, MENV_R, released_at if math.isfinite(released_at) else None))
        where = f"{MOD_ENV}; {VOICE_MOD} (route of source 15 to the pitch)"
        spans = (("attack 100 ms", 0.005, MENV_A, 5.0, 2.0, "enter_attack: c = 5 * attack curve"),
                 ("decay 200 ms to 0.25", MENV_A, MENV_A + MENV_D, 5.0, 2.0, "enter_decay: c = 5 * curve"),
                 ("held at 0.25 (300 cents)", MENV_A + MENV_D + 0.01, released_at - 0.005, 1.0, 0.3, "sustain"),
                 (f"release from 0.25, {rest * 1000:.0f} ms", released_at, released_at + rest + 0.03, 5.0, 2.0,
                  "enter_release: the rest of a release from full"))
        for what, lo, hi, nine, ten, hint in spans:
            found = co.pitch_against(edges, hz, sr, onset, course, lo, hi) if math.isfinite(hi) else dict(co.NOTHING)
            readings.append(at_most(f"{tag}: {what}, largest deviation of a period", abs(found["worst_ct"]),
                                    nine=takes.limit(nine, 1.5 * nine), ten=takes.limit(ten, 1.5 * ten), unit="ct",
                                    where=where, hint=hint))
    return readings


# ── 4: each note of a chord has its own velocity ────────────────────────

CHORD_CUTOFF_HZ = 300.0
CHORD_NOTES = (84, 90)          # C6 1046.5 Hz and F#6 1480 Hz: 1.7 to 7 times above the cutoffs (208 and 600 Hz)
CHORD_BANDS = ((900.0, 1250.0), (1300.0, 1700.0))
CHORD_TAKES = (("a", (30, 127)), ("b", (127, 30)))


def chord_cutoff(velocity: int) -> float:
    """Velocity as a source is vel_c * 2 - 1, an amount of 1 is an octave of cutoff."""
    return CHORD_CUTOFF_HZ * 2.0 ** (vel_c(velocity) * 2.0 - 1.0)


def play_velocity_per_voice(rig: Rig) -> None:
    lowpass(rig, CHORD_CUTOFF_HZ)
    route(rig, 0, SRC_VELOCITY, TGT_CUTOFF, 1.0)
    for tag, velocities in CHORD_TAKES:
        for bypass, suffix in ((1, "_ref"), (0, "")):
            rig.set(FILTER_BYPASS, bypass)
            rig.settle(0.1)
            events = [(NOTE_AT_S, CHORD_NOTES[0], velocities[0]), (NOTE_AT_S + 0.03, CHORD_NOTES[1], velocities[1]),
                      (NOTE_AT_S + 0.65, CHORD_NOTES[0], None), (NOTE_AT_S + 0.65, CHORD_NOTES[1], None)]
            keys(rig, f"vr_velvoice_{tag}{suffix}", NOTE_AT_S + 0.8, events)


def chord_amplitudes(takes: Takes, name: str) -> list[float]:
    mono, sr = takes.mono(name)
    piece = window(mono, sr, capture_onset(takes, name), 0.15, 0.55)
    if not len(piece):
        return [math.nan, math.nan]
    freqs = [co.refined_hz(piece, sr, co.note_hz(n), b) or co.note_hz(n) for n, b in zip(CHORD_NOTES, CHORD_BANDS)]
    return co.tone_amplitudes(piece, sr, freqs)


def judge_velocity_per_voice(takes: Takes) -> list[Reading]:
    """Two notes struck 30 ms apart at velocities 30 and 127, velocity to the cutoff (an octave).

    Velocity 30: 300 Hz * 2^(2 * 30/127 - 1) = 208.0 Hz; 127: 600 Hz. Then
    the same with the velocities the other way round. Each tone is read
    against itself with the filters out (the velocity sets its level as
    well). When every voice of a layer takes the last note's velocity, one
    of the two is 1.53 octaves off.
    """
    readings = []
    for tag, velocities in CHORD_TAKES:
        through = chord_amplitudes(takes, f"vr_velvoice_{tag}")
        alone = chord_amplitudes(takes, f"vr_velvoice_{tag}_ref")
        for note, velocity, a, r in zip(CHORD_NOTES, velocities, through, alone):
            gain = a / r if r > 0.0 else math.nan
            found = float(co.svf_lowpass_cutoff(gain, co.note_hz(note), takes.sr)) if 0.0 < gain < 1.0 else math.nan
            wanted = chord_cutoff(velocity)
            readings.append(near(f"chord {tag}: key {note} at velocity {velocity}, its cutoff (wanted {wanted:.1f} Hz)",
                                 cents_off(found, wanted), 0.0, nine=takes.limit(10.0, 15.0), ten=takes.limit(3.0, 5.0),
                                 unit="ct", where=f"{VOICE_MOD} (source 4: the voice's own velocity)",
                                 hint="every voice its own velocity, not the last one struck"))
    return readings


# ── 5: the velocity curve and how much of the level it decides ──────────

VEL_CASES = (("k0", 0.0, 1.0), ("k1", 1.0, 1.0), ("kminus1", -1.0, 1.0), ("amp_half", 0.0, 0.5))
VEL_SOFT = 32


def vel_level_db(velocity: int, curve: float, share: float) -> float:
    """The level against velocity 127 (vel_c = 1 there whatever the curve)."""
    return db(1.0 - share + share * vel_c(velocity, curve))


def play_velocity_curve(rig: Rig) -> None:
    for tag, curve, share in VEL_CASES:
        rig.set(VEL_CURVE, curve)
        rig.set(VEL_AMP, share)
        rig.settle(0.15)
        keys(rig, f"vr_velcurve_{tag}", NOTE_AT_S + 1.0, [
            (NOTE_AT_S, 69, 127), (NOTE_AT_S + 0.35, 69, None),
            (NOTE_AT_S + 0.55, 69, VEL_SOFT), (NOTE_AT_S + 0.9, 69, None)])


def two_levels(takes: Takes, name: str) -> tuple[float, float]:
    mono, sr = takes.mono(name)
    starts = capture_starts(takes, name)
    if len(starts) != 2:
        return math.nan, math.nan
    return tuple(amplitude(window(mono, sr, s, 0.05, 0.28)) for s in starts)


def judge_velocity_curve(takes: Takes) -> list[Reading]:
    """Velocity 32 against 127: 20 log10(1 - va + va (32/127)^(4^-k)).

    k 0: -11.97 dB (as before #541); k 1: -2.99 dB; k -1: -47.89 dB;
    k 0 and va 0.5: -4.07 dB.
    """
    readings = []
    for tag, curve, share in VEL_CASES:
        loud, soft = two_levels(takes, f"vr_velcurve_{tag}")
        wanted = vel_level_db(VEL_SOFT, curve, share)
        readings.append(near(f"curve {curve:+g}, share {share:g}: velocity {VEL_SOFT} against 127", db_of(soft, loud),
                             wanted, nine=takes.limit(0.1, 0.15), ten=takes.limit(0.02, 0.05), unit="dB",
                             where=f"{VOICE_MOD} (velocity: (v)^(4^-k), level 1 - va + va vel_c)"))
    return readings


# ── 6: controller 88 gives the velocity seven more bits ─────────────────

HIRES_CURVE = -1.0  # vel_c = fine^4: the low bits weigh four times in dB
HIRES_NOTES = ((0, "prefix 0"), (127, "prefix 127"), (None, "no prefix"))


def hires_fine(velocity: int, low: int | None) -> float:
    """The velocity to 14 bits: (v << 7 | low) / 16383; without a prefix v / 127 (CA-031, src/engine/mpe.zig)."""
    return ((velocity << 7) | low) / 16383.0 if low is not None else velocity / 127.0


def play_hires_velocity(rig: Rig) -> None:
    rig.set(VEL_CURVE, HIRES_CURVE)
    rig.settle(0.15)
    events = []
    at = NOTE_AT_S
    for low, _what in HIRES_NOTES:
        on = [mw.note_on(1, 69, 64)] if low is None else [mw.velocity_prefix(1, low), mw.note_on(1, 69, 64)]
        events += [(at, *on), (at + 0.35, mw.note_off(1, 69))]
        at += 0.55
    midi_score(rig, "vr_hires_velocity", at + 0.1, events)


def judge_hires_velocity(takes: Takes) -> list[Reading]:
    """Velocity 64 three times, at a curve of -1 (level = fine^4).

    With the prefix 127 against the prefix 0: 80 log10(8319 / 8192) = +0.534 dB.
    Without a prefix (64/127 = 8256/16383) against the prefix 0: +0.270 dB;
    a prefix that stayed for the next note would read +0.534 there too.
    """
    mono, sr = takes.mono("vr_hires_velocity")
    starts = capture_starts(takes, "vr_hires_velocity")
    levels = [amplitude(window(mono, sr, s, 0.05, 0.28)) for s in starts] if len(starts) == 3 else [math.nan] * 3
    base = hires_fine(64, 0) ** 4
    readings = []
    for (low, what), level in list(zip(HIRES_NOTES, levels))[1:]:
        wanted = db(hires_fine(64, low) ** 4 / base)
        readings.append(near(f"velocity 64, {what}, against 64 with the prefix 0", db_of(level, levels[0]),
                             wanted, nine=takes.limit(0.05, 0.08), ten=takes.limit(0.01, 0.03), unit="dB",
                             where=f"{MPE_ZIG} (controller 88: velocity_low); {VOICE_MOD} (fine velocity)",
                             hint="the seven low bits belong to the next note of the channel and are gone after it"))
    return readings


# ── 7 and 8: the glide ──────────────────────────────────────────────────

GLIDE_S = 0.1


def glide_take(rig: Rig, name: str, low: int, high: int, seconds: float) -> None:
    """Mono: the low key, the high one while it is held, then the low one let go."""
    keys(rig, name, seconds, [(NOTE_AT_S, low, 100), (NOTE_AT_S + 0.3, high, 100),
                              (NOTE_AT_S + 0.7, low, None), (seconds - 0.1, high, None)])


def play_glide_time(rig: Rig) -> None:
    rig.set(VOICE_MODE, MONO)
    rig.set(GLIDE_TIME, GLIDE_S)
    rig.set(GLIDE_RATE, 0)
    rig.set(GLIDE_LEGATO, 0)
    for tag, curve in (("linear", 0.0), ("analog", 1.0)):
        rig.set(GLIDE_CURVE, curve)
        rig.settle(0.15)
        glide_take(rig, f"vr_glide_{tag}", 72, 84, NOTE_AT_S + 0.9)


def measure_glide(takes: Takes, name: str, low: int, high: int, seconds: float, curve: float) -> dict:
    """The time of a glide from its 10 % and 90 % points, and the course against it.

    For a course S with c = 5 curve the glide passes 10 % at x10 = S^-1(0.1)
    and 90 % at x90 = S^-1(0.9) of its time: T = (t90 - t10) / (x90 - x10).
    Its start (the second key, at a time the recording does not know) is
    t10 - x10 T, with the time it should have.
    """
    mono, sr = takes.mono(name)
    onset = capture_onset(takes, name)
    edges, hz = periods(takes, name, mono, sr, 0.5 * co.note_hz(low), 1.6 * co.note_hz(high))
    nothing = {"time_s": math.nan, "worst_ct": math.nan, "after_ct": math.nan}
    if onset is None or len(hz) < 4:
        return nothing
    span = high - low
    st = 12.0 * np.log2(np.maximum(hz, 1e-9) / co.note_hz(low))
    c = co.GLIDE_C * curve
    x10, x90 = float(co.segment_inverse(0.1, c)), float(co.segment_inverse(0.9, c))
    t10 = co.crossing_time(edges, st, sr, 0.1 * span, onset, after_s=0.1)
    t90 = co.crossing_time(edges, st, sr, 0.9 * span, onset, after_s=t10 if math.isfinite(t10) else 0.1)
    if not (math.isfinite(t10) and math.isfinite(t90)):
        return nothing
    start = t10 - x10 * seconds
    course = lambda t: co.note_hz(low) * 2.0 ** (co.glide(t - start, 0.0, span, seconds, curve) / 12.0)
    along = co.pitch_against(edges, hz, sr, onset, course, start - 0.03, start + seconds + 0.02)
    after = co.pitch_against(edges, hz, sr, onset, lambda t: np.full_like(t, co.note_hz(high)),
                             start + seconds + 0.005, start + seconds + 0.15)
    return {"time_s": (t90 - t10) / (x90 - x10), "worst_ct": along["worst_ct"], "after_ct": after["worst_ct"]}


def glide_readings(takes: Takes, what: str, found: dict, seconds: float) -> list[Reading]:
    where = f"{VOICE_MOD} (glide: from the note before along a segment, c = 5 * curve)"
    return [
        near(f"{what}: time of the glide", found["time_s"] * 1000.0, seconds * 1000.0,
             nine=takes.limit(1.0, 1.5) * seconds / GLIDE_S, ten=takes.limit(0.3, 0.5) * seconds / GLIDE_S, unit="ms",
             where=where, hint="from the 10 % and the 90 % point of the way"),
        at_most(f"{what}: largest deviation of a period from the course", abs(found["worst_ct"]),
                nine=takes.limit(5.0, 8.0), ten=takes.limit(2.0, 3.0), unit="ct", where=where,
                hint="semitones along S(x), the pitch sample by sample"),
        at_most(f"{what}: after it, off the new key", abs(found["after_ct"]), nine=takes.limit(1.0, 1.5),
                ten=takes.limit(0.2, 0.4), unit="ct", where=where, hint="the glide arrives at its time"),
    ]


def judge_glide_time(takes: Takes) -> list[Reading]:
    """Mono, C5 to C6 in 100 ms at a constant time: in a straight line in semitones, then as an analog glide (c = 5)."""
    readings = []
    for tag, curve in (("linear", 0.0), ("analog", 1.0)):
        found = measure_glide(takes, f"vr_glide_{tag}", 72, 84, GLIDE_S, curve)
        readings += glide_readings(takes, f"{tag} glide C5 to C6", found, GLIDE_S)
    return readings


GLIDE_RATE_TAKES = (("1oct", 72, 84, 0.1), ("2oct", 60, 84, 0.2))


def play_glide_rate(rig: Rig) -> None:
    rig.set(VOICE_MODE, MONO)
    rig.set(GLIDE_TIME, GLIDE_S)
    rig.set(GLIDE_RATE, 1)
    rig.set(GLIDE_CURVE, 0.0)
    rig.settle(0.15)
    for tag, low, high, _seconds in GLIDE_RATE_TAKES:
        glide_take(rig, f"vr_gliderate_{tag}", low, high, NOTE_AT_S + 1.0)


def judge_glide_rate(takes: Takes) -> list[Reading]:
    """At a constant rate the time is for an octave: one octave 100 ms, two 200 ms (at a constant time both 100)."""
    readings = []
    for tag, low, high, seconds in GLIDE_RATE_TAKES:
        found = measure_glide(takes, f"vr_gliderate_{tag}", low, high, seconds, 0.0)
        readings += glide_readings(takes, f"constant rate, {(high - low) // 12} octave(s)", found, seconds)
    return readings


# ── 9: legato does not start the envelopes again; mono does, from where they are ──

LEG_A, LEG_D, LEG_S = 0.05, 0.2, 0.5


def play_legato_mono(rig: Rig) -> None:
    rig.set(GLIDE_TIME, 0.0)
    for tag, mode in (("legato", LEGATO), ("mono", MONO)):
        amp(rig, LEG_A, LEG_D, LEG_S, 0.05)
        rig.set(VOICE_MODE, mode)
        rig.settle(0.15)
        keys(rig, f"vr_{tag}", NOTE_AT_S + 1.3, [(NOTE_AT_S, 72, 100), (NOTE_AT_S + 0.6, 79, 100),
                                                 (NOTE_AT_S + 0.7, 72, None), (NOTE_AT_S + 1.1, 79, None)])
    amp(rig, LEG_A, LEG_D, LEG_S, 0.3)
    rig.set(VOICE_MODE, MONO)
    rig.settle(0.15)
    keys(rig, "vr_mono_ringing", NOTE_AT_S + 1.4, [(NOTE_AT_S, 72, 100), (NOTE_AT_S + 0.6, 72, None),
                                                   (NOTE_AT_S + 0.7, 79, 100), (NOTE_AT_S + 1.2, 79, None)])


def switch_and_levels(takes: Takes, name: str) -> tuple[float, np.ndarray, np.ndarray] | None:
    """Where the pitch goes from C5 to G5 (s after the onset), and the level of every period (time, amplitude)."""
    mono, sr = takes.mono(name)
    onset = capture_onset(takes, name)
    edges, hz = periods(takes, name, mono, sr, 300.0, 1200.0)
    if onset is None or len(hz) < 4:
        return None
    st = 12.0 * np.log2(np.maximum(hz, 1e-9) / co.note_hz(72))
    switch = co.crossing_time(edges, st, sr, 3.5, onset, after_s=0.1)
    if not math.isfinite(switch):
        return None
    middle = ((edges[:-1] + edges[1:]) / 2.0 - onset) / sr
    return switch, middle, co.period_amplitudes(mono, edges)


def level_between(middle: np.ndarray, levels: np.ndarray, lo: float, hi: float) -> np.ndarray:
    pick = (middle >= lo) & (middle <= hi) & np.isfinite(levels)
    return levels[pick]


def judge_legato_mono(takes: Takes) -> list[Reading]:
    """Amplitude A 50 ms, D 200 ms to 0.5; C5 held, G5 struck 600 ms in (C5 let go 100 ms later).

    Legato: one voice, the envelope goes on at 0.5: the level does not
    change. Mono: the envelope starts again from 0.5: it does not dip, and
    it reaches 1, 6.02 dB over the sustain. Mono while the last key rings
    out (release 300 ms, G5 struck 100 ms into it): from where the release
    is, not from zero, and up to 1 again.
    """
    readings = []
    found = switch_and_levels(takes, "vr_legato")
    where_mono = f"{MONO_ZIG} (Layer.key: retrigger); {VOICE_MOD}; {VOICE_ENVELOPE}"
    if found is None:
        flat = math.nan
    else:
        switch, middle, levels = found
        before = level_between(middle, levels, switch - 0.15, switch - 0.01)
        after = level_between(middle, levels, switch - 0.01, switch + 0.3)
        ref = float(np.median(before)) if len(before) else 0.0
        flat = float(np.max(np.abs([db_of(a, ref) for a in after]))) if len(after) and ref > 0.0 else math.nan
    readings.append(at_most("legato: the level from the second key to 300 ms after it, off the level before", flat,
                            nine=takes.limit(0.2, 0.4), ten=takes.limit(0.08, 0.2), unit="dB", where=where_mono,
                            hint="legato starts nothing again while a key is held: one voice, its envelope goes on"))
    found = switch_and_levels(takes, "vr_mono")
    if found is None:
        dip, peak = math.nan, math.nan
    else:
        switch, middle, levels = found
        before = level_between(middle, levels, switch - 0.15, switch - 0.01)
        after = level_between(middle, levels, switch, switch + 0.3)
        ref = float(np.median(before)) if len(before) else math.nan
        dip = db_of(np.min(after), ref) if len(after) else math.nan
        peak = db_of(np.max(after), ref) if len(after) else math.nan
    readings.append(at_least("mono: the lowest level after the second key against the sustain before it", dip,
                             nine=-0.2, ten=-0.05, unit="dB", where=where_mono,
                             hint="the envelope starts again from where it is, not from zero"))
    readings.append(near("mono: the highest level after the second key against the sustain (0.5 to 1)", peak, db(1.0 / LEG_S),
                         nine=0.3, ten=0.1, unit="dB", where=where_mono, hint="mono starts the attack again"))
    found = switch_and_levels(takes, "vr_mono_ringing")
    if found is None:
        dip, peak = math.nan, math.nan
    else:
        switch, middle, levels = found
        held_level = level_between(middle, levels, 0.4, 0.58)
        at_strike = level_between(middle, levels, switch - 0.004, switch - 0.0005)
        after = level_between(middle, levels, switch, switch + 0.03)
        later = level_between(middle, levels, switch, switch + 0.3)
        dip = db_of(np.min(after), np.mean(at_strike)) if len(after) and len(at_strike) else math.nan
        peak = db_of(np.max(later), np.median(held_level)) if len(later) and len(held_level) else math.nan
    readings.append(at_least("mono, struck while the last key rings out: lowest level in 30 ms against the level then", dip,
                             nine=-0.5, ten=-0.2, unit="dB", where=where_mono,
                             hint="from the level of the release, not from zero"))
    readings.append(near("mono, struck while ringing out: the highest level after it against the sustain held before", peak,
                         db(1.0 / LEG_S), nine=0.3, ten=0.1, unit="dB", where=where_mono))
    return readings


# ── 10: which key a mono layer plays ────────────────────────────────────

STEP_S = 0.35
PRIORITY_TAKES = (
    # name, priority, keys struck (+) and let go (-) one step apart, the keys heard
    ("last", LAST, (72, 79, 76, -76, -79, -72), [72, 79, 76, 79, 72]),
    ("low", LOW, (76, 79, 72, -72, -76, -79), [76, 72, 76, 79]),
    ("high", HIGH, (76, 72, 79, -79, -76, -72), [76, 79, 76, 72]),
)


def play_priority(rig: Rig) -> None:
    rig.set(VOICE_MODE, MONO)
    for tag, priority, steps, _heard in PRIORITY_TAKES:
        rig.set(MONO_PRIORITY, priority)
        rig.settle(0.15)
        events = [(NOTE_AT_S + i * STEP_S, abs(k), 100 if k > 0 else None) for i, k in enumerate(steps)]
        keys(rig, f"vr_priority_{tag}", NOTE_AT_S + len(steps) * STEP_S + 0.15, events)


def judge_priority(takes: Takes) -> list[Reading]:
    """Three held keys in mono; the one heard after each step is the last, the lowest or the highest held.

    Letting go of the key that sounds goes back to the one the priority
    names among those still held. Each run of one steady note of 60 ms at
    least is a note heard; the same note twice in a row is one.
    """
    readings = []
    for tag, _priority, _steps, expected in PRIORITY_TAKES:
        mono, sr = takes.mono(f"vr_priority_{tag}")
        edges, hz = periods(takes, f"vr_priority_{tag}", mono, sr, 300.0, 1200.0)
        heard = co.steady_notes(edges, hz, sr)
        readings += heard_against(heard, expected, f"priority {tag}", f"{MONO_ZIG} (KeyStack.pick, Layer.key)", takes)
    return readings


# ── 11 to 13: MPE, what a member channel carries is its note's ──────────

MPE_A, MPE_B = 60, 84                 # C4 on channel 2, C6 on channel 3
MPE_A_BAND, MPE_B_BAND = (180.0, 450.0), (850.0, 1400.0)
MPE_SEGMENTS = ((0.05, 0.28), (0.35, 0.65), (0.75, 1.05))  # s after the onset: before, after the first change, after the second
MPE_FIRST_S, MPE_SECOND_S, MPE_END_S = 0.30, 0.70, 1.10      # the changes, after the notes


def mpe_on(rig: Rig) -> None:
    rig.set(MPE_ON, 1)
    rig.set(MPE_BEND_RANGE, 48.0)
    rig.set(BEND_RANGE, 2.0)
    rig.settle(0.15)
    wire = mw.shared()
    # The lower zone with all fifteen members, every channel at rest.
    wire.send(mw.mpe_configuration(1, 15))
    for channel in (1, 2, 3):
        wire.send(mw.pitch_bend(channel, 8192), mw.channel_pressure(channel, 0))
    rig.settle(0.1)


def mpe_rest() -> None:
    wire = mw.shared()
    for channel in (1, 2, 3):
        wire.send(mw.pitch_bend(channel, 8192), mw.channel_pressure(channel, 0))


def mpe_take(rig: Rig, name: str, first: list, second: list, before: list | None = None) -> None:
    """A on channel 2, B on channel 3; `first` and `second` at their times after them."""
    t = NOTE_AT_S
    events = [(t - 0.05, *(before or [mw.channel_pressure(2, 0)])),
              (t, mw.note_on(2, MPE_A, 100), mw.note_on(3, MPE_B, 100))]
    if first:
        events.append((t + MPE_FIRST_S, *first))
    if second:
        events.append((t + MPE_SECOND_S, *second))
    events.append((t + MPE_END_S, mw.note_off(2, MPE_A), mw.note_off(3, MPE_B)))
    midi_score(rig, name, t + MPE_END_S + 0.15, events)


def segment_of(takes: Takes, name: str, k: int) -> tuple[np.ndarray, int]:
    mono, sr = takes.mono(name)
    lo, hi = MPE_SEGMENTS[k]
    return window(mono, sr, capture_onset(takes, name), lo, hi), sr


def segment_pitches(takes: Takes, name: str, k: int) -> tuple[float, float]:
    piece, sr = segment_of(takes, name, k)
    if not len(piece):
        return math.nan, math.nan
    return (co.refined_hz(piece, sr, co.note_hz(MPE_A), MPE_A_BAND), co.refined_hz(piece, sr, co.note_hz(MPE_B), MPE_B_BAND))


def segment_levels(takes: Takes, name: str, k: int) -> tuple[float, float]:
    piece, sr = segment_of(takes, name, k)
    if not len(piece):
        return math.nan, math.nan
    freqs = [co.refined_hz(piece, sr, co.note_hz(n), b) or co.note_hz(n) for n, b in ((MPE_A, MPE_A_BAND), (MPE_B, MPE_B_BAND))]
    a, b = co.tone_amplitudes(piece, sr, freqs)
    return a, b


# The second change of the pressure: the note's own at 64, the manager's at 32.
OWN_LATER, MANAGER_LATER = 64, 32

MPE_BEND_ST = 3.0     # on channel 2, of 48
MASTER_BEND_ST = 1.0  # on channel 1, of 2


def play_mpe_bend(rig: Rig) -> None:
    mpe_on(rig)
    try:
        mpe_take(rig, "vr_mpe_bend", [mw.pitch_bend(2, mw.bend_value(MPE_BEND_ST, 48.0))],
                 [mw.pitch_bend(1, mw.bend_value(MASTER_BEND_ST, 2.0))])
    finally:
        mpe_rest()


def judge_mpe_bend(takes: Takes) -> list[Reading]:
    """A bend of 3 semitones on channel 2 (of 48: 8704) moves A alone; the manager's bend (channel 1, of 2) moves both.

    Read as the engine reads 14 bits (8191 steps up): 3.0004 and 1.0001
    semitones. When the engine bends every note with any channel's bend, B
    moves as well, by an eighth of a semitone (the range of 2).
    """
    bend = mw.bend_semitones(mw.bend_value(MPE_BEND_ST, 48.0), 48.0)
    master = mw.bend_semitones(mw.bend_value(MASTER_BEND_ST, 2.0), 2.0)
    where = f"{MPE_ZIG} (bend of a member channel); {VOICE_MOD} (channel_bend)"
    readings = []
    for k, (a_st, b_st, what) in ((1, (bend, 0.0, "member bend")), (2, (bend + master, master, "and the manager's bend"))):
        a, b = segment_pitches(takes, "vr_mpe_bend", k)
        readings.append(near(f"{what}: A (channel 2) off C4 + {a_st:.4f} st", cents_off(a, co.note_hz(MPE_A + a_st)), 0.0,
                             nine=takes.limit(2.0, 3.0), ten=takes.limit(0.5, 1.0), unit="ct", where=where))
        readings.append(near(f"{what}: B (channel 3) off C6 + {b_st:.4f} st", cents_off(b, co.note_hz(MPE_B + b_st)), 0.0,
                             nine=takes.limit(1.0, 2.0), ten=takes.limit(0.2, 0.5), unit="ct", where=where,
                             hint="a member channel's bend is its note's alone; the manager's is every note's"))
    return readings


def play_mpe_pressure(rig: Rig) -> None:
    mpe_on(rig)
    try:
        mpe_take(rig, "vr_mpe_pressure_plain", [], [])
        route(rig, 0, SRC_PRESSURE, TGT_LEVEL, 1.0)
        rig.settle(0.15)
        mpe_take(rig, "vr_mpe_pressure", [mw.channel_pressure(2, 127)],
                 [mw.channel_pressure(2, OWN_LATER), mw.channel_pressure(1, MANAGER_LATER)])
        # Polyphonic aftertouch without MPE: both keys on channel 1, then its channel pressure.
        # The MPE take leaves the manager's (channel 1's) pressure where it was: back to 0
        # first, or "before" already stands on its floor (C4 +4.07 instead of +6.02 dB).
        rig.set(MPE_ON, 0)
        mw.shared().send(mw.channel_pressure(1, 0))
        rig.settle(0.15)
        t = NOTE_AT_S
        midi_score(rig, "vr_poly_pressure", t + MPE_END_S + 0.15, [
            (t, mw.note_on(1, MPE_A, 100), mw.note_on(1, MPE_B, 100)),
            (t + MPE_FIRST_S, mw.poly_pressure(1, MPE_A, 127)),
            (t + MPE_SECOND_S, mw.channel_pressure(1, MANAGER_LATER)),
            (t + MPE_END_S, mw.note_off(1, MPE_A), mw.note_off(1, MPE_B), mw.poly_pressure(1, MPE_A, 0),
             mw.channel_pressure(1, 0))])
    finally:
        mpe_rest()


def pressure_db(own: int, channel: int) -> float:
    """The level a route of pressure (amount 1) gives: 1 + max(own, channel) / 127 (MPE v1.1, appendix D)."""
    return db(1.0 + max(own, channel) / 127.0)


def judge_mpe_pressure(takes: Takes) -> list[Reading]:
    """Pressure (source 5) to the level (1 + amount * pressure); a note's pressure is the larger of
    its own and that of the manager's channel (of the channel, without MPE), 0 to 1.

    Channel 2 pressed fully: A +6.02 dB, B unchanged. Then channel 2 at 64
    and the manager (channel 1) at 32: A max(64, 32)/127, +3.54 dB (the sum
    would be +4.86); B 32/127, +1.95 dB. Without pressure the route adds
    nothing (the source is unipolar now: before #541 it was -1 at rest and
    took the level to 0). Polyphonic aftertouch on A's key without MPE: A
    +6.02 dB and B unchanged; then channel 1's pressure at 32: A stays at
    its own, B +1.95 dB.
    """
    where = f"{MPE_ZIG} (channel pressure of a member); {VOICE_MOD} (source 5: max of the note's and the manager's)"
    readings = []
    a0, b0 = segment_levels(takes, "vr_mpe_pressure", 0)
    for k, own, manager, what in ((1, 127, 0, "full pressure on channel 2"),
                                  (2, OWN_LATER, MANAGER_LATER, f"channel 2 at {OWN_LATER}, the manager at {MANAGER_LATER}")):
        a, b = segment_levels(takes, "vr_mpe_pressure", k)
        readings.append(near(f"{what}: A against before", db_of(a, a0), pressure_db(own, manager), nine=takes.limit(0.1, 0.15),
                             ten=takes.limit(0.02, 0.05), unit="dB", where=where,
                             hint="the larger of the two, not their sum"))
        readings.append(near(f"{what}: B (channel 3) against before", db_of(b, b0), pressure_db(0, manager),
                             nine=takes.limit(0.05, 0.1), ten=takes.limit(0.01, 0.03), unit="dB", where=where,
                             hint="a member's pressure is its note's alone; the manager's is every note's floor"))
    plain_a, _plain_b = segment_levels(takes, "vr_mpe_pressure_plain", 0)
    readings.append(near("A without pressure: with the route against without it", db_of(a0, plain_a), 0.0,
                         nine=takes.limit(0.05, 0.1), ten=takes.limit(0.01, 0.03), unit="dB",
                         where=f"{VOICE_MOD} (source 5: 0 to 1)", hint="no pressure, nothing added"))
    a0, b0 = segment_levels(takes, "vr_poly_pressure", 0)
    poly_where = f"{VOICE_MOD} (poly aftertouch: the voice of that key; the channel's pressure the floor)"
    for k, manager, what in ((1, 0, "polyphonic aftertouch on C4"),
                             (2, MANAGER_LATER, f"and channel 1's pressure at {MANAGER_LATER}")):
        a, b = segment_levels(takes, "vr_poly_pressure", k)
        readings.append(near(f"{what}: C4 against before", db_of(a, a0), pressure_db(127, manager),
                             nine=takes.limit(0.1, 0.15), ten=takes.limit(0.02, 0.05), unit="dB", where=poly_where))
        readings.append(near(f"{what}: C6 against before", db_of(b, b0), pressure_db(0, manager),
                             nine=takes.limit(0.05, 0.1), ten=takes.limit(0.01, 0.03), unit="dB", where=poly_where))
    return readings


SLIDE_AMOUNT = 0.5


def play_mpe_slide(rig: Rig) -> None:
    mpe_on(rig)
    route(rig, 0, SRC_SLIDE, TGT_LEVEL, SLIDE_AMOUNT)
    rig.settle(0.15)
    try:
        mpe_take(rig, "vr_mpe_slide", [mw.control(2, 74, 127)], [mw.control(2, 74, 64)], before=[mw.control(2, 74, 0)])
    finally:
        mpe_rest()


def slide_level(cc: int, rest_is_zero: bool = True) -> float:
    """1 + amount (2 x - 1), x = cc / 127; at rest (64) the source is 0 (#541)."""
    x = 0.5 if (cc == 64 and rest_is_zero) else cc / 127.0
    return 1.0 + SLIDE_AMOUNT * (2.0 * x - 1.0)


def judge_mpe_slide(takes: Takes) -> list[Reading]:
    """Controller 74 on channel 2 (source 16, 2 x - 1) to the level at half: 0 gives 0.5, 127 gives 1.5, 64 (rest) gives 1.

    A at 127 against at 0: 20 log10(3) = +9.54 dB; at 64 against at 0:
    +6.02 dB (the specification has 64 as rest, 0; read as 64/127 it would
    be +6.05 dB). B, on channel 3, unchanged.
    """
    where = f"{MPE_ZIG} (controller 74 of a member); {VOICE_MOD} (source 16: 2 x - 1)"
    a0, b0 = segment_levels(takes, "vr_mpe_slide", 0)
    readings = []
    for k, cc in ((1, 127), (2, 64)):
        a, b = segment_levels(takes, "vr_mpe_slide", k)
        readings.append(near(f"slide {cc} on channel 2: A against slide 0", db_of(a, a0), db(slide_level(cc) / slide_level(0)),
                             nine=takes.limit(0.1, 0.15), ten=takes.limit(0.02, 0.05), unit="dB", where=where,
                             hint="64 is the rest of controller 74: the source is 0 there"))
        readings.append(near(f"slide {cc} on channel 2: B (channel 3) against before", db_of(b, b0), 0.0,
                             nine=takes.limit(0.05, 0.1), ten=takes.limit(0.01, 0.03), unit="dB", where=where))
    return readings


# ── 14: the key and a random number of its own, as sources ──────────────

NOTE_SOURCE_KEYS = (36, 60, 84, 126)   # (key - 60) / 60, held to +-1: -0.4, 0, +0.4, +1
RANDOM_NOTES = 10


def play_note_random(rig: Rig) -> None:
    route(rig, 0, SRC_NOTE, TGT_PITCH, 1.0)
    rig.settle(0.15)
    events, at = [], NOTE_AT_S
    for key in NOTE_SOURCE_KEYS:
        events += [(at, key, 100), (at + 0.3, key, None)]
        at += 0.45
    keys(rig, "vr_note_source", at + 0.1, events)
    route(rig, 0, SRC_RANDOM, TGT_PITCH, 1.0)
    rig.settle(0.15)
    events, at = [], NOTE_AT_S
    for _ in range(RANDOM_NOTES):
        events += [(at, 69, 100), (at + 0.2, 69, None)]
        at += 0.32
    keys(rig, "vr_random_source", at + 0.1, events)


def note_offsets(takes: Takes, name: str, notes: list[int], to_s: float) -> list[tuple[float, float]]:
    """For each note in turn: its pitch off the key in cents, and how far its periods move while it sounds.

    The pitch from the phase of the partial (pitch.fundamental_hz) between
    30 ms and `to_s` after the note's start; the movement from the periods
    between the zero crossings there, found on the whole recording (a
    band-pass of a piece cut out rings at its ends: 14 cents of movement in
    a steady tone).
    """
    mono, sr = takes.mono(name)
    starts = capture_starts(takes, name)
    if len(starts) != len(notes):
        return [(math.nan, math.nan)] * len(notes)
    out = []
    for start, key in zip(starts, notes):
        hz = co.note_hz(key)
        around = (0.6 * hz, min(1.6 * hz, 0.45 * sr))
        found = co.refined_hz(window(mono, sr, start, 0.03, to_s), sr, hz, around)
        edges, f = periods(takes, name, mono, sr, *around)
        middle = ((edges[:-1] + edges[1:]) / 2.0 - start) / sr if len(f) else np.zeros(0)
        inside = f[(middle >= 0.03) & (middle <= to_s)]
        moves = float(np.ptp(co.cents(inside, hz))) if len(inside) >= 4 else math.nan
        out.append((cents_off(found, hz), moves))
    return out


def judge_note_random(takes: Takes) -> list[Reading]:
    """Note (17): (key - 60) / 60 held to +-1, an amount of 1 is 200 cents: -80, 0, +80, +200 cents.

    Random (18): each note its own number, evenly from -1 to 1: 10 notes of
    one key at -200 to +200 cents. Their spread (sample deviation, 115
    cents to be expected) is under 40 cents by chance about twice in ten
    thousand runs, under 45 about four times. A step of 5 cents a point: no
    spread at all is a 1.
    """
    readings = []
    where_note = f"{VOICE_MOD} (source 17: (key - 60) / 60)"
    for key, (off, _moves) in zip(NOTE_SOURCE_KEYS, note_offsets(takes, "vr_note_source", list(NOTE_SOURCE_KEYS), 0.25)):
        wanted = PITCH_CENTS_PER_AMOUNT * max(-1.0, min(1.0, (key - 60) / 60.0))
        readings.append(near(f"key {key} with the note as a source (wanted {wanted:+.0f} ct)", off, wanted,
                             nine=takes.limit(1.0, 1.5), ten=takes.limit(0.2, 0.4), unit="ct", where=where_note))
    found = note_offsets(takes, "vr_random_source", [69] * RANDOM_NOTES, 0.18)
    offsets = np.array([off for off, _ in found])
    moves = np.array([m for _, m in found])
    where_random = f"{VOICE_MOD} (source 18: drawn for each note)"
    spread = float(np.std(offsets, ddof=1)) if np.all(np.isfinite(offsets)) else math.nan
    readings.append(at_least(f"random: spread of the pitch of {RANDOM_NOTES} notes of one key", spread,
                             nine=40.0, ten=45.0, unit="ct", where=where_random, hint="each note draws its own number"))
    readings.append(at_most("random: the farthest note off the key (an amount of 1 reaches 200 cents)",
                            float(np.max(np.abs(offsets))) if np.all(np.isfinite(offsets)) else math.nan,
                            nine=201.0, ten=200.2, unit="ct", where=where_random, hint="evenly from -1 to 1"))
    readings.append(at_most("random: how far a note moves while it sounds",
                            float(np.max(moves)) if np.all(np.isfinite(moves)) else math.nan,
                            nine=takes.limit(0.5, 1.0), ten=takes.limit(0.1, 0.3), unit="ct", where=where_random,
                            hint="drawn once at the strike, then held"))
    return readings


# ── 15: in poly a new voice glides from the key struck last ─────────────

def play_poly_glide(rig: Rig) -> None:
    rig.set(VOICE_MODE, POLY)
    rig.set(GLIDE_TIME, GLIDE_S)
    rig.set(GLIDE_CURVE, 0.0)
    for tag, legato_only in (("always", 0), ("legato_only", 1)):
        rig.set(GLIDE_LEGATO, legato_only)
        rig.settle(0.15)
        keys(rig, f"vr_polyglide_{tag}", NOTE_AT_S + 1.0, [(NOTE_AT_S, 72, 100), (NOTE_AT_S + 0.3, 72, None),
                                                          (NOTE_AT_S + 0.5, 79, 100), (NOTE_AT_S + 0.85, 79, None)])


def judge_poly_glide(takes: Takes) -> list[Reading]:
    """C5, let go and silent, then G5: the new voice glides from C5 in 100 ms (straight in semitones).

    With the glide for legato playing only, no key is held when G5 comes:
    it starts on G5. The second voice's first sample is its start: the
    course is known from there.
    """
    readings = []
    where = f"{VOICE_MOD} (glide from the layer's last key); {MONO_ZIG} (glide_legato: another key held)"
    for tag, from_note in (("always", 72), ("legato_only", 79)):
        name = f"vr_polyglide_{tag}"
        mono, sr = takes.mono(name)
        starts = capture_starts(takes, name)
        at = ""
        if len(starts) != 2:
            worst = math.nan
        else:
            edges, hz = periods(takes, name, mono, sr, 300.0, 1200.0)
            course = lambda t: co.note_hz(from_note) * 2.0 ** (co.glide(t, 0.0, 79 - from_note, GLIDE_S, 0.0) / 12.0)
            found = co.pitch_against(edges, hz, sr, starts[1], course, ATTACK_S + MEASURE_SETTLE_S, 0.3)
            worst = found["worst_ct"]
            at = f" ({1000.0 * found['at_s']:.1f} ms after the strike)"
        what = "glide always: G5 from C5 in 100 ms" if tag == "always" else "glide for legato only, no key held: G5 at once"
        readings.append(at_most(f"{what}, largest deviation of a period{at}", abs(worst), nine=takes.limit(5.0, 8.0),
                                ten=takes.limit(2.0, 3.0), unit="ct", where=where))
    return readings


# ── 16: the filter's key tracking follows the gliding pitch ─────────────

TRACK_CUTOFF_HZ = co.note_hz(72) / 6.0   # at C5, key-tracked an octave above the pivot C4: a third of the tone
TRACK_GLIDE_S = 0.2


def play_keytrack_glide(rig: Rig) -> None:
    lowpass(rig, TRACK_CUTOFF_HZ)
    rig.set(KEYTRACK, 1.0)
    rig.set(VOICE_MODE, MONO)
    rig.set(GLIDE_TIME, TRACK_GLIDE_S)
    rig.set(GLIDE_CURVE, 0.0)
    rig.settle(0.2)
    keys(rig, "vr_keytrack_glide", NOTE_AT_S + 1.0, [(NOTE_AT_S, 72, 100), (NOTE_AT_S + 0.3, 84, 100),
                                                    (NOTE_AT_S + 0.4, 72, None), (NOTE_AT_S + 0.85, 84, None)])


def judge_keytrack_glide(takes: Takes) -> list[Reading]:
    """Full key tracking (an octave of cutoff for an octave of pitch, pivot C4) under a glide C5 to C6 in 200 ms.

    The cutoff follows the pitch the voice has at each moment, so the sine
    stays three times above it: its level is that of the low-pass at x = 3
    throughout (the tan of the prewarp moves it by 0.02 dB from C5 to C6,
    which the expected level holds). Each period's level against the level
    before the glide, against what the low-pass gives at that period's
    pitch. A cutoff that jumps to the new key is 9.8 dB off; one that does
    not track at all, 12 dB at the end.
    """
    mono, sr = takes.mono("vr_keytrack_glide")
    onset = capture_onset(takes, "vr_keytrack_glide")
    edges, hz = periods(takes, "vr_keytrack_glide", mono, sr, 300.0, 1600.0)
    worst = math.nan
    if onset is not None and len(hz) > 8:
        middle = ((edges[:-1] + edges[1:]) / 2.0 - onset) / sr
        levels = co.period_amplitudes(mono, edges)
        st = 12.0 * np.log2(np.maximum(hz, 1e-9) / co.note_hz(72))
        start = co.crossing_time(edges, st, sr, 0.3, onset, after_s=0.1)
        if math.isfinite(start):
            gain = co.svf_lowpass_gain(hz, TRACK_CUTOFF_HZ * 2.0 ** ((69.0 + 12.0 * np.log2(np.maximum(hz, 1e-9) / 440.0) - 60.0) / 12.0), sr)
            before = (middle >= start - 0.15) & (middle <= start - 0.02) & np.isfinite(levels)
            during = (middle >= start - 0.02) & (middle <= start + TRACK_GLIDE_S + 0.05) & np.isfinite(levels)
            if before.any() and during.any():
                ref = float(np.median(levels[before] / gain[before]))
                worst = float(np.max(np.abs(20.0 * np.log10(levels[during] / (gain[during] * ref)))))
    return [at_most("the level along the glide against the low-pass at the pitch of each period", worst,
                    nine=takes.limit(0.2, 0.4), ten=takes.limit(0.05, 0.15), unit="dB",
                    where=f"{FILTER_TRACK} (cutoff_hz: ratio, key tracking from the voice's pitch); {VOICE_MOD}",
                    hint="the key tracking follows the pitch as it glides, not the key")]


# ── 17: no click where a note follows a note ────────────────────────────

CLICK_GLIDE_S = 0.03
# Played legato: each key let go 150 ms after the next is struck. Two voices
# would sound together for that long; one voice sounds one note throughout.
CLICK_SEQUENCE = [(NOTE_AT_S, 72, 100), (NOTE_AT_S + 0.3, 79, 100), (NOTE_AT_S + 0.45, 72, None),
                  (NOTE_AT_S + 0.6, 76, 100), (NOTE_AT_S + 0.75, 79, None), (NOTE_AT_S + 0.9, 84, 100),
                  (NOTE_AT_S + 1.05, 76, None), (NOTE_AT_S + 1.25, 84, None)]


def play_no_clicks(rig: Rig) -> None:
    rig.set(GLIDE_TIME, CLICK_GLIDE_S)
    rig.set(GLIDE_CURVE, 1.0)
    for tag, mode in (("mono", MONO), ("legato", LEGATO)):
        amp(rig, 0.01, 0.1, 0.6, 0.01)
        rig.set(VOICE_MODE, mode)
        rig.settle(0.15)
        keys(rig, f"vr_clicks_{tag}", NOTE_AT_S + 1.45, CLICK_SEQUENCE)
    amp(rig, 0.01, 0.1, 0.6, 0.2)
    rig.set(VOICE_MODE, MONO)
    rig.settle(0.15)
    keys(rig, "vr_clicks_ringing", NOTE_AT_S + 0.95, [(NOTE_AT_S, 72, 100), (NOTE_AT_S + 0.3, 72, None),
                                                      (NOTE_AT_S + 0.4, 79, 100), (NOTE_AT_S + 0.75, 79, None)])


def judge_no_clicks(takes: Takes) -> list[Reading]:
    """Mono and legato through four keys with a glide of 30 ms, and a key struck into a release.

    Above 6 kHz a sine below 1.1 kHz puts nothing: the loudest millisecond
    there, from 50 ms after the first key to 20 ms before the last is let go,
    against the sound. An envelope started again from zero reads -37 dB, an
    oscillator whose phase starts again -28 dB; a glide started again from
    where the level is, -74 dB (tests/test_voice_range_courses.py). A change
    of pitch without a glide bends the wave by itself (-50 dB): every
    change here glides. The keys heard one after the other make sure it is
    one voice.
    """
    readings = []
    where = f"{VOICE_MOD} (retrigger from the level, phase kept); {MONO_ZIG}; {VOICE_ENVELOPE}"
    for tag, last_s, expected in (("mono", 1.25, [72, 79, 76, 84]), ("legato", 1.25, [72, 79, 76, 84]), ("ringing", 0.75, [72, 79])):
        name = f"vr_clicks_{tag}"
        mono, sr = takes.mono(name)
        onset = capture_onset(takes, name)
        peak = co.hf_peak_db(mono, sr, onset + int(0.05 * sr), onset + int((last_s - 0.02) * sr)) if onset is not None else math.nan
        readings.append(at_most(f"{tag}: loudest millisecond above 6 kHz against the sound", peak,
                                nine=takes.limit(-60.0, -55.0), ten=takes.limit(-65.0, -60.0), unit="dB", where=where,
                                hint="a jump of the wave: a level from zero or a phase started again"))
        edges, hz = periods(takes, name, mono, sr, 300.0, 1500.0)
        heard = co.steady_notes(edges, hz, sr)
        readings += heard_against(heard, expected, tag, f"{MONO_ZIG} (one voice)", takes)
        gaps = [b["from_s"] - a["to_s"] for a, b in zip(heard, heard[1:])]
        readings.append(at_most(f"{tag}: the longest stretch between two notes heard without one steady note",
                                max(gaps) if gaps else math.nan, nine=0.05, ten=0.04, unit="s",
                                where=f"{MONO_ZIG} (one voice); {VOICE_MOD} (glide)",
                                hint="a glide of 30 ms leaves 20 ms; two voices at once leave the 150 ms both are held"))
    return readings


# ── 18: a new MPE zone lets every note go ───────────────────────────────

ZONE_AT_S = 0.4          # after the notes
ZONE_MEMBERS = 7         # the lower zone shrinks to channels 2 to 8


def play_mpe_zone(rig: Rig) -> None:
    mpe_on(rig)
    t = NOTE_AT_S
    try:
        midi_score(rig, "vr_mpe_zone", t + 1.0, [
            (t, mw.note_on(2, MPE_A, 100), mw.note_on(3, MPE_B, 100)),
            (t + ZONE_AT_S, mw.mpe_configuration(1, ZONE_MEMBERS)),
            (t + 0.8, mw.note_off(2, MPE_A), mw.note_off(3, MPE_B))])
    finally:
        mw.shared().send(mw.mpe_configuration(1, 15))
        mpe_rest()


def judge_mpe_zone(takes: Takes) -> list[Reading]:
    """An MPE Configuration Message that changes the zone lets every sounding note go (M1-100-UM).

    Two notes held, the lower zone set from 15 members to 7 while they
    sound: from 100 to 350 ms after it they have rung out (a release of
    10 ms is at 1e-4, and silent, after 18 ms). Held against the level from
    300 to 50 ms before it; floored at -200 dB, so digital silence is a
    number. 7 dB a point: notes that ring on score 0.
    """
    mono, sr = takes.mono("vr_mpe_zone")
    onset = capture_onset(takes, "vr_mpe_zone")
    before = window(mono, sr, onset, ZONE_AT_S - 0.3, ZONE_AT_S - 0.05)
    after = window(mono, sr, onset, ZONE_AT_S + 0.1, ZONE_AT_S + 0.35)
    if len(before) and len(after) and np.any(before):
        ref = math.sqrt(float(np.mean(before ** 2)))
        gone = db(max(math.sqrt(float(np.mean(after ** 2))), 1e-10 * ref) / ref)
    else:
        gone = math.nan
    return [at_most("100 to 350 ms after the zone changed, against the notes before it", gone,
                    nine=takes.limit(-60.0, -50.0), ten=takes.limit(-67.0, -57.0), unit="dB",
                    where=f"{MPE_ZIG} (data_entry: RPN 6, zones_changed); src/engine/engine.zig (zones_changed: every key let go)",
                    hint="a new zone lets every note go, as the specification asks")]


CHECKS = [
    Check("1-FilterEnvSweep", "hard", play_fenv_sweep, judge_fenv_sweep,
          tuple(f"vr_fenv_sweep_{p}{s}" for p in SWEEP_PROBES for s in ("_ref", "")) + tuple(f"vr_fenv_{t}_{p}" for t, _s, p in SWEEP_HOLDS),
          about="the filter envelope takes the cutoff from 6400 Hz to 200 Hz along 200 * 2^(5 v(t))"),
    Check("2-FilterEnvVelocity", "hard", play_fenv_velocity, judge_fenv_velocity,
          tuple(f"vr_fenvvel_{t}{s}" for t, *_ in FENV_VEL_CASES for s in ("_ref", "")),
          about="the velocity decides how many of the 5 octaves the envelope goes"),
    Check("3-ModEnvPitch", "hard", play_menv_pitch, judge_menv_pitch, ("vr_menv_analog", "vr_menv_straight"),
          about="the mod envelope through the matrix moves the pitch along its course"),
    Check("4-VelocityPerVoice", "hard", play_velocity_per_voice, judge_velocity_per_voice,
          tuple(f"vr_velvoice_{t}{s}" for t, _v in CHORD_TAKES for s in ("_ref", "")),
          about="two notes of a chord at velocities 30 and 127 each have their own cutoff"),
    Check("5-VelocityCurve", "quality", play_velocity_curve, judge_velocity_curve,
          tuple(f"vr_velcurve_{t}" for t, *_ in VEL_CASES),
          about="velocity 32 against 127 along (v/127)^(4^-k), with the share of the level"),
    Check("6-HighResVelocity", "quality", play_hires_velocity, judge_hires_velocity, ("vr_hires_velocity",),
          about="controller 88 gives the next note's velocity seven more bits"),
    Check("7-GlideTime", "hard", play_glide_time, judge_glide_time, ("vr_glide_linear", "vr_glide_analog"),
          about="mono C5 to C6 in 100 ms, straight and analog, arriving at its time"),
    Check("8-GlideRate", "quality", play_glide_rate, judge_glide_rate, tuple(f"vr_gliderate_{t}" for t, *_ in GLIDE_RATE_TAKES),
          about="at a constant rate two octaves take twice as long as one"),
    Check("9-LegatoMono", "hard", play_legato_mono, judge_legato_mono, ("vr_legato", "vr_mono", "vr_mono_ringing"),
          about="legato goes on, mono starts again from where it is"),
    Check("10-MonoPriority", "hard", play_priority, judge_priority, tuple(f"vr_priority_{t}" for t, *_ in PRIORITY_TAKES),
          about="last, lowest and highest key, and back to the next held when it is let go"),
    Check("11-MpeBendPerNote", "hard", play_mpe_bend, judge_mpe_bend, ("vr_mpe_bend",),
          about="a member channel's bend moves its note alone, the manager's every note"),
    Check("12-MpePressurePerNote", "hard", play_mpe_pressure, judge_mpe_pressure,
          ("vr_mpe_pressure_plain", "vr_mpe_pressure", "vr_poly_pressure"),
          about="pressure on a member channel, and polyphonic aftertouch, raise their note alone"),
    Check("13-MpeSlidePerNote", "quality", play_mpe_slide, judge_mpe_slide, ("vr_mpe_slide",),
          about="controller 74 on a member channel is its note's slide"),
    Check("14-NoteRandomSources", "quality", play_note_random, judge_note_random, ("vr_note_source", "vr_random_source"),
          about="the key and a number drawn for each note, as sources of the matrix"),
    Check("15-PolyGlide", "quality", play_poly_glide, judge_poly_glide, ("vr_polyglide_always", "vr_polyglide_legato_only"),
          about="in poly a new voice glides from the key struck last, unless the glide is for legato only"),
    Check("16-KeytrackFollowsGlide", "quality", play_keytrack_glide, judge_keytrack_glide, ("vr_keytrack_glide",),
          about="the filter's key tracking follows the pitch while it glides"),
    Check("17-NoClicks", "hard", play_no_clicks, judge_no_clicks, ("vr_clicks_mono", "vr_clicks_legato", "vr_clicks_ringing"),
          about="no jump of the wave where a note follows a note, in mono and legato"),
    Check("18-MpeZoneRelease", "quality", play_mpe_zone, judge_mpe_zone, ("vr_mpe_zone",),
          about="a new MPE zone lets every sounding note go"),
    # The rig cannot send these: the standalone engine takes no note
    # expressions over its WebSocket; they come from a CLAP host only.
    Check("19-ClapNoteExpressions", "quality",
          not_built=("CLAP note expressions (volume: linear gain 0..4, pan 0..1 with 0.5 the middle, tuning in "
                     "semitones, expression: gain expression^2 as CC 11, pressure to source 5, brightness to source 16) "
                     "reach the engine from a CLAP host only; the rig plays the standalone over its WebSocket, which has "
                     "no command for them (src/io/clap_note_mod.zig). Pressure and slide are measured over MIDI "
                     "(12, 13); tuning and volume in the engine's own test, src/engine/tests/voice_range.zig "
                     "(\"voice range: a host's tuning moves its note, its volume its level\")", 541),
          about="volume, pan, tuning and expression of a note from a CLAP host"),
]


def get_result_recording_map() -> dict[str, list[str]]:
    return recording_map(CHECKS)


def run_voice_range_suite(adapter: TransportAdapter, calibration: dict, test_filter: set[str] | None = None) -> list[dict]:
    """Run the checks of what a voice has of its own (all, or those named in `test_filter`)."""
    return run_checks(adapter, calibration, CHECKS, test_filter=test_filter, prepare=prepare)
