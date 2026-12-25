"""The output stage: what becomes of a sound over full scale, and that one under it stays as it is.

Every sound of the engine goes through it last, on its way to the converter
(src/dsp/effects/output_stage.zig, called at the end of Engine.process in
src/engine/engine.zig). It is a soft knee at eight times the sample rate,
straight up to 0.90 and a tanh towards 0.97 above; a limiter behind it for
what the band limit lifts over 0.985; and a line of 32 samples that every
sound takes: under the knee that is all, a sample over it is seen 32 samples
before it leaves, the stage settles on what it has kept and comes in over the
signal from the line (which is where the stage's own output is in time), and
half a second after the last sample over the knee it goes out again, over 50 ms.

Each check holds what it measures against the code's own numbers
(analyzers/objective/output_stage_model.py):

  1-Curve        a sine at 220 Hz and at 988 Hz from just over the knee to
                 18 dB over full scale: its level against the curve and the
                 limiter, its highest sample against the limit
  2-UnderKnee    under the knee the stage is not there: level and partials
                 as they went in (two sines and a saw)
  3-Harmonics    the THD against what the curve makes at +1, +3, +6 and
                 +12 dBFS, the partial furthest from the curve's, and the
                 largest line on no partial (folded harmonics, a gain that
                 moves)
  4-TruePeak     the peak of the wave between the samples of a sine near
                 Nyquist, a saw and a square, 6 dB over full scale (the
                 wave itself at eight points a sample; the meter of
                 BS.1770-4 is 0.2 dB off at some pitches and is named
                 beside it)
  5-Release      after a peak the limiter holds 20 ms, lets go with 100 ms
                 and comes back with 10 ms
  6-FadeComb     the level of a tone while the stage comes in and goes out
                 (the stage is 5.8 samples late; an even blend of it and a
                 signal that is not as late is a comb with its notch near
                 4.4 kHz: until 2026-11-26 the engine blended so, 38 dB deep
                 at 4435 Hz)
  7-InOutStep    the stage comes in and goes out under a held tone without
                 a step

A tone is brought over full scale with the master EQ (every band at +12 dB,
for a sine nothing but level), the layer level (2) and the master volume (up
to 4). Behind the stage a level is bounded and says nothing of how far over
it was, so each tone is first recorded at a volume where everything is
linear, and its level at another volume is the ratio of the two volumes.
That ratio is read from the engine's capture on the UR22 path as well: the
drive is the engine's, what came out is the path's.

Until 2026-11-25 the suite judged the energy off the harmonics and the
highest sample only: a hard clipper with oversampling (over 10 % THD), a
stage that turned the level 20 dB too far down and a peak over 0 dBTP
between the samples all scored 10 (audit of the effect suites, B6), and its
measure of steps over a whole recording passed a step of 2.7 % of the tone
(B5).
"""
from __future__ import annotations

import math

import numpy as np

from ..analyzers.objective.harmonics import between_harmonics, folded_partial
from ..analyzers.objective.output_stage_model import (
    HOLD_S, KNEE, KNEE_DB, LIMIT, LIMIT_DB, RELEASE_S, RISE_S, STAY_S,
    amplitude_for_peak, blend_dip_db, blend_notch_hz, drop_envelope, model_levels_db, model_thd_db,
    ideal_tone, recovery_marks, stage_delay_samples, stage_tone,
)
from ..analyzers.objective.tones import deepest_dip_db, partial_amplitudes, thd_db, tone_envelope, tone_window
from ..analyzers.objective.peaks import true_peak, wave_peak
from ..analyzers.objective.pitch import fundamental_hz
from ..analyzers.objective.transient import swept_without_step
from ..core.capture import SAMPLE_RATE, calibration_offsets_db
from ..core.checks import INTERNAL, UR22, Check, MissingTake, Rig, Takes, recording_map, run_checks
from ..core.reading import Reading, at_least, at_most, near
from ..core.transport import TransportAdapter

WHERE = "src/dsp/effects/output_stage.zig"
# The rate the engine runs at on the appliance: the stage's numbers are in its samples.
ENGINE_RATE = float(SAMPLE_RATE)

# ParamIDs (src/engine/param.zig).
MASTER_VOLUME, OSC_WAVE, OSC_LEVEL, FILTER_BYPASS = 5, 10, 13, 28
ENV_ATTACK, ENV_DECAY, ENV_SUSTAIN, ENV_RELEASE = 40, 41, 42, 43
EQ_GAIN_BASE, EQ_BANDS = 88, 8
LAYER_LEVEL = 266

WAVE_SINE, WAVE_SAW, WAVE_SQUARE = 0, 1, 2
# engine.zig: MASTER_VOLUME_MAX, LAYER_LEVEL_MAX; param.zig: the EQ's range.
MAX_VOLUME = 4.0
LAYER_LEVEL_MAX = 2.0
EQ_BOOST_DB = 12.0

