"""What five tests of the filter suite measure, and whether the catalog's limits hold.

19-Stereo, 22-NoiseFloor, 23-Jitter, 24-DynRange and P7-VoiceChar had limits
that decided nothing: three were passed by a constant, one took "mono" for an
answer, one had two of its limits overwritten. The numbers are in
tests_catalog.yaml alone; what is measured here goes against them.

A value that could not be measured is left out: a condition of the catalog on
a metric that is missing is not met.
"""
from functools import lru_cache
from pathlib import Path

import numpy as np

from ..analyzers.objective import measure_dynamic_range, measure_jitter, rms_db

# Below this a recording that should hold a tone holds none (a voice is at -17 dBFS).
NO_TONE_DB = -80.0
# A take that says something about silence or noise has a note in it above this.
SOUNDING_DB = -40.0
# 22-NoiseFloor: the voice sounds this long at the start of the take, and the
# last second is the silence after it.
SOUNDING_S = 0.5
SILENCE_S = 1.0
# What is reported at most: beyond it is the number format of the recording.
FLOOR_REPORTED_DB = -140.0
JITTER_TONE_HZ = 1000.0
# 24-DynRange plays note 69.
RANGE_TONE_HZ = 440.0


@lru_cache(maxsize=1)
def _definitions() -> dict:
    from ..core.catalog import TestDefinition, _load_yaml
    catalog = _load_yaml(Path(__file__).parent.parent / "data" / "tests_catalog.yaml")
    judged = {"19-Stereo", "22-NoiseFloor", "23-Jitter", "24-DynRange", "P7-VoiceChar"}
    return {t["id"]: TestDefinition.from_yaml(t) for t in catalog["tests"] if t["id"] in judged}


def verdict(test_id: str, metrics: dict) -> tuple[float, bool]:
    """The score of the measured values and whether they pass, both by the catalog."""
    from ..core.test_interpreter import evaluate_test
    result = evaluate_test(_definitions()[test_id], metrics)
    return result.score, result.status.value == "PASS"


def _level(x: np.ndarray) -> float:
    return max(float(rms_db(x)), FLOOR_REPORTED_DB) if len(x) else FLOOR_REPORTED_DB


def louder(left: dict, right: dict, metric: str) -> dict:
    """Of the two channels the one with more of it, or the one that could not be measured."""
    return max((left, right), key=lambda found: found.get(metric, np.inf))


def noise_floor(signal: np.ndarray, sr: int) -> dict:
    """A voice that sounds and then gets nothing to filter: what is left of it.

    Its level, not the median of its spectrum: that is a density (dB per Hz),
    white noise at -50 dBFS reads -94 in it, and a hum reads nothing.
    """
    if len(signal) < (SOUNDING_S + SILENCE_S) * sr:
        return {"detail": "no recording"}
    if not np.all(np.isfinite(signal)):
        return {"detail": "a recording with values that are no numbers"}
    sounding = _level(signal[:int((SOUNDING_S - 0.1) * sr)])
    silence = _level(signal[-int(SILENCE_S * sr):])
    return {"sounding_level_db": sounding, "silence_level_db": silence,
            "detail": f"silence={silence:.1f}dBFS after a note at {sounding:.1f}"}


def dynamic_range(signal: np.ndarray, sr: int) -> dict:
    """The note of the take: the level of the noise beside it, and its peak over that."""
    if len(signal) < sr:
        return {"detail": "a recording of less than a second"}
    if not np.all(np.isfinite(signal)):
        return {"detail": "a recording with values that are no numbers"}
    if rms_db(signal) < SOUNDING_DB:
        return {"detail": "no tone to measure"}
    found = measure_dynamic_range(signal, sr)
    # What is left out lies around the multiples of the loudest line. Were that a rumble at 20 Hz, it would be everything.
    if abs(np.log2(found["tone_hz"] / RANGE_TONE_HZ)) > 1 / 12:
        return {"detail": f"the loudest line is at {found['tone_hz']:.0f} Hz, not the note at {RANGE_TONE_HZ:.0f}"}
    noise = max(found["noise_level_db"], FLOOR_REPORTED_DB)
    return {"noise_beside_tone_db": noise, "dynamic_range_db": found["peak_db"] - noise,
            "detail": f"noise={noise:.1f}dBFS DR={found['peak_db'] - noise:.1f}dB"}


