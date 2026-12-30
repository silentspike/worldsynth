"""Perceptual target profiles against a recording (#535).

data/target_profiles.yaml holds constraints per kind of sound (lead_fat,
pad_lush, bass_massive, pluck_clean); nothing read them, and every result's
`profile_match_pct` was None. Here a recording's raw metrics are taken with
the perceptual analyzers and the constraints counted: the share met is the
match. Heuristic, as the file says: informational, it gates nothing.
"""
from __future__ import annotations

import re

import numpy as np

from .fixtures import load_target_profiles

_CONSTRAINT = re.compile(r"^\s*(>=|<=|>|<|==)\s*(-?\d+(?:\.\d+)?)\s*$")
# Against a model's value for the same notes (a profile with `_model`):
# "model ± 1.0" within 1 dB of it, ">= model - 1.0" no more than 1 dB under it.
_MODEL_WITHIN = re.compile(r"^\s*model\s*±\s*(\d+(?:\.\d+)?)\s*$")
_MODEL_BOUND = re.compile(r"^\s*(>=|<=)\s*model\s*([-+])\s*(\d+(?:\.\d+)?)\s*$")

# The vowels in the order the formant filter goes through them with its morph
# (src/dsp/formant_filter.zig: A at 0, E 0.25, I 0.5, O 0.75, U 1).
VOWEL_ORDER = "aeiou"
# Where the formants are looked for among the harmonics of a note: F1 of the
# five vowels lies from 270 to 730 Hz, F2 from 840 to 2290 (Peterson & Barney).
F1_BAND_HZ = (200.0, 950.0)
F2_TOP_HZ = 2500.0


def midi_hz(note: int) -> float:
    return 440.0 * 2.0 ** ((note - 69) / 12.0)


def _level_db(freqs: np.ndarray, mag: np.ndarray, hz: float) -> float:
    """The strongest bin within a quarter tone of `hz`, in dB."""
    lo, hi = hz * 2 ** (-1 / 24), hz * 2 ** (1 / 24)
    band = (freqs >= lo) & (freqs <= hi)
    if not np.any(band):
        return -200.0
    return float(20 * np.log10(np.max(mag[band]) + 1e-30))


# The attack of a sound: the first 50 ms from the onset of its first note;
# its sustain from 100 ms on to the end of that note (analyzers/perceptual/punch.py).
ATTACK_S = 0.05
SUSTAIN_FROM_S = 0.1
# A note's spectrum leaves out its first 30 ms (the attack) and its last 10.
NOTE_SKIP_S, NOTE_TAIL_S = 0.03, 0.01
# Shorter than this, a note's partials are not told apart.
NOTE_MIN_S = 0.08


def _spectrum(segment: np.ndarray, sr: int) -> tuple[np.ndarray, np.ndarray]:
    """Flattop amplitudes on a grid of 1 Hz at least (zero-padded): a
    partial of a short note still falls within a quarter tone's bins."""
    from scipy.signal.windows import flattop
    win = flattop(len(segment))
    n = max(len(segment), sr)
    mag = np.abs(np.fft.rfft(segment * win, n=n)) * 2.0 / np.sum(win)
    return np.fft.rfftfreq(n, 1.0 / sr), mag


def _partials_rel(segment: np.ndarray, sr: int, f0: float) -> tuple[float, float, float]:
    """The fundamental against the strongest partial, harmonics 2 and 3 against the fundamental (dB)."""
    freqs, mag = _spectrum(segment, sr)
    strongest = float(20 * np.log10(np.max(mag[freqs >= 20.0]) + 1e-30))
    fund = _level_db(freqs, mag, f0)
    return fund - strongest, _level_db(freqs, mag, 2 * f0) - fund, _level_db(freqs, mag, 3 * f0) - fund


