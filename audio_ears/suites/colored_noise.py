"""The noise colours and the sub oscillator: what colour each noise has, and where the sub lies.

A coloured noise is measured against a white one of the same note: in phase
mode "fixed" a note starts its noise from a seed of its own, so a white and
a pink take of the same key share their random sequence, and what is left
of pink over white is the filter, band by band and without chance
(analyzers/objective/bands.py). The sub oscillator is played alone (the
oscillator at level 0) and judged on its pitch against the exact divider,
its partials against its shape and its level against what the control sets.

Until 2026-11-25 pink and brown had no lower bound (a brown noise in the
place of the pink got a 10), the triangle sub was judged by the level of
the whole mix (the saw alone gave a 10), the sub's octaves were "exact"
within 34 cents, and neither suite started from the reset state (audit of
the sound sources, K5, K6, H7, M5, N2).

Every check names the place in the engine its value comes from.
"""
from __future__ import annotations

import math

import numpy as np

from ..analyzers.objective.bands import band_edges, band_ratio_db, colour_against_white, correlation, third_octave_centres
from ..analyzers.objective.echoes import burst_onset
from ..analyzers.objective.harmonics import between_harmonics, folded_partial
from ..analyzers.objective.loudness import loudness_lufs
from ..analyzers.objective.partials import harmonic_levels_db
from ..analyzers.objective.pitch import fundamental_hz
from ..core.checks import UR22, Check, Rig, Takes, recording_map, run_checks
from ..core.reading import Reading, at_least, at_most, near
from ..core.transport import TransportAdapter

NOISE_WHERE = "src/dsp/osc_sine_noise.zig"
SUB_WHERE = "src/dsp/sub_harmonics.zig"

# ParamIDs (src/engine/param.zig).
PHASE_MODE, OSC_ENGINE, OSC_LEVEL = 7, 10, 13
SUB_SHAPE, SUB_LEVEL, FILTER_BYPASS = 26, 27, 28
ENV_ATTACK, ENV_DECAY, ENV_SUSTAIN, ENV_RELEASE = 40, 41, 42, 43
NOISE_COLOR, NOISE_STEREO, NOISE_KEYTRACK, SUB_OCTAVE = 191, 192, 193, 194

ENGINE_SINE, ENGINE_NOISE = 0, 4
WHITE, PINK, BROWN = 0, 1, 2
PHASE_FIXED = 0
SHAPES = {"sine": 0, "square": 1, "triangle": 2}

C3, C4, A4 = 48, 60, 69
# Full velocity: the amplitude of the voice is velocity / 127 (voice_manager.zig note_on), so 1.
VELOCITY = 127
# An oscillator at full level, struck at full velocity and standing in the
# middle, comes out a quarter of full scale (engine.zig, VOICE_GAIN).
VOICE_PEAK = 0.25

# The infrasonic high-pass of the coloured noises (osc_sine_noise.zig, INFRASONIC_CUTOFF_HZ).
INFRASONIC_HZ = 10.0

LEAD_S = 0.3       # the note starts this long into a take
SETTLE_S = 0.5     # from the onset to what is judged: the filters of the noise and its high-pass settle
TAIL_S = 0.3
# Against a white take of another sequence a band's ratio scatters by
# 4.34 dB sqrt(2 / (B T)): for 3 sigma under 0.5 dB in the third-octave at
# 20 Hz (B = 4.6 Hz) that is T = 290 s. The audit's 20 s (0.25 dB at 63 Hz)
# hold for one band power, not for a ratio of two, the bands below 63 Hz or
# the worst of 31. With the sequence shared the randomness cancels, and six
# seconds give four pieces of 1.5 s to show that it did.
COLOUR_S = 6.0
STEREO_S = 12.0    # two independent noises: 0.16 dB in the band 20 to 200 Hz (bands.band_ratio_db)
TONE_S = 3.0       # 2^17 samples for the lines between the harmonics (harmonics.py)


def _note_hz(note: int) -> float:
    return 440.0 * 2.0 ** ((note - 69) / 12.0)