def jitter(steady: np.ndarray, sr: int) -> dict:
    """The filter's own tone at 1 kHz: how far its period wanders."""
    level = float(rms_db(steady)) if len(steady) > 100 else -200.0
    if level < NO_TONE_DB:
        # The filter is asked to oscillate by itself and does not: what the
        # measure makes of silence is no jitter.
        return {"no_tone": True, "detail": f"no tone to measure: the recording is at {level:.0f} dB (the filter did not oscillate)"}
    found = measure_jitter(steady, sr, JITTER_TONE_HZ)
    if "error" in found:
        # It comes with a jitter of 0, the best there is.
        return {"no_tone": True, "detail": f"not measured: {found['error']}"}
    return {"jitter_us": found["jitter_us"], "detail": f"Jitter={found['jitter_us']:.2f}us"}


def centre(left: np.ndarray, right: np.ndarray) -> dict:
    """One oscillator in the middle: both channels carry the same signal, at the same level."""
    n = min(len(left), len(right))
    if n < 128 or rms_db(left[:n]) < NO_TONE_DB or rms_db(right[:n]) < NO_TONE_DB:
        return {"detail": "no tone in both channels"}
    corr = float(np.corrcoef(left[:n], right[:n])[0, 1])
    apart = abs(float(rms_db(left[:n]) - rms_db(right[:n])))
    return {"stereo_centre_correlation": corr, "stereo_centre_apart_db": apart,
            "detail": f"centre corr={corr:.4f} {apart:.2f}dB apart"}


def _at(x: np.ndarray, sr: int, hz: float, width_hz: float) -> float:
    """The level (dB) of what lies within width_hz of hz."""
    power = np.abs(np.fft.rfft(np.asarray(x, dtype=np.float64) * np.hanning(len(x)))) ** 2
    f = np.fft.rfftfreq(len(x), 1 / sr)
    return float(10 * np.log10(np.sum(power[np.abs(f - hz) <= width_hz]) + 1e-30))


# 19-Stereo plays notes 60 and 72 with oscillator 1 on the left and oscillator
# 2 on the right, 7 cents above it. At the tenth partial of the lower note
# (the fifth of the upper) they are 10.6 Hz apart.
SIDES_HZ = (10 * 261.6256, 10 * 261.6256 * 2 ** (7 / 1200))
# Their pan knobs stand at 0.8 to each side. At equal power that is 9 degrees
# from the side, where one channel is 16.0 dB over the other.
PAN = 0.8
PAN_LAW_DB = float(20 * np.log10(np.tan((1 + PAN) * np.pi / 4)))


def sides(left: np.ndarray, right: np.ndarray, sr: int) -> dict:
    """How far each oscillator is from where its pan knob puts it: the further of the two, in dB between the channels."""
    n = min(len(left), len(right))
    if n < sr // 2:
        return {"detail": "no recording"}
    own = (_at(left[:n], sr, SIDES_HZ[0], 3.5) - _at(right[:n], sr, SIDES_HZ[0], 3.5),
           _at(right[:n], sr, SIDES_HZ[1], 3.5) - _at(left[:n], sr, SIDES_HZ[1], 3.5))
    return {"stereo_pan_off_db": max(abs(db - PAN_LAW_DB) for db in own),
            "detail": f"own side {own[0]:+.1f} and {own[1]:+.1f}dB (the knobs ask for {PAN_LAW_DB:.1f})"}


# P7-VoiceChar: a thirteenth chord, C E G B D F A. No note lies on a partial of
# another: the nearest is 14 Hz away. The chord that stood here (C E G C E G C)
# had four notes on the octaves of the others, and one lost there left no trace.
CHORD_NOTES = (48, 52, 55, 59, 62, 65, 69)


def notes_missing(signal: np.ndarray, sr: int) -> int:
    """How many notes of the chord are less than half as loud as its loudest, at their fundamentals."""
    levels = [_at(signal, sr, 440.0 * 2 ** ((note - 69) / 12), 3.0) for note in CHORD_NOTES]
    return sum(level < max(levels) - 6.0 for level in levels)