def vowel_formants(morph: float, cutoff_hz: float) -> tuple[float, float]:
    """F1 and F2 of the vowel at `morph`, as the formant filter is told to
    place them: between two neighbouring vowels geometrically, and moved by
    the cube root of cutoff / 1000 Hz."""
    from ..stimuli.speech import VOWEL_FORMANTS
    at = float(np.clip(morph, 0.0, 1.0)) * (len(VOWEL_ORDER) - 1)
    k = min(int(at), len(VOWEL_ORDER) - 2)
    below, above = VOWEL_FORMANTS[VOWEL_ORDER[k]], VOWEL_FORMANTS[VOWEL_ORDER[k + 1]]
    place = (cutoff_hz / 1000.0) ** (1.0 / 3.0)
    return tuple(below[i] ** (1.0 - (at - k)) * above[i] ** (at - k) * place for i in (0, 1))


def saw_through_svf(f0: float, cutoff_hz: float, resonance: float, sr: int) -> tuple[float, float]:
    """Harmonics 2 and 3 of a saw against its fundamental (dB) behind the
    engine's SVF low-pass: 1/n of a saw, times the filter's own response
    (src/dsp/filter.zig: two poles, damping 2 - 2 r, the cutoff prewarped)."""
    damping = 2.0 - 2.0 * resonance

    def level(n: int) -> float:
        x = np.tan(np.pi * n * f0 / sr) / np.tan(np.pi * cutoff_hz / sr)
        return float(-20 * np.log10(n) - 10 * np.log10((1 - x * x) ** 2 + (damping * x) ** 2))
    return level(2) - level(1), level(3) - level(1)


def _formants(segment: np.ndarray, sr: int, f0: float) -> tuple[float, float]:
    """F1 and F2 of a voiced note, read off its harmonics: F1 by the rule of
    every suite (core/formants.py), F2 the strongest harmonic above it. A
    formant between two harmonics is found at one of them."""
    from .formants import lowest_prominent_peak
    freqs, mag = _spectrum(segment, sr)
    at = [n * f0 for n in range(1, int(F2_TOP_HZ / f0) + 1)]
    if not any(F1_BAND_HZ[0] <= hz <= F1_BAND_HZ[1] for hz in at):
        return float("nan"), float("nan")
    levels = [_level_db(freqs, mag, hz) for hz in at]
    # Under its fundamental a note has nothing: with a point there the
    # fundamental can be the peak (a U on a low note).
    first = lowest_prominent_peak([0.0, *at], [min(levels) - 60.0, *levels], *F1_BAND_HZ)
    above = [(level, hz) for level, hz in zip(levels, at) if hz > first + 0.5 * f0]
    return first, max(above)[1] if above else float("nan")


def notes_of_their_own(notes: list[int]) -> list[int]:
    """Of the notes of a chord those whose fundamental is no harmonic of a
    lower one. A C over a C lies on its second harmonic: left out, the lower
    one fills its place, and no level at that frequency says it is missing."""
    def is_harmonic(note: int, low: int) -> bool:
        ratio = midi_hz(note) / midi_hz(low)
        return round(ratio) >= 2 and abs(np.log2(ratio / round(ratio))) < 1 / 24
    return [n for n in sorted(set(notes)) if not any(is_harmonic(n, low) for low in notes if low < n)]


def _weakest_note_db(mono: np.ndarray, sr: int, notes: list[tuple[float, float, int]]) -> float:
    """Of the notes that begin together, the weakest fundamental against the
    strongest while all of them sound (`notes_of_their_own`)."""
    start = min(s for s, _, _ in notes)
    end = min(e for s, e, _ in notes if s == start)
    own = notes_of_their_own([n for s, _, n in notes if s == start])
    part = mono[int((start + NOTE_SKIP_S) * sr):int((end - NOTE_TAIL_S) * sr)]
    if len(own) < 2 or len(part) < NOTE_MIN_S * sr:
        return float("nan")
    freqs, mag = _spectrum(part, sr)
    levels = [_level_db(freqs, mag, midi_hz(n)) for n in own]
    return min(levels) - max(levels)