def prepare(rig: Rig) -> None:
    """One oscillator straight to the output: no filter, the envelope open at once and held at 1."""
    rig.set(FILTER_BYPASS, 1)
    rig.set(ENV_ATTACK, 0.001)
    rig.set(ENV_DECAY, 0.05)
    rig.set(ENV_SUSTAIN, 1.0)
    rig.set(ENV_RELEASE, 0.01)
    # The default, set all the same: the noise takes rest on it (a note's noise from its own seed).
    rig.set(PHASE_MODE, PHASE_FIXED)
    rig.settle(0.3)


def hold(rig: Rig, name: str, seconds: float, note: int = C4) -> None:
    """A take that holds `note` for `seconds` after it has settled; the note starts LEAD_S into it."""
    def strike(started: float) -> None:
        rig.at(started, LEAD_S)
        rig.note_on(note, VELOCITY)

    try:
        rig.record(name, LEAD_S + SETTLE_S + seconds + TAIL_S, during=strike, from_onset=True)
    finally:
        rig.note_off(note)
    rig.settle(0.15)


def _piece_at(onset: int, sr: int, seconds: float, length: int) -> slice:
    start = onset + int(SETTLE_S * sr)
    wanted = int(seconds * sr)
    if start + wanted > length:
        raise ValueError(f"the take holds {(length - start) / sr:.2f} s of the settled note, {seconds:g} s wanted")
    return slice(start, start + wanted)


def piece(signal: np.ndarray, sr: int, seconds: float) -> np.ndarray:
    """`seconds` of the held note, SETTLE_S after its onset (the first sample over a thousandth of the peak)."""
    return signal[_piece_at(burst_onset(signal, sr, rel_threshold=1e-3), sr, seconds, len(signal))]


def stereo_piece(left: np.ndarray, right: np.ndarray, sr: int, seconds: float) -> tuple[np.ndarray, np.ndarray]:
    at = _piece_at(burst_onset(0.5 * (left + right), sr, rel_threshold=1e-3), sr, seconds, len(left))
    return left[at], right[at]


def _unmeasured(what: str, error: Exception, where: str) -> Reading:
    """A reading that could not be taken: a test without its value is no pass."""
    return near(what, math.nan, 0.0, nine=1.0, ten=0.1, unit="", where=where, hint=str(error))


# ── 1, 2: pink and brown against white ──────────────────────────────────

# A third-octave of a broad noise half a decibel off its neighbours is not
# heard (a band level is told apart in noise from about 1 dB); Kellet gives
# his pink as accurate to about 0.05 dB (not recomputed here), so a quarter
# of a decibel leaves room for the measurement. Over the UR22 its own noise
# adds to the bands a little.
BAND_NINE, BAND_TEN = (0.5, 0.7), (0.25, 0.4)
# Over the ten octaves of the audio band, 0.05 dB an octave is 0.5 dB from one end to the other.
SLOPE_NINE, SLOPE_TEN = (0.05, 0.08), (0.02, 0.04)
# The measurement resolves the limit of a 9 five times over.
SCATTER_NINE, SCATTER_TEN = (0.1, 0.15), (0.05, 0.08)

COLOURS = {
    "pink": (PINK, 1.0, f"{NOISE_WHERE} (pink_filter)",
             "Paul Kellet's coefficients are made for 44.1 kHz and do not follow the rate: the range in which "
             "they are 1/f starts at 9.2 Hz there, at 10 Hz at 48 kHz, at 20 Hz at 96 kHz"),
    "brown": (BROWN, 2.0, f"{NOISE_WHERE} (brown_filter)",
              "a leaky integrator, y = (y + 0.02 x) / 1.02: 1/f^2 only above its corner, ln(1.02) rate / 2 pi "
              "(151 Hz at 48 kHz), flat below it; its coefficients do not follow the rate either"),
}