A3, C4, B5, C7, C8, CS8, DS9, G9 = 57, 60, 83, 96, 108, 109, 123, 127
VELOCITY = 127

# The volume every tone is first recorded at. With all the boosts a sine
# comes out at up to about 4 per unit of volume (the peak of a saw a little
# higher): 0.2 here, far under the knee and 20 dB over the loop's noise. A
# reference over LINEAR_PEAK is not linear enough to count from.
REF_VOLUME = 0.05
LINEAR_PEAK = 0.5
# A take: 1.2 s, judged from 0.2 s on over 1.0 s (the volume glides within
# 20 ms, the limiter settles within 50 ms; a second resolves partials 1 Hz apart).
TAKE_S = 1.2
SKIP_S = 0.2
SPAN_S = 1.0
# After the volume is set: glide, the stage fading in, the limiter.
SETTLE_S = 0.4


def note_hz(note: int) -> float:
    return 440.0 * 2.0 ** ((note - 69) / 12.0)


def prepare(rig: Rig) -> None:
    """One sine voice, nothing in its way, the master EQ up 12 dB in every band and the layer at twice its level."""
    rig.set(MASTER_VOLUME, REF_VOLUME)
    rig.set(OSC_WAVE, WAVE_SINE)
    rig.set(OSC_LEVEL, 1.0)
    rig.set(FILTER_BYPASS, 1)
    rig.set(ENV_ATTACK, 0.001)
    rig.set(ENV_DECAY, 0.05)
    rig.set(ENV_SUSTAIN, 1.0)
    rig.set(ENV_RELEASE, 0.005)
    for band in range(EQ_BANDS):
        rig.set(EQ_GAIN_BASE + band, EQ_BOOST_DB)
    rig.set(LAYER_LEVEL, LAYER_LEVEL_MAX)
    rig.settle(0.3)


# ── what every check reads ──────────────────────────────────────────────

def _steady(signal: np.ndarray, sr: int) -> np.ndarray:
    start = int(SKIP_S * sr)
    return signal[start:start + int(SPAN_S * sr)]


def _hz(signal: np.ndarray, sr: int, note: int) -> float:
    """The tone's frequency as it was played, to a fraction of a cent (the note's, if none is found near it)."""
    nominal = note_hz(note)
    found = fundamental_hz(signal, sr, nominal)["hz"]
    return found if found > 0.0 and abs(1200.0 * math.log2(found / nominal)) < 20.0 else nominal


def _tone(takes: Takes, name: str, note: int) -> tuple[np.ndarray, int, float]:
    mono, sr = takes.mono(name)
    part = _steady(mono, sr)
    return part, sr, _hz(part, sr, note)


def _fundamental(part: np.ndarray, sr: int, hz: float) -> float:
    return float(partial_amplitudes(part, sr, hz, top_hz=hz)[0])


def _engine_stereo(takes: Takes, name: str) -> tuple[np.ndarray, np.ndarray, int]:
    """Both channels at the engine's level: the UR22 copy is brought back by the calibrated gain of the loop."""
    left, right, sr = takes.stereo(name)
    if takes.path == UR22:
        offsets = calibration_offsets_db(takes.calibration)
        if offsets is None:
            raise MissingTake(f"'{name}': the loop has no calibrated gain, its copy says nothing about full scale")
        left = left * 10.0 ** (-offsets[0] / 20.0)
        right = right * 10.0 ** (-offsets[1] / 20.0)
    return left, right, sr


def _highest(takes: Takes, name: str, steady: bool = True) -> float:
    left, right, sr = _engine_stereo(takes, name)
    if steady:
        left, right = _steady(left, sr), _steady(right, sr)
    return float(max(np.abs(left).max(), np.abs(right).max()))


def _engine_takes(takes: Takes) -> Takes:
    return takes if takes.path == INTERNAL else Takes(INTERNAL, takes.calibration)


def _per_volume(takes: Takes, ref: str, note: int, by_peak: bool = False) -> float:
    """The tone of `ref` per unit of master volume on the engine's capture: its amplitude, or its highest sample."""
    engine = _engine_takes(takes)
    if by_peak:
        return _highest(engine, ref) / REF_VOLUME
    part, sr, hz = _tone(engine, ref, note)
    return _fundamental(part, sr, hz) / REF_VOLUME


def _volume(per_volume: float, wanted: float) -> float:
    return float(min(MAX_VOLUME, wanted / per_volume))


def _db(value: float) -> float:
    return float(20.0 * math.log10(max(value, 1e-300)))


def _check_linear(ref: str, level: float) -> None:
    if level > LINEAR_PEAK:
        raise RuntimeError(f"the reference '{ref}' is at {level:.2f}: not where everything is linear")