def profile_metrics(left: np.ndarray, right: np.ndarray, sr: int, f0_hz: float | None = None,
                    notes: list[tuple[float, float, int]] | None = None) -> dict:
    """The raw metrics the profiles name, from the onset of the sound on.

    `notes` are the notes played, (start, end, MIDI note) in seconds from
    the first one's onset. With them the fundamental and its harmonics are
    measured within each note that sounds alone, as their median: over a
    whole bass line the fundamental of its lowest note, played a quarter of
    the time, lay 25 dB under the strongest partial of all notes together.
    Without them, `f0_hz` over the whole recording. The attack is the
    first note's, its crest factor in dB (metrics_catalog: crest_factor_db).
    Until 2026-11-26 the golden patches gave these the recording from 20 %
    of its length on and the attack was its first 50 ms: no onset at all.
    """
    from ..analyzers.objective.echoes import burst_onset
    from ..analyzers.objective.stereo import measure_stereo_coherence
    from ..analyzers.perceptual.fatness import measure_fatness
    from ..analyzers.perceptual.harshness import measure_harshness
    from ..analyzers.objective.spectrum import rms_db

    left = np.asarray(left, dtype=np.float64)
    right = np.asarray(right, dtype=np.float64)
    mono_all = 0.5 * (left + right)
    onset = burst_onset(mono_all, sr, rel_threshold=1e-3)
    mono = mono_all[onset:]
    fat = measure_fatness(mono, sr)
    metrics = {
        "harmonic_2_db_rel": fat["harmonic_2_db_rel"],
        "harmonic_3_db_rel": fat["harmonic_3_db_rel"],
        "low_mid_density_db": fat["low_mid_density_db"],
        "harsh_ratio_db": measure_harshness(mono, sr)["harsh_ratio_db"],
    }
    first_end = min((e for s, e, _ in notes if s == min(n[0] for n in notes)), default=None) if notes else None
    attack = mono[:int(ATTACK_S * sr)]
    sustain_end = int((first_end if first_end else len(mono) / sr) * sr)
    sustain = mono[int(SUSTAIN_FROM_S * sr):sustain_end]
    peak = float(np.max(np.abs(attack))) if len(attack) else 0.0
    rms = float(np.sqrt(np.mean(attack ** 2))) if len(attack) else 0.0
    metrics["attack_sustain_ratio"] = float(rms_db(attack) - rms_db(sustain)) if len(sustain) else float("nan")
    metrics["crest_factor_db"] = float(20 * np.log10(peak / rms)) if rms > 1e-20 else float("nan")
    metrics["overall_coherence"] = measure_stereo_coherence(left[onset:], right[onset:], sr).get("overall_coherence")
    # 8 to 16 kHz against the whole, and the peak of the louder channel.
    from ..analyzers.perceptual.air import measure_air
    metrics["air_ratio_db"] = measure_air(mono, sr).get("air_ratio_db")
    metrics["peak_dbfs"] = float(20 * np.log10(max(np.max(np.abs(left)), np.max(np.abs(right))) + 1e-30))
    if notes:
        metrics["weakest_note_db"] = _weakest_note_db(mono, sr, notes)

    alone = []
    per_note = []
    formants = []
    for k, (start, end, note) in enumerate(notes or []):
        if any(j != k and s < end and start < e for j, (s, e, _) in enumerate(notes)):
            continue
        a, b = int((start + NOTE_SKIP_S) * sr), int((end - NOTE_TAIL_S) * sr)
        if (b - a) / sr >= NOTE_MIN_S and b <= len(mono):
            alone.append(_partials_rel(mono[a:b], sr, midi_hz(note)))
            per_note.append((note, *alone[-1]))
            formants.append(_formants(mono[a:b], sr, midi_hz(note)))
    # Each note alone: (MIDI note, fundamental, harmonic 2, harmonic 3), for
    # a profile against a model note by note (tb303_acid).
    metrics["per_note_partials"] = per_note
    if alone:
        rel = np.median(np.array(alone), axis=0)
        metrics["fundamental_db_rel"], metrics["harmonic_2_db_rel"], metrics["harmonic_3_db_rel"] = (float(v) for v in rel)
        metrics["notes_measured"] = len(alone)
        # A note without a formant counts: the median of the rest would hide it.
        metrics["formant_1_hz"], metrics["formant_2_hz"] = (float(v) for v in np.median(np.array(formants), axis=0))
    elif f0_hz:
        rel = _partials_rel(mono, sr, f0_hz)
        metrics["fundamental_db_rel"], metrics["harmonic_2_db_rel"], metrics["harmonic_3_db_rel"] = rel
    return metrics