def play_colour(rig: Rig, colour: str) -> None:
    rig.set(OSC_ENGINE, ENGINE_NOISE)
    rig.set(NOISE_COLOR, WHITE)
    rig.settle(0.1)
    hold(rig, f"cn_white_for_{colour}", COLOUR_S)
    rig.set(NOISE_COLOR, COLOURS[colour][0])
    rig.settle(0.1)
    hold(rig, f"cn_{colour}", COLOUR_S)


def judge_colour(takes: Takes, colour: str) -> list[Reading]:
    _value, exponent, where, hint = COLOURS[colour]
    try:
        white, sr = takes.mono(f"cn_white_for_{colour}")
        coloured, _ = takes.mono(f"cn_{colour}")
        found = colour_against_white(piece(coloured, sr, COLOUR_S), piece(white, sr, COLOUR_S), sr, exponent,
                                     highpass_hz=INFRASONIC_HZ)
    except ValueError as error:
        return [_unmeasured(f"{colour} against white", error, where)]
    worst = found["worst"]
    ideal = found["ideal_slope"]
    readings = [
        near(f"{colour}: the third-octave at {found['centres'][worst]:.0f} Hz against {ideal:.2f} dB/oct "
             f"(the furthest off of {len(found['centres'])}, 20 Hz to 20 kHz)",
             found["deviation_db"][worst], 0.0, nine=takes.limit(*BAND_NINE), ten=takes.limit(*BAND_TEN),
             unit="dB", where=where, hint=hint),
        near(f"{colour}: its slope, a line through the third-octaves", found["slope_db_per_octave"], ideal,
             nine=takes.limit(*SLOPE_NINE), ten=takes.limit(*SLOPE_TEN), unit="dB/oct", where=where, hint=hint),
        at_most(f"{colour}: what the measurement scatters by (the most uncertain third-octave)",
                float(np.max(found["scatter_db"])), nine=takes.limit(*SCATTER_NINE), ten=takes.limit(*SCATTER_TEN),
                unit="dB", where="src/dsp/voice_manager.zig (note_on, fixed_phase_for: the seed of a note's noise)",
                hint="the white and the coloured take share their random sequence only when both notes start "
                     "the noise from the same seed (phase mode fixed, the same key); otherwise every band is chance"),
    ]
    if takes.path != UR22:
        # The design is the ideal colour behind a second-order Butterworth at
        # 10 Hz; 1 dB more below 17.5 Hz is a quarter more of what the
        # high-pass was put in to take away, 0.25 dB what the measurement
        # tells apart. Not over the UR22: the loop is AC-coupled and wanders
        # below 5 Hz by itself (spectrum.py, AUDIBLE_FROM_HZ).
        readings.append(at_most(
            f"{colour}: what lies from 1 to 17.5 Hz, over what the 10 Hz high-pass of the design leaves",
            found["infrasonic_excess_db"], nine=1.0, ten=0.25, unit="dB",
            where=f"{NOISE_WHERE} (InfrasonicHp, INFRASONIC_CUTOFF_HZ)",
            hint="the high-pass runs behind the colour filter of each stream with the coefficients of the rate"))
    return readings


# ── 4: the noise follows the key ────────────────────────────────────────

KEYTRACK_WHERE = "src/dsp/noise_track.zig"
KEYTRACK_NOTES = {"C2": 36, "C4": C4}
# The corner at keytrack 1: this many times the note (noise_track.NOTE_MULTIPLE).
KEYTRACK_MULTIPLE = 16.0
# Both takes of a note start the noise from the same seed (phase mode
# fixed): their ratio is the filter alone, without chance, so three seconds
# are enough.
KEYTRACK_S = 3.0
# A band whose low-pass is this far down is left out: over the UR22 the
# loop's noise lies there.
KEYTRACK_FLOOR_DB = -30.0
# The level: the design gives back what the filter takes; a quarter of a
# decibel is not heard in a broad noise, half of one hardly.
KT_LEVEL_NINE, KT_LEVEL_TEN = (0.5, 0.7), (0.2, 0.3)
# The corner: a sixth of an octave is where a brightness is told apart.
KT_CORNER_NINE, KT_CORNER_TEN = 200.0, 100.0