def _hold_and_record(rig: Rig, note: int, ref: str, series: list[tuple[str, float]], by_peak: bool = False) -> None:
    """Hold `note`: record it at REF_VOLUME as `ref`, then at the level (amplitude, or highest sample) of each of `series`."""
    rig.set(MASTER_VOLUME, REF_VOLUME)
    rig.settle(0.1)
    rig.note_on(note, VELOCITY)
    rig.settle(0.4)
    try:
        rig.record(ref, TAKE_S)
        per_volume = _per_volume(Takes(INTERNAL), ref, note, by_peak)
        _check_linear(ref, per_volume * REF_VOLUME)
        for name, wanted in series:
            rig.set(MASTER_VOLUME, _volume(per_volume, wanted))
            rig.settle(SETTLE_S)
            rig.record(name, TAKE_S)
    finally:
        rig.note_off(note)
        rig.set(MASTER_VOLUME, REF_VOLUME)
        rig.settle(0.2)


# ── 1: the level and the peak a sine comes out at ───────────────────────

CURVE_TONES = ((A3, "a3"), (B5, "b5"))
# Just over the knee, then 1 to 18 dB over full scale.
CURVE_DRIVES = (0.95,) + tuple(10.0 ** (db / 20.0) for db in (1.0, 3.0, 6.0, 12.0, 18.0))


def _curve_name(key: str, i: int) -> str:
    return f"os_curve_{key}_{i}"


def play_curve(rig: Rig) -> None:
    for note, key in CURVE_TONES:
        _hold_and_record(rig, note, f"os_curve_{key}_ref",
                         [(_curve_name(key, i), wanted) for i, wanted in enumerate(CURVE_DRIVES)])


def judge_curve(takes: Takes) -> list[Reading]:
    readings = []
    for note, key in CURVE_TONES:
        ref_name = f"os_curve_{key}_ref"
        ref, sr, hz = _tone(takes, ref_name, note)
        ref_amp = _fundamental(ref, sr, hz)
        per_volume = _per_volume(takes, ref_name, note)
        for i, wanted in enumerate(CURVE_DRIVES):
            name = _curve_name(key, i)
            volume = _volume(per_volume, wanted)
            drive = per_volume * volume
            part, sr_i, hz_i = _tone(takes, name, note)
            gain_db = _db(_fundamental(part, sr_i, hz_i) / ref_amp * REF_VOLUME / volume)
            model = stage_tone(drive, hz, ENGINE_RATE)
            label = f"{hz:.0f} Hz at {_db(drive):+.1f} dBFS"
            # The curve is computed in double precision and the band limit
            # is flat to a millionth of a dB below 20 kHz; the limiter holds
            # the peak of the wave, which its taps read to 0.03 dB (PEAK_TAPS).
            # 0.05 dB is far under what is heard of a level,
            # the loop's own level is good to a few hundredths between two
            # takes of the same tone.
            readings.append(near(f"{label}: level of the tone through the stage", gain_db, model["level_db"],
                                 nine=takes.limit(0.05, 0.1), ten=takes.limit(0.01, 0.03), unit="dB",
                                 where=f"{WHERE} (curve; process: the limiter)",
                                 hint=f"the curve gives {model['curve_db']:+.3f} dB, the limiter {model['limiter_db']:+.3f} dB "
                                      f"(it sees a peak of {model['peak']:.4f} behind the band limit)"))
            highest_db = _db(_highest(takes, name))
            # The stage's own promise is 0.985 for every sample (f32 rounds
            # by 1e-7). Through the loop a converter shows the wave between
            # the samples and the calibrated gain is good to 0.2 dB.
            readings.append(at_most(f"{label}: highest sample", highest_db,
                                    nine=LIMIT_DB + takes.limit(0.01, 0.3), ten=LIMIT_DB + takes.limit(0.001, 0.15),
                                    unit="dBFS", where=f"{WHERE} (process: the limiter, LIMIT)",
                                    hint="no sample leaves the stage over 0.985 once it is in"))
            if model["peak"] > LIMIT * 10.0 ** (0.05 / 20.0):
                # The limiter holds the peak of the wave, between the samples
                # as well, and where it is in the wave leaves at the limit.
                # Its taps read a wave to 0.03 dB (they are flat to 19.5 kHz
                # and let 0.3 % of the images through; a tone driven this
                # far has partials up to half the rate), and what is asked of
                # it is that nothing is over: 0.05 dB under the limit is not
                # heard, over it is the reading above and the true peak's.
                left, right, sr_w = _engine_stereo(takes, name)
                wave_db = _db(max(wave_peak(_steady(left, sr_w)), wave_peak(_steady(right, sr_w))))
                readings.append(near(f"{label}: the limiter brings the peak of the wave to its limit", wave_db, LIMIT_DB,
                                     nine=takes.limit(0.05, 0.3), ten=takes.limit(0.02, 0.15), unit="dBTP",
                                     where=f"{WHERE} (limit: wanted = LIMIT / peak; PEAK_TAPS)",
                                     hint=f"it turns the level down by what is over, and no more; highest sample "
                                          f"{highest_db:+.3f} dBFS"))
    return readings