# While the take runs, the filter of each voice opens by the voice's own
# envelope. Of each note one partial is followed, 4.8 to 7 kHz, no other note's
# within 21 Hz of it. Seven notes that stand still wander by 0.03 in their
# centroid, from the beats between them, so that says nothing about movement.
CHORD_PARTIALS = (41, 29, 35, 21, 17, 20, 13)
CHORD_FILTER = {"cutoff": 1500.0, "reso": 0.3}
CHORD_OPENING = {"fenv_amount": 3.0, "fenv_attack": 3.0, "fenv_sustain": 1.0}
# The take begins this long after the keys (filters_v2, rec).
CHORD_HELD_S = 0.8
OPENING_SPAN_S = 0.2


def _voice_filter_db(hz: float, at_s: float, sr: int) -> float:
    """What the filter of a voice of the chord does at `hz`, `at_s` after the key: the SVF low-pass
    (src/dsp/filter.zig, k = 2 - 2 r) at the cutoff its envelope has reached, a charge towards 1.5
    (src/dsp/mod_envelope.zig)."""
    charge = 1.5 * (1.0 - 3.0 ** -min(at_s / CHORD_OPENING["fenv_attack"], 1.0))
    cutoff = CHORD_FILTER["cutoff"] * 2.0 ** (CHORD_OPENING["fenv_amount"] * charge)
    w = np.tan(np.pi * hz / sr) / np.tan(np.pi * cutoff / sr)
    k = 2.0 - 2.0 * CHORD_FILTER["reso"]
    return float(-10.0 * np.log10((1.0 - w * w) ** 2 + (k * w) ** 2))


def voices_open(signal: np.ndarray, sr: int) -> dict:
    """How far the filter of each voice is from opening as its envelope asks: the worst of the seven notes, in dB."""
    span, seconds = int(OPENING_SPAN_S * sr), len(signal) / sr
    if seconds < 4 * OPENING_SPAN_S:
        return {}
    first, last = CHORD_HELD_S + OPENING_SPAN_S / 2, CHORD_HELD_S + seconds - OPENING_SPAN_S / 2
    off = []
    for note, partial in zip(CHORD_NOTES, CHORD_PARTIALS):
        hz = partial * 440.0 * 2 ** ((note - 69) / 12)
        opened = _at(signal[-span:], sr, hz, 10.0) - _at(signal[:span], sr, hz, 10.0)
        off.append(opened - (_voice_filter_db(hz, last, sr) - _voice_filter_db(hz, first, sr)))
    return {"voice_opening_off_db": max(abs(db) for db in off),
            "detail": "opening off by " + " ".join(f"{db:+.1f}" for db in off) + "dB"}


def voice_character(signal: np.ndarray, sr: int) -> dict:
    """P7-VoiceChar: a wide sound, no noise, not wandering from one sound to another, loud enough, all seven notes
    there, and each with a filter that opens."""
    from ..analyzers.objective import held_course, held_flatness
    steady = signal[int(len(signal) * 0.3):]
    course, opening = held_course(steady, sr), voices_open(signal, sr)
    found = {"spectral_bandwidth_hz": course["bandwidth_hz"], "centroid_cv": course["centroid_cv"],
             "spectral_flatness": held_flatness(steady, -80.0), "rms_db": float(rms_db(steady)),
             "chord_notes_missing": notes_missing(steady, sr)} | opening
    return found | {"detail": f"bw={found['spectral_bandwidth_hz']:.0f}Hz cv={found['centroid_cv']:.4f} "
                              f"flat={found['spectral_flatness']:.3f} rms={found['rms_db']:.1f}dB "
                              f"notes missing={found['chord_notes_missing']} {opening.get('detail', 'too short')}"}


def worst(found: dict[str, dict], metric: str, pick) -> dict:
    """The worst recording of a group decides; one without the value leaves the group without it."""
    values = [f.get(metric) for f in found.values()]
    if not values or any(v is None for v in values):
        return {}
    return {metric: pick(values)}


def group_detail(found: dict[str, dict]) -> str:
    return ", ".join(f"{name}: {f['detail']}" for name, f in found.items())