def play_keytrack(rig: Rig) -> None:
    rig.set(OSC_ENGINE, ENGINE_NOISE)
    rig.set(NOISE_COLOR, WHITE)
    try:
        for name, note in KEYTRACK_NOTES.items():
            for amount in (0, 1):
                rig.set(NOISE_KEYTRACK, float(amount))
                rig.settle(0.1)
                hold(rig, f"cn_kt{amount}_{name}", KEYTRACK_S, note=note)
    finally:
        rig.set(NOISE_KEYTRACK, 0.0)


def _lowpass_power(freqs: np.ndarray, corner_hz: float, sr: int) -> np.ndarray:
    """The second-order Butterworth low-pass of the engine, bilinear (noise_track.zig, kept_power)."""
    w = np.tan(np.pi * np.minimum(freqs, 0.499 * sr) / sr) / np.tan(np.pi * corner_hz / sr)
    return 1.0 / (1.0 + w ** 4)


def _crossing_hz(centres: np.ndarray, ratios_db: np.ndarray, level_db: float) -> float:
    """Where the band ratios fall through `level_db`, between two centres on a log scale; nan if they do not."""
    for k in range(1, len(centres)):
        if ratios_db[k - 1] >= level_db > ratios_db[k]:
            t = (ratios_db[k - 1] - level_db) / (ratios_db[k - 1] - ratios_db[k])
            return float(centres[k - 1] * (centres[k] / centres[k - 1]) ** t)
    return math.nan


def judge_keytrack(takes: Takes) -> list[Reading]:
    readings = []
    for name, note in KEYTRACK_NOTES.items():
        corner = KEYTRACK_MULTIPLE * _note_hz(note)
        try:
            dry, sr = takes.mono(f"cn_kt0_{name}")
            wet, _ = takes.mono(f"cn_kt1_{name}")
            a, b = piece(wet, sr, KEYTRACK_S), piece(dry, sr, KEYTRACK_S)
        except ValueError as error:
            readings.append(_unmeasured(f"{name}: keytrack against none", error, KEYTRACK_WHERE))
            continue
        n = min(len(a), len(b))
        freqs = np.fft.rfftfreq(n, 1.0 / sr)
        lp = _lowpass_power(freqs, corner, sr)
        # What the design gives back: the white noise's power over the whole band.
        gain_db = -10.0 * math.log10(float(np.mean(lp[1:])))
        total_db = 10.0 * math.log10(float(np.sum(a[:n] ** 2)) / max(float(np.sum(b[:n] ** 2)), 1e-300))
        centres = third_octave_centres(25.0, min(20000.0, 0.45 * sr))
        lo, hi = band_edges(centres)
        measured = np.array([r["ratio_db"] for r in band_ratio_db(a[:n], b[:n], sr, np.append(lo, hi[-1]))])
        expected = np.array([10.0 * math.log10(float(np.mean(lp[(freqs >= l) & (freqs < h)]))) + gain_db
                             for l, h in zip(lo, hi)])
        judged = expected > KEYTRACK_FLOOR_DB + gain_db
        off = np.where(judged, measured - expected, 0.0)
        worst = int(np.argmax(np.abs(off)))
        found = _crossing_hz(centres, measured, gain_db - 3.0)
        wanted = _crossing_hz(centres, expected, gain_db - 3.0)
        readings += [
            near(f"{name}: the noise's level with keytrack 1 against without", total_db, 0.0,
                 nine=takes.limit(*KT_LEVEL_NINE), ten=takes.limit(*KT_LEVEL_TEN), unit="dB", where=KEYTRACK_WHERE,
                 hint=f"the low-pass takes {gain_db:.1f} dB of the white noise; the design gives it back"),
            near(f"{name}: the third-octave at {centres[worst]:.0f} Hz against the low-pass at {corner:.0f} Hz "
                 f"(the furthest off of {int(judged.sum())})", float(off[worst]), 0.0,
                 nine=takes.limit(*BAND_NINE), ten=takes.limit(*BAND_TEN), unit="dB", where=KEYTRACK_WHERE,
                 hint="second-order Butterworth, bilinear, corner 16 times the note, the gain of the level on top"),
            near(f"{name}: where the noise lies 3 dB under its passband, against the design ({wanted:.0f} Hz)",
                 1200.0 * math.log2(found / wanted) if found == found and wanted == wanted else math.nan, 0.0,
                 nine=KT_CORNER_NINE, ten=KT_CORNER_TEN, unit="cents", where=KEYTRACK_WHERE,
                 hint=f"measured at {found:.0f} Hz" if found == found else "the ratio did not fall 3 dB"),
        ]
    return readings