# ── 2: under the knee the stage is not there ────────────────────────────

UNDER = ((A3, "a3", WAVE_SINE), (B5, "b5", WAVE_SINE), (C4, "c4_saw", WAVE_SAW))
# The highest sample of the take: 0.2 dB under the knee.
UNDER_PEAK = 0.88


def play_under(rig: Rig) -> None:
    for note, key, wave in UNDER:
        rig.set(OSC_WAVE, wave)
        rig.settle(0.1)
        _hold_and_record(rig, note, f"os_under_{key}_ref", [(f"os_under_{key}", UNDER_PEAK)], by_peak=True)


def judge_under(takes: Takes) -> list[Reading]:
    readings = []
    top = takes.limit(20000.0, 16000.0)
    where = f"{WHERE} (process: at rest while no sample of a block is over the knee)"
    for note, key, _wave in UNDER:
        ref_name, name = f"os_under_{key}_ref", f"os_under_{key}"
        ref, sr, hz = _tone(takes, ref_name, note)
        under, sr_u, hz_u = _tone(takes, name, note)
        volume = _volume(_per_volume(takes, ref_name, note, by_peak=True), UNDER_PEAK)
        a_ref = partial_amplitudes(ref, sr, hz, top)
        a_under = partial_amplitudes(under, sr_u, hz_u, top)
        label = f"{key} at {UNDER_PEAK:g}"
        # Nothing turns the level: it is the volume's to the rounding of a
        # float. 0.005 dB is what a level read over a second resolves with
        # room; the loop is linear to a few hundredths over 20 dB.
        readings.append(near(f"{label}: level against the volume", _db(a_under[0] / a_ref[0] * REF_VOLUME / volume), 0.0,
                             nine=takes.limit(0.005, 0.05), ten=takes.limit(0.001, 0.01), unit="dB", where=where,
                             hint="the stage's knee is 0.90; under it nothing may be turned"))
        # What lies 120 dB under a tone (90 through the loop) is the float's
        # and the converter's, not the stage's.
        floor = takes.limit(-120.0, -90.0)
        readings.append(at_most(f"{label}: partials above the first, against the linear take",
                                max(thd_db(a_under), floor) - max(thd_db(a_ref), floor),
                                nine=1.0, ten=0.3, unit="dB", where=where,
                                hint="no distortion of a sound under the knee"))
        rel_ref = 20.0 * np.log10(np.maximum(a_ref, 1e-300) / a_ref[0])
        rel_under = 20.0 * np.log10(np.maximum(a_under, 1e-300) / a_under[0])
        seen = np.nonzero(rel_ref[1:] > takes.limit(-80.0, -60.0))[0] + 1
        if len(seen):
            off = rel_under[seen] - rel_ref[seen]
            worst = int(np.argmax(np.abs(off)))
            k = int(seen[worst]) + 1
            # A partial of a saw keeps its level against the fundamental to
            # the float's rounding; 0.01 dB is far under any colour.
            readings.append(at_most(f"{label}: the partial furthest from the linear take (the {k}th, {k * hz:.0f} Hz, "
                                    f"{off[worst]:+.4f} dB)", abs(float(off[worst])),
                                    nine=takes.limit(0.01, 0.1), ten=takes.limit(0.002, 0.03), unit="dB", where=where,
                                    hint="the timbre of a sound under the knee is the timbre that went in"))
        between_ref = between_harmonics(ref, sr, hz)["sum_db"]
        between_under = between_harmonics(under, sr_u, hz_u)["sum_db"]
        floor = takes.limit(-130.0, -90.0)
        readings.append(at_most(f"{label}: what lies on no partial, against the linear take",
                                max(between_under, floor) - max(between_ref, floor), nine=1.0, ten=0.3, unit="dB",
                                where=where, hint="nothing folded, nothing moved"))
        if takes.path == INTERNAL:
            # The control: a take over the knee has not tested this.
            readings.append(at_most(f"{label}: highest sample of the take (it has to stay under the knee)",
                                    _highest(takes, name), nine=KNEE, ten=UNDER_PEAK + 0.005, unit="",
                                    where="audio_ears/suites/output_stage.py (play_under)"))
    return readings


# ── 3: the partials the curve makes, and nothing else ───────────────────

HARMONIC_TONES = ((A3, "a3"), (B5, "b5"), (C8, "c8"))
HARMONIC_DRIVES_DB = (1.0, 3.0, 6.0, 12.0)


def _harmonic_name(key: str, db: float) -> str:
    return f"os_harm_{key}_{int(db)}"