def _holds(value: float, op: str, bound: float) -> bool:
    return {">=": value >= bound, "<=": value <= bound, ">": value > bound, "<": value < bound, "==": value == bound}[op]


def _model_rule(rule: str) -> tuple[str, float] | None:
    """A rule against the model as (op, offset): ("±", t) or (">=", -t)."""
    m = _MODEL_WITHIN.match(rule)
    if m:
        return "±", float(m.group(1))
    m = _MODEL_BOUND.match(rule)
    if m:
        return m.group(1), (1.0 if m.group(2) == "+" else -1.0) * float(m.group(3))
    return None


def match_profile(profile: dict, metrics: dict, expected: dict | None = None) -> dict:
    """Each constraint of `profile` held against `metrics`. `match_pct` is
    the share met of those that could be measured; a metric missing is
    listed, not counted as met. Rules against the model (`model ± t`,
    `>= model - t`) take its value from `expected`; without it they are
    missing."""
    met, failed, missing = [], [], []
    for name, rule in profile.items():
        if name.startswith("_"):
            continue
        rule = str(rule)
        model = _model_rule(rule)
        m = None if model else _CONSTRAINT.match(rule)
        if model is None and m is None:
            raise ValueError(f"profile constraint {name}: {rule!r} is not '<op> <number>' or one against the model")
        value = metrics.get(name)
        if name == "per_note_partials":
            # Every note's three measures within t of the model's for that note.
            table = (expected or {}).get(name)
            if not value or not table or model is None or model[0] != "±":
                missing.append(name)
                continue
            worst, where = 0.0, ""
            for note, *measured in value:
                ref = table.get(int(note))
                if ref is None:
                    continue
                for label, got, want in zip(("fundamental", "h2", "h3"), measured, ref):
                    if abs(got - want) > worst:
                        worst, where = abs(got - want), f"note {int(note)} {label} {got:.2f} (model {want:.2f})"
            (met if worst <= model[1] else failed).append(f"{name}: worst {worst:.2f} dB, {where or 'all equal'} {rule}")
            continue
        if value is None or not np.isfinite(value):
            missing.append(name)
            continue
        if model:
            ref = (expected or {}).get(name)
            if ref is None:
                missing.append(name)
                continue
            op, t = model
            ok = abs(float(value) - ref) <= t if op == "±" else _holds(float(value), op, ref + t)
            (met if ok else failed).append(f"{name} {value:.2f} {rule} (model {ref:.2f})")
            continue
        (met if _holds(float(value), m.group(1), float(m.group(2))) else failed).append(f"{name} {value:.2f} {rule}")
    judged = len(met) + len(failed)
    return {
        "match_pct": None if judged == 0 else round(100.0 * len(met) / judged, 1),
        "met": met,
        "failed": failed,
        "missing": missing,
    }


def match_named(profile_name: str, metrics: dict, expected: dict | None = None) -> dict | None:
    """`match_profile` for a profile of data/target_profiles.yaml; None for no name."""
    if not profile_name:
        return None
    profiles = load_target_profiles()
    if profile_name not in profiles:
        raise KeyError(f"no target profile {profile_name!r} in target_profiles.yaml")
    return match_profile(profiles[profile_name], metrics, expected)