# ── 3: the stereo noise ─────────────────────────────────────────────────

STEREO_EDGES = (20.0, 200.0, 2000.0, 20000.0)
# Left and right are noises of two sequences: in twelve seconds the band of
# 20 to 200 Hz scatters by 0.16 dB, so 0.5 dB is three times that; a channel
# that is a decibel off its neighbour is heard as leaning to one side.
SIDES_NINE, SIDES_TEN = 0.5, 0.25
# Two independent noises of twelve seconds correlate by 0.01 or so; |r| of
# 0.05 narrows nothing that is heard, 0.03 is three times the scatter.
CORRELATION_NINE, CORRELATION_TEN = 0.05, 0.03
# Switched to stereo the noise is to keep its loudness: 0.2 dB is the
# smallest difference of level heard in an A/B, 0.1 dB the measurement's.
LOUDNESS_NINE, LOUDNESS_TEN = (0.2, 0.3), (0.1, 0.15)


def play_stereo(rig: Rig) -> None:
    rig.set(OSC_ENGINE, ENGINE_NOISE)
    rig.set(NOISE_COLOR, PINK)
    rig.set(NOISE_STEREO, 0)
    rig.settle(0.1)
    hold(rig, "cn_stereo_pink_mono", STEREO_S)
    rig.set(NOISE_STEREO, 1)
    rig.settle(0.1)
    hold(rig, "cn_stereo_pink", STEREO_S)
    rig.set(NOISE_COLOR, BROWN)
    rig.settle(0.1)
    hold(rig, "cn_stereo_brown", STEREO_S)


def judge_stereo(takes: Takes) -> list[Reading]:
    where = "src/engine/engine.zig (the right channel of the noise: noise_phase_r, pink_state/brown_state of NOISE_STREAM_OSC1_R)"
    readings = []
    pink_sides = None
    for colour in ("pink", "brown"):
        try:
            left, right, sr = takes.stereo(f"cn_stereo_{colour}")
            left, right = stereo_piece(left, right, sr, STEREO_S)
            bands = band_ratio_db(right, left, sr, STEREO_EDGES)
            together = correlation(left, right)
        except ValueError as error:
            readings.append(_unmeasured(f"{colour} stereo, right against left", error, where))
            continue
        if colour == "pink":
            pink_sides = (left, right, sr)
        ratios = np.array([band["ratio_db"] for band in bands])
        if takes.path == UR22:
            # The two channels of the loop have gains of their own (the gain
            # knobs of the interface): over the UR22 only the shape counts.
            ratios = ratios - ratios.mean()
        worst = int(np.argmax(np.abs(ratios)))
        band = bands[worst]
        readings.append(near(
            f"{colour} stereo: right against left, {band['lo_hz']:g} to {band['hi_hz']:g} Hz "
            f"(the furthest off of {len(bands)} bands; two noises scatter there by {band['sigma_db']:.2f} dB)",
            float(ratios[worst]), 0.0, nine=SIDES_NINE, ten=SIDES_TEN, unit="dB", where=where,
            hint="left and right run the same colour filter, each its own state, from two seeds"))
        readings.append(at_most(
            f"{colour} stereo: correlation of left and right (two independent noises: {together['sigma']:.3f})",
            abs(together["r"]), nine=CORRELATION_NINE, ten=CORRELATION_TEN, unit="", where=where,
            hint="the right channel takes its own PRNG state, seeded from the left one's (^ 0xDEADBEEF) on first use"))
    try:
        mono_left, mono_right, sr = takes.stereo("cn_stereo_pink_mono")
        mono_left, mono_right = stereo_piece(mono_left, mono_right, sr, STEREO_S)
        if pink_sides is None:
            raise ValueError("no stereo take to compare with")
        louder = loudness_lufs(pink_sides[:2], sr) - loudness_lufs([mono_left, mono_right], sr)
        readings.append(near(
            "pink: the stereo noise against the mono noise, loudness (BS.1770)", louder, 0.0,
            nine=takes.limit(*LOUDNESS_NINE), ten=takes.limit(*LOUDNESS_TEN), unit="dB",
            where="src/engine/engine.zig (the stereo voice goes to the bus as it is; a mono one through the pan of the middle)",
            hint="a mono voice in the middle goes out at cos(pi/4) a side (equal power); the stereo noise at 1 a side, "
                 "where the sub in the stereo buffer is put in the middle with 0.7071"))
    except ValueError as error:
        readings.append(_unmeasured("pink: the stereo noise against the mono noise", error, where))
    return readings