def play_harmonics(rig: Rig) -> None:
    for note, key in HARMONIC_TONES:
        _hold_and_record(rig, note, f"os_harm_{key}_ref",
                         [(_harmonic_name(key, db), 10.0 ** (db / 20.0)) for db in HARMONIC_DRIVES_DB])


def judge_harmonics(takes: Takes) -> list[Reading]:
    readings = []
    # The loop's converters fall off towards 20 kHz: its partials are read to 16 kHz.
    top = takes.limit(20000.0, 16000.0)
    for note, key in HARMONIC_TONES:
        per_volume = _per_volume(takes, f"os_harm_{key}_ref", note)
        for db in HARMONIC_DRIVES_DB:
            name = _harmonic_name(key, db)
            part, sr, hz = _tone(takes, name, note)
            drive = per_volume * _volume(per_volume, 10.0 ** (db / 20.0))
            model = ideal_tone(drive, hz, ENGINE_RATE)
            with_taps = stage_tone(drive, hz, ENGINE_RATE)
            measured = partial_amplitudes(part, sr, hz, top)
            label = f"{hz:.0f} Hz at {_db(drive):+.1f} dBFS"
            # The target is the curve alone, with nothing of the code in
            # it. With the code's own taps in it, as it was, the target was
            # 0.115 dB off the curve for a C8 and passed a stage 0.11 dB off.
            # The loop adds its own THD 90 dB down.
            readings.append(near(f"{label}: THD (partials up to {top / 1000:g} kHz)", thd_db(measured),
                                 model_thd_db(model, top), nine=takes.limit(0.1, 0.3), ten=takes.limit(0.02, 0.1),
                                 unit="dB", where=f"{WHERE} (curve; shaped: the mean of the curve and the taps)",
                                 hint="what the curve makes of a sine at this level; with the taps and the mean of the "
                                      f"code in it {model_thd_db(with_taps, top):+.3f} dB"))
            ks, levels = model_levels_db(model, top)
            rel = 20.0 * np.log10(np.maximum(measured, 1e-300) / measured[0])
            found = [(abs(rel[k - 1] - level), int(k), float(rel[k - 1] - level))
                     for k, level in zip(ks, levels) if k >= 2 and level >= -60.0 and k - 1 < len(rel)]
            if found:
                _, k, off = max(found)
                # A partial 60 dB down is read to 0.01 dB. 0.2 dB of one
                # partial is no colour anyone hears.
                readings.append(at_most(f"{label}: the partial furthest from the curve's (the {k}th, {k * hz:.0f} Hz, "
                                        f"{off:+.2f} dB)", abs(off), nine=takes.limit(0.2, 0.5),
                                        ten=takes.limit(0.05, 0.2), unit="dB",
                                        where=f"{WHERE} (curve, shaped) and src/dsp/utilities/halfband.zig",
                                        hint="each partial at the level the curve gives it"))
            lines = between_harmonics(part, sr, hz)
            folded = folded_partial(lines["at_hz"], hz, int(ENGINE_RATE))
            # A line on no partial is heard by itself, unmasked where it is
            # far from the partials: 80 dB under the tone it is near the
            # floor of a 16-bit converter, 90 dB is what the stage claims
            # for C8 6 dB over (output_stage.zig:42). The loop resolves 70.
            readings.append(at_least(f"{label}: the strongest partial over the largest line on none "
                                     f"({lines['at_hz']:.0f} Hz" + (f", the {folded}th partial folded" if folded else "")
                                     + ")", lines["distance_db"], nine=takes.limit(80.0, 70.0),
                                     ten=takes.limit(90.0, 80.0), unit="dB",
                                     where="src/dsp/utilities/halfband.zig (FIRST, SECOND) and "
                                           f"{WHERE} (process: the limiter's gain)",
                                     hint=f"all that lies between is {lines['sum_db']:.1f} dB under the partials: folded "
                                          "harmonics, or the sidebands of a gain that moves with the samples"))
    return readings


# ── 4: the peak between the samples ─────────────────────────────────────

TRUE_PEAK = (("g9", G9, WAVE_SINE), ("c4_saw", C4, WAVE_SAW), ("c4_square", C4, WAVE_SQUARE))
# The highest sample that goes in: 6 dB over full scale.
TRUE_PEAK_IN = 2.0


def play_true_peak(rig: Rig) -> None:
    for key, note, wave in TRUE_PEAK:
        rig.set(OSC_WAVE, wave)
        rig.settle(0.1)
        _hold_and_record(rig, note, f"os_tp_{key}_ref", [(f"os_tp_{key}", TRUE_PEAK_IN)], by_peak=True)