# ── 5: the octaves of the sub ───────────────────────────────────────────

SUB_OCTAVES = {0: 2, 1: 4, 2: 8}  # sub_octave -> divider (sub_harmonics.zig, get_sub_frequency)
SUB_NOTES = {"A4": A4, "C3": C3}
# A divider is exact. 0.1 cent at 55 Hz turns the sub a whole period against
# the main oscillator in 5 minutes; fundamental_hz reads a clean tone of 2.5 s far
# finer than a hundredth of a cent, and the UR22 copy shares the clock.
PITCH_NINE, PITCH_TEN = (0.1, 0.1), (0.02, 0.03)


def _sub_take(name: str, octave: int) -> str:
    return f"cn_sub_{name.lower()}_div{SUB_OCTAVES[octave]}"


def play_sub_octaves(rig: Rig) -> None:
    rig.set(OSC_ENGINE, ENGINE_SINE)
    rig.set(OSC_LEVEL, 0.0)  # the sub alone
    rig.set(SUB_SHAPE, SHAPES["sine"])
    rig.set(SUB_LEVEL, 1.0)
    for octave in SUB_OCTAVES:
        rig.set(SUB_OCTAVE, octave)
        rig.settle(0.1)
        for name, note in SUB_NOTES.items():
            hold(rig, _sub_take(name, octave), 2.5, note=note)


def judge_sub_octaves(takes: Takes) -> list[Reading]:
    readings = []
    where = f"{SUB_WHERE} (get_sub_frequency; process_block counts its own phase in single precision)"
    for octave, divider in SUB_OCTAVES.items():
        for name, note in SUB_NOTES.items():
            wanted = _note_hz(note) / divider
            what = f"sub {octave + 1} octave{'s' if octave else ''} under {name}: {wanted:.4f} Hz"
            try:
                mono, sr = takes.mono(_sub_take(name, octave))
                found = fundamental_hz(piece(mono, sr, 2.5), sr, wanted)
            except ValueError as error:
                readings.append(_unmeasured(what, error, where))
                continue
            # No partial near the divider (an octave off, or nothing) is no measurement of it.
            cents = found["cents_off"] if found["hz"] > 0.0 else math.nan
            readings.append(near(what, cents, 0.0, nine=takes.limit(*PITCH_NINE), ten=takes.limit(*PITCH_TEN),
                                 unit="ct", where=where,
                                 hint="the sub runs a phase of its own at the voice's frequency over the divider, "
                                      "f32 sums whose error grows as the sub's frequency falls; it is not taken "
                                      "from the main oscillator's phase"))
    return readings


# ── 6 to 8: the shapes of the sub, alone ────────────────────────────────