def judge_true_peak(takes: Takes) -> list[Reading]:
    readings = []
    for key, note, _wave in TRUE_PEAK:
        name = f"os_tp_{key}"
        left, right, sr = _engine_stereo(takes, name)
        left, right = _steady(left, sr), _steady(right, sr)
        highest_db = _db(float(max(np.abs(left).max(), np.abs(right).max())))
        peak_db = _db(max(wave_peak(left), wave_peak(right)))
        meter_db = _db(max(true_peak(left), true_peak(right)))
        label = f"{key} ({note_hz(note):.0f} Hz) 6 dB over"
        # Over 0 dBTP a converter's reconstruction clips (a 9 up to 0); a
        # 10 where the limit of the stage holds between the samples too.
        # Through the loop the converter has already made the wave, and
        # the calibrated gain is good to 0.2 dB. Until 2026-11-26 this was
        # read with the filter of BS.1770-4, which is +0.21 dB at 12544 Hz:
        # a wave under the limit read over full scale.
        readings.append(at_most(f"{label}: the peak of the wave, between the samples as well", peak_db,
                                nine=takes.limit(0.0, 0.3), ten=takes.limit(LIMIT_DB, 0.1), unit="dBTP",
                                where=f"{WHERE} (limit: PEAK_PHASES, the wave between the samples; PEAK_TAPS)",
                                hint=f"highest sample {highest_db:+.2f} dBFS; a meter after BS.1770-4 reads "
                                     f"{meter_db:+.2f} dBTP (its filter is up to 0.24 dB off)"))
        readings.append(at_most(f"{label}: highest sample", highest_db,
                                nine=LIMIT_DB + takes.limit(0.01, 0.3), ten=LIMIT_DB + takes.limit(0.001, 0.15),
                                unit="dBFS", where=f"{WHERE} (process: the limiter, LIMIT)"))
    return readings


# ── 5: how the limiter lets go ──────────────────────────────────────────

RELEASE_NOTE = DS9
# 9956 Hz: from the third partial (29.9 kHz) on, the band limit takes what
# the curve makes, and what the limiter sees is a sine of the curve's
# fundamental. Under 0.95 the stage stays in (the knee is passed) and the
# limiter has nothing to do (0.946 out); 1.5 lifts it to 1.13, 1.2 dB over.
RELEASE_LOW = 0.95
RELEASE_TOP = 1.5
RELEASE_AT_S = 0.3
RELEASE_TAKE_S = 1.0


def play_release(rig: Rig) -> None:
    rig.set(MASTER_VOLUME, REF_VOLUME)
    rig.settle(0.1)
    rig.note_on(RELEASE_NOTE, VELOCITY)
    rig.settle(0.4)
    try:
        rig.record("os_release_ref", TAKE_S)
        per_volume = _per_volume(Takes(INTERNAL), "os_release_ref", RELEASE_NOTE)
        _check_linear("os_release_ref", per_volume * REF_VOLUME)
        low, top = _volume(per_volume, RELEASE_LOW), _volume(per_volume, RELEASE_TOP)
        rig.set(MASTER_VOLUME, low)
        rig.settle(0.6)

        def up_and_down(started: float) -> None:
            # Up, and down again while the volume is still gliding up (a
            # control is sent 20 ms after the one before): the limiter took
            # its last peak just before the drop.
            rig.at(started, RELEASE_AT_S)
            rig.set(MASTER_VOLUME, top)
            rig.set(MASTER_VOLUME, low)

        rig.record("os_release", RELEASE_TAKE_S, during=up_and_down)
    finally:
        rig.note_off(RELEASE_NOTE)
        rig.set(MASTER_VOLUME, REF_VOLUME)
        rig.settle(0.2)


def judge_release(takes: Takes) -> list[Reading]:
    _ref, _sr_ref, hz = _tone(takes, "os_release_ref", RELEASE_NOTE)
    mono, sr = takes.mono("os_release")
    measured = recovery_marks(_db_array(tone_envelope(mono, sr, hz)), sr, search=(int(0.1 * sr), len(mono)))
    depth = measured["depth"]
    per_volume = _per_volume(takes, "os_release_ref", RELEASE_NOTE)
    low = per_volume * _volume(per_volume, RELEASE_LOW)
    top = per_volume * _volume(per_volume, RELEASE_TOP)
    asked = _db(stage_tone(top, hz, ENGINE_RATE)["peak"] / LIMIT)
    readings = [at_least("how far the limiter was down after the peak (held gain under its end)", depth,
                         nine=0.5, ten=1.0, unit="dB", where=f"{WHERE} (process: wanted = LIMIT / peak)",
                         hint=f"{hz:.0f} Hz at {_db(top):+.1f} dBFS asks for {asked:.2f} dB; under half a dB there is "
                              "too little to let go of for the times to mean anything")]
    # The same marks on the code's limiter fed what the drop gives it.
    peak_held = LIMIT * 10.0 ** (max(depth, 0.0) / 20.0)
    model = drop_envelope(amplitude_for_peak(peak_held, hz, ENGINE_RATE), low, hz, ENGINE_RATE)
    model = np.convolve(model, tone_window(hz, ENGINE_RATE), mode="same")
    expected = recovery_marks(_db_array(model), ENGINE_RATE)
    hint = (f"{depth:.2f} dB held; the code holds the peak {HOLD_S * 1e3:g} ms, lets it go with {RELEASE_S * 1e3:g} ms "
            f"and brings the gain back with {RISE_S * 1e3:g} ms")
    # Where the last peak was taken is known to a millisecond (the level was
    # still rising when the drop came); 2 ms is a tenth of the hold.
    for mark, what, nine, ten in (("tenth", "a tenth of the way back", 2.0, 0.5),
                                  ("half", "half way back", 2.0, 0.5),
                                  ("close", "back to within 0.1 dB", 3.0, 1.0)):
        got = (measured[mark] - measured["fall"]) * 1000.0 / sr
        want = (expected[mark] - expected["fall"]) * 1000.0 / ENGINE_RATE
        readings.append(near(f"gain {what} after the drop", got, want, nine=nine, ten=ten, unit="ms",
                             where=f"{WHERE} (process: held < hold, peak *= release, gain += rise)", hint=hint))
    return readings


def _db_array(values: np.ndarray) -> np.ndarray:
    return 20.0 * np.log10(np.maximum(np.asarray(values, dtype=np.float64), 1e-12))


# ── 6 and 7: the stage coming in and going out ──────────────────────────

FADE_TONES = ((C7, "c7"), (CS8, "cs8"))
FADE_LOW = 0.80
FADE_HIGH = 0.93
STEP_NOTE = A3
STEP_HIGH = 0.95
UP_AT_S = 0.3
DOWN_AT_S = 0.8
# The stage leaves half a second after the last sample over the knee.
IN_OUT_TAKE_S = 1.7


def _in_and_out(rig: Rig, note: int, ref: str, name: str, high: float) -> None:
    """Hold `note` under the knee, lift it over for half a second and back: the stage comes in and, later, goes out."""
    rig.set(MASTER_VOLUME, REF_VOLUME)
    rig.settle(0.1)
    rig.note_on(note, VELOCITY)
    rig.settle(0.4)
    try:
        rig.record(ref, TAKE_S)
        per_volume = _per_volume(Takes(INTERNAL), ref, note)
        _check_linear(ref, per_volume * REF_VOLUME)
        low, up = _volume(per_volume, FADE_LOW), _volume(per_volume, high)
        rig.set(MASTER_VOLUME, low)
        rig.settle(0.6)

        def up_and_back(started: float) -> None:
            rig.at(started, UP_AT_S)
            rig.set(MASTER_VOLUME, up)
            rig.at(started, DOWN_AT_S)
            rig.set(MASTER_VOLUME, low)

        rig.record(name, IN_OUT_TAKE_S, during=up_and_back)
    finally:
        rig.note_off(note)
        rig.set(MASTER_VOLUME, REF_VOLUME)
        rig.settle(0.2)


def _moments(takes: Takes, name: str) -> tuple[float, float, float]:
    """When the stage came in and when it began to leave (seconds), from the engine's capture, and its highest sample."""
    left, right, sr = _engine_takes(takes).stereo(name)
    level = np.maximum(np.abs(left), np.abs(right))
    over = np.nonzero(level > KNEE)[0]
    if len(over) == 0:
        return float("nan"), float("nan"), float(level.max())
    return over[0] / sr, over[-1] / sr + STAY_S, float(level.max())


def _over_the_knee(label: str, highest: float) -> Reading:
    # The control: a take that did not pass the knee has not tested this.
    return at_least(f"{label}: highest sample while the tone is up (the stage comes in over the knee)", _db(highest),
                    nine=KNEE_DB, ten=KNEE_DB + 0.2, unit="dBFS",
                    where="audio_ears/suites/output_stage.py (_in_and_out)")


def play_fade(rig: Rig) -> None:
    for note, key in FADE_TONES:
        _in_and_out(rig, note, f"os_fade_{key}_ref", f"os_fade_{key}", FADE_HIGH)