SUB_SHAPE_LEVEL = 0.5
SUB_SHAPE_OCTAVE = 0
# What each shape promises: the level of its fundamental for a wave of
# peak 1 (4/pi for the square, 8/pi^2 for the triangle) and the level of
# its odd partials against the fundamental (1/k and 1/k^2), the even ones absent.
SHAPE_LAWS = {
    "sine": (1.0, None),
    "square": (4.0 / math.pi, 1.0),
    "triangle": (8.0 / math.pi ** 2, 2.0),
}
# The gain of the sub and of the voice is arithmetic: 0.05 dB is 0.6 %,
# far under what is heard and far over the rounding of single precision.
# Over the UR22 the loop's gain is not taken out of a take
# (capture.load_ur22_segment returns the frames as recorded): internal only.
LEVEL_NINE, LEVEL_TEN = 0.05, 0.01
# A partial heard in a tone is changed audibly from about 1 dB (audit of the sound sources, section 6).
PARTIAL_NINE, PARTIAL_TEN = 0.5, 0.2
# An even partial 60 dB under the fundamental is not heard beside the odd ones.
EVEN_NINE, EVEN_TEN = -60.0, -80.0
# The sine's partials 2 to 10 together: the sine is a single-precision sin,
# about 140 dB clean; the UR22 has its own distortion near 100 dB down.
SINE_NINE, SINE_TEN = (-100.0, -85.0), (-110.0, -95.0)
# A line between the harmonics 90 dB under the strongest is below hearing
# at any level a sub is played at; as for hard sync (osc_analyzers, O10).
ALIAS_NINE, ALIAS_TEN = (90.0, 75.0), (100.0, 85.0)


def _shape_take(shape: str) -> str:
    return f"cn_sub_shape_{shape}"


def play_sub_shape(rig: Rig, shape: str) -> None:
    rig.set(OSC_ENGINE, ENGINE_SINE)
    rig.set(OSC_LEVEL, 0.0)
    rig.set(SUB_SHAPE, SHAPES[shape])
    rig.set(SUB_LEVEL, SUB_SHAPE_LEVEL)
    rig.set(SUB_OCTAVE, SUB_SHAPE_OCTAVE)
    rig.settle(0.1)
    hold(rig, _shape_take(shape), TONE_S, note=A4)


def judge_sub_shape(takes: Takes, shape: str) -> list[Reading]:
    wanted_hz = _note_hz(A4) / SUB_OCTAVES[SUB_SHAPE_OCTAVE]
    where = f"{SUB_WHERE} (process_block: the {shape})"
    try:
        mono, sr = takes.mono(_shape_take(shape))
        tone = piece(mono, sr, TONE_S)
        found = fundamental_hz(tone, sr, wanted_hz)
        if found["hz"] <= 0.0:
            raise ValueError(f"no sub near {wanted_hz:.1f} Hz")
        f0 = found["hz"]
        levels = harmonic_levels_db(tone, sr, f0, 16.5 * f0)
        lines = between_harmonics(tone, sr, f0)
    except ValueError as error:
        return [_unmeasured(f"{shape} sub", error, where)]
    factor, falls = SHAPE_LAWS[shape]
    against = levels - levels[0]
    readings = []
    if takes.path != UR22:
        readings.append(near(
            f"{shape} sub at level {SUB_SHAPE_LEVEL:g}: its fundamental",
            levels[0], 20.0 * math.log10(VOICE_PEAK * SUB_SHAPE_LEVEL * factor), nine=LEVEL_NINE, ten=LEVEL_TEN,
            unit="dBFS", where=f"{SUB_WHERE} (process_block: wave * level) and src/engine/engine.zig (VOICE_GAIN, the pan of the middle)",
            hint="a full oscillator in the middle at full velocity is a quarter of full scale; the sub is added "
                 "to the oscillators at its level and goes the same way"))
    if falls is None:
        upper = 10.0 * math.log10(float(np.sum(10.0 ** (against[1:10] / 10.0))))
        readings.append(at_most("sine sub: partials 2 to 10 together, under the fundamental", upper,
                                nine=takes.limit(*SINE_NINE), ten=takes.limit(*SINE_TEN), unit="dB", where=where))
    else:
        odd = np.arange(3, 16, 2)
        off = against[odd - 1] - (-20.0 * falls * np.log10(odd))
        worst = int(np.argmax(np.abs(off)))
        readings.append(near(f"{shape} sub: partial {odd[worst]} against 1/k{'^2' if falls == 2 else ''} "
                             "(the furthest off of the odd partials 3 to 15)", float(off[worst]), 0.0,
                             nine=PARTIAL_NINE, ten=PARTIAL_TEN, unit="dB", where=where))
        even = np.arange(2, 17, 2)
        loudest = int(np.argmax(against[even - 1]))
        readings.append(at_most(f"{shape} sub: partial {even[loudest]}, the strongest even one, under the fundamental",
                                float(against[even[loudest] - 1]), nine=EVEN_NINE, ten=EVEN_TEN, unit="dB",
                                where=where, hint="a square of half and half and a triangle have no even partials"))
    folded = folded_partial(lines["at_hz"], lines["f0_hz"], sr)
    readings.append(at_least(
        f"{shape} sub: the largest line between its harmonics, under the strongest", lines["distance_db"],
        nine=takes.limit(*ALIAS_NINE), ten=takes.limit(*ALIAS_TEN), unit="dB",
        where=f"{SUB_WHERE} (process_block: the square and the triangle are drawn without a band limit)",
        hint=f"at {lines['at_hz']:.0f} Hz" + (f", partial {folded} folded back ({folded * f0 / 1000:.1f} kHz)" if folded else "")))
    return readings