def judge_fade(takes: Takes) -> list[Reading]:
    readings = []
    notch = blend_notch_hz(ENGINE_RATE)
    for note, key in FADE_TONES:
        _ref, _sr_ref, hz = _tone(takes, f"os_fade_{key}_ref", note)
        name = f"os_fade_{key}"
        came, left_at, highest = _moments(takes, name)
        label = f"{hz:.0f} Hz"
        readings.append(_over_the_knee(label, highest))
        if not math.isfinite(came):
            continue
        mono, sr = takes.mono(name)
        envelope = tone_envelope(mono, sr, hz)
        late = stage_delay_samples(hz, ENGINE_RATE)
        squeezed = 10.0 ** (stage_tone(FADE_HIGH, hz, ENGINE_RATE)["curve_db"] / 20.0)
        for at_s, entering, what in ((came, True, "comes in"), (left_at, False, "goes out")):
            # The stage comes in within the 32 samples before the first
            # sample over the knee leaves, and goes out within 50 ms; the
            # window is wide for a stage that takes longer.
            window = envelope[max(0, int((at_s - 0.005) * sr)):int((at_s + (0.035 if entering else 0.070)) * sr)]
            depth, _at = deepest_dip_db(window)
            model = blend_dip_db(hz, ENGINE_RATE, entering, wet_against_dry=squeezed if entering else 1.0)
            # Half a dB within a few milliseconds is at the edge of what is
            # heard as a flutter on a held tone; a tenth is what the curve's
            # own squeeze and the envelope's ripple account for.
            readings.append(at_most(f"{label}: deepest dip of the tone while the stage {what}", depth,
                                    nine=0.5, ten=0.1, unit="dB",
                                    where=f"{WHERE} (process: y = direct + through * (limited - direct))",
                                    hint=f"the stage is {late:.2f} samples late at this pitch and has to be blended "
                                         f"with a signal as late (the line: LATENCY, STAGE_SAMPLES); against one "
                                         f"that is not, the blend notches at {notch:.0f} Hz and dips {model:.1f} dB "
                                         f"here over a fade of 2 ms"))
    return readings


def play_step(rig: Rig) -> None:
    _in_and_out(rig, STEP_NOTE, "os_step_ref", "os_step", STEP_HIGH)


def judge_step(takes: Takes) -> list[Reading]:
    came, left_at, highest = _moments(takes, "os_step")
    label = f"{note_hz(STEP_NOTE):.0f} Hz"
    readings = [_over_the_knee(label, highest)]
    mono, sr = takes.mono("os_step")
    found = swept_without_step(mono, sr)
    # Each bend against the tone's level at that sample (its envelope), in
    # windows of 4 ms, against the middle of all of them: a sine reads 1, a
    # step of a hundredth of the tone (-40 dB) reads 12 at this pitch. 1.15
    # is what the curve's squeeze over the knee and the fade's own bends
    # take; the loop's noise bends as well.
    readings.append(at_most(f"{label}: sharpest bend against the tone's own, while the stage comes in and goes out",
                            found["worst"], nine=takes.limit(1.5, 2.0), ten=takes.limit(1.15, 1.4), unit="x",
                            where=f"{WHERE} (settle: the filters on what the stage kept; process: the ramp; rest)",
                            hint=f"the sharpest at {found['at_s']:.3f} s; the stage came in at {came:.3f} s and "
                                 f"began to leave at {left_at:.3f} s"))
    return readings


CHECKS = [
    Check("1-Curve", "hard", play_curve, judge_curve,
          tuple(f"os_curve_{key}_ref" for _n, key in CURVE_TONES)
          + tuple(_curve_name(key, i) for _n, key in CURVE_TONES for i in range(len(CURVE_DRIVES))),
          about="220 and 988 Hz from just over the knee to 18 dB over full scale: level against the curve, peak at 0.985"),
    Check("2-UnderKnee", "hard", play_under, judge_under,
          tuple(name for _n, key, _w in UNDER for name in (f"os_under_{key}_ref", f"os_under_{key}")),
          about="under the knee level and partials are what went in"),
    Check("3-Harmonics", "quality", play_harmonics, judge_harmonics,
          tuple(f"os_harm_{key}_ref" for _n, key in HARMONIC_TONES)
          + tuple(_harmonic_name(key, db) for _n, key in HARMONIC_TONES for db in HARMONIC_DRIVES_DB),
          about="THD and partials against the curve at +1 to +12 dBFS, and no line on no partial"),
    Check("4-TruePeak", "quality", play_true_peak, judge_true_peak,
          tuple(name for key, _n, _w in TRUE_PEAK for name in (f"os_tp_{key}_ref", f"os_tp_{key}")),
          about="the peak between the samples of a sine at 12.5 kHz, a saw and a square 6 dB over"),
    Check("5-Release", "quality", play_release, judge_release, ("os_release_ref", "os_release"),
          about="after a peak the gain is held 20 ms and comes back as the code's release and rise say"),
    Check("6-FadeComb", "quality", play_fade, judge_fade,
          tuple(name for _n, key in FADE_TONES for name in (f"os_fade_{key}_ref", f"os_fade_{key}")),
          about="a tone keeps its level while the stage fades in and out"),
    Check("7-InOutStep", "quality", play_step, judge_step, ("os_step_ref", "os_step"),
          about="the stage comes in and goes out under a held tone without a step"),
]


def get_result_recording_map() -> dict[str, list[str]]:
    return recording_map(CHECKS)


def run_output_stage_suite(adapter: TransportAdapter, calibration: dict, test_filter: set[str] | None = None) -> list[dict]:
    """Run the checks of the output stage (all, or those named in `test_filter`)."""
    return run_checks(adapter, calibration, CHECKS, test_filter=test_filter, prepare=prepare)