CHECKS = [
    Check("1-PinkColor", "quality", lambda rig: play_colour(rig, "pink"), lambda takes: judge_colour(takes, "pink"),
          ("cn_white_for_pink", "cn_pink"),
          about="pink falls 3.01 dB an octave against white, in every third-octave from 20 Hz to 20 kHz"),
    Check("2-BrownColor", "quality", lambda rig: play_colour(rig, "brown"), lambda takes: judge_colour(takes, "brown"),
          ("cn_white_for_brown", "cn_brown"),
          about="brown falls 6.02 dB an octave against white, in every third-octave from 20 Hz to 20 kHz"),
    Check("3-StereoNoise", "quality", play_stereo, judge_stereo,
          ("cn_stereo_pink_mono", "cn_stereo_pink", "cn_stereo_brown"),
          about="left and right of the stereo noise: the same colour, independent, as loud as the mono noise"),
    Check("4-NoiseKeytrack", "quality", play_keytrack, judge_keytrack,
          tuple(f"cn_kt{amount}_{name}" for name in KEYTRACK_NOTES for amount in (0, 1)),
          about="keytrack 1: a second-order low-pass at 16 times the note on the noise, its level kept, at C2 and C4"),
    Check("5-SubOctaves", "quality", play_sub_octaves, judge_sub_octaves,
          tuple(_sub_take(name, octave) for octave in SUB_OCTAVES for name in SUB_NOTES),
          about="the sub one, two and three octaves under A4 and C3, on the divider"),
    Check("6-SubSine", "quality", lambda rig: play_sub_shape(rig, "sine"), lambda takes: judge_sub_shape(takes, "sine"),
          (_shape_take("sine"),), about="the sine sub alone: its level, nothing above it, nothing folded"),
    Check("7-SubSquare", "quality", lambda rig: play_sub_shape(rig, "square"),
          lambda takes: judge_sub_shape(takes, "square"), (_shape_take("square"),),
          about="the square sub alone: its level, odd partials at 1/k, nothing folded"),
    Check("8-SubTriangle", "quality", lambda rig: play_sub_shape(rig, "triangle"),
          lambda takes: judge_sub_shape(takes, "triangle"), (_shape_take("triangle"),),
          about="the triangle sub alone: its level, odd partials at 1/k^2, nothing folded"),
]


def get_result_recording_map() -> dict[str, list[str]]:
    return recording_map(CHECKS)


def run_colored_noise_suite(adapter: TransportAdapter, calibration: dict, test_filter: set[str] | None = None) -> list[dict]:
    """Run the checks of the noise colours and the sub oscillator (all, or those named in `test_filter`)."""
    return run_checks(adapter, calibration, CHECKS, test_filter=test_filter, prepare=prepare)
