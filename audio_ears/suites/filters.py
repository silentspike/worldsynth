"""The taste gate: three golden patches with a phrase each, against their baselines. The filter suite is filters_v2."""
import time
import numpy as np
from ..core import take_events
from ..core.capture import WAV_DIR, get_run_id, load_capture
from ..core.transport import TransportAdapter
from ..analyzers.objective import band_levels_db, power_centroid_hz


# ══════════════════════════════════════════════════════════════════════
# TASTE GATE — Golden Patches + Musical Phrases
# ══════════════════════════════════════════════════════════════════════
# For releases/milestones. Tests the synth with real musical content
# instead of test signals. Records A/B comparisons between filter types,
# compares them with the baselines (JSON) for regression detection.

# 3 Golden Patches: Bass, Lead, Pad — each with a short MIDI phrase.
GOLDEN_PATCHES = {
    "bass": {
        "name": "Reese Bass",
        "params": {
            "osc_engine": 1,        # Saw
            "osc_level": 1.0,
            "filter_type": 1,       # Ladder
            "filter_cutoff": 400,
            "filter_resonance": 0.6,
            "filter_drive": 0.0,
            "env_attack": 0.005,
            "env_decay": 0.3,
            "env_sustain": 0.7,
            "env_release": 0.2,
        },
        # Arpeggio: C2-G2-C3, 200ms per note
        "phrase": [(36, 200), (43, 200), (48, 200), (36, 200), (43, 200), (48, 400)],
    },
    "lead": {
        "name": "Acid Lead",
        "params": {
            "osc_engine": 1,        # Saw
            "osc_level": 1.0,
            "filter_type": 5,       # Diode (303-style)
            "filter_cutoff": 1500,
            # Close below self-oscillation: since #529 the diode rings from
            # 0.95 on (it rang from 0.22, and 0.8 was far into it).
            "filter_resonance": 0.93,
            "filter_drive": 0.0,
            "env_attack": 0.001,
            "env_decay": 0.15,
            "env_sustain": 0.3,
            "env_release": 0.1,
        },
        # Melody: C4-D4-Eb4-G4 (minor), short staccato
        "phrase": [(60, 150), (62, 150), (63, 150), (67, 300), (63, 150), (60, 300)],
    },
    "pad": {
        "name": "Warm Pad",
        "params": {
            "osc_engine": 1,        # Saw
            "osc_level": 0.8,
            "filter_type": 7,       # SallenKey (warm)
            "filter_cutoff": 3000,
            "filter_resonance": 0.2,
            "filter_drive": 0.0,
            "env_attack": 0.5,
            "env_decay": 0.5,
            "env_sustain": 0.8,
            "env_release": 1.0,
        },
        # Chord: C4-E4-G4 held for 2s
        "phrase": [(60, 2000), (64, 2000), (67, 2000)],
    },
}


# A recording below this is not a sound: nothing was recorded (a capture
# that failed gives zeros). Far below anything a voice makes.
NOT_A_SOUND_DB = -80.0


# What a sound may move against its baseline and still be the same sound
# (#538, A10). It used to be 3 dB and 500 Hz of centroid: a bass with its
# centroid at 146 Hz could quadruple it. The level is near its just
# noticeable difference (about 1 dB), the centroid is counted in cents so a
# bass and a lead are held alike, and the shape is the largest move of a
# third-octave band within 40 dB of the strongest, which a centroid misses
# when one band rises and another falls.
LEVEL_TOLERANCE_DB = 1.0
CENTROID_TOLERANCE_CENTS = 50.0
SHAPE_TOLERANCE_DB = 2.0
SHAPE_RANGE_DB = 40.0
# From the note to the first sound. Takes of one engine agree to the sample; a
# sound one block of 128 samples late (2.7 ms at 48 kHz) is no longer the same.
ONSET_TOLERANCE_MS = 2.0
# From the first to the last sound of a take. Two onsets up to about 30 ms apart
# melt into one for the ear. Takes of one engine agree to the sample; every note
# 30 % shorter moves it by 358 to 569 ms.
LENGTH_TOLERANCE_MS = 30.0
TIME_TOLERANCES_MS = {"onset_ms": ONSET_TOLERANCE_MS, "length_ms": LENGTH_TOLERANCE_MS}


def baseline_drift(fingerprint: dict, baseline: dict) -> dict:
    """Level (dB), centroid (cents), shape (dB, None without band levels) and, where the
    fingerprint has them, the times of TIME_TOLERANCES_MS (ms, None where one of the two is not known) apart,
    and each of its `notes` from the same one of the baseline (None where that has not as many)."""
    import math

    level = abs(float(fingerprint["rms"]) - float(baseline["rms"]))
    now, then = float(fingerprint.get("centroid", 0.0)), float(baseline.get("centroid", 0.0))
    cents = abs(1200.0 * math.log2(now / then)) if now > 0 and then > 0 else float("inf")
    shape = None
    bands_now, bands_then = fingerprint.get("bands_db"), baseline.get("bands_db")
    if bands_now and bands_then and len(bands_now) == len(bands_then):
        strongest = max(bands_then)
        moves = [abs(a - b) for a, b in zip(bands_now, bands_then) if b >= strongest - SHAPE_RANGE_DB]
        shape = max(moves) if moves else 0.0
    drift = {"level_db": level, "centroid_cents": cents, "shape_db": shape}
    for name in TIME_TOLERANCES_MS.keys() & fingerprint.keys():
        came, comes = baseline.get(name), fingerprint[name]
        drift[name] = abs(comes - came) if came is not None and comes is not None else None
    if "notes" in fingerprint:
        same = baseline.get("notes") or []
        drift["notes"] = ([_note_drift(a, b) for a, b in zip(fingerprint["notes"], same)]
                          if len(same) == len(fingerprint["notes"]) else None)
    return drift


def _note_drift(note: dict, same: dict) -> dict:
    """A note from the same one of the baseline. One that is silent has no spectrum to compare: `gone` or `extra`
    where the other sounds, and no numbers."""
    silent, was_silent = note["rms"] < NOT_A_SOUND_DB, same["rms"] < NOT_A_SOUND_DB
    if silent != was_silent:
        return {"gone": silent, "extra": was_silent}
    if silent:
        return {"level_db": 0.0, "centroid_cents": 0.0, "shape_db": 0.0}
    return baseline_drift(note, same)


def _within(d: dict, share: float) -> bool:
    """Whether a drift, that of its notes too, is within `share` of every tolerance."""
    return ("gone" not in d and d["level_db"] <= LEVEL_TOLERANCE_DB * share and d["centroid_cents"] <= CENTROID_TOLERANCE_CENTS * share
            and d["shape_db"] <= SHAPE_TOLERANCE_DB * share
            and all(d[name] <= limit * share for name, limit in TIME_TOLERANCES_MS.items() if name in d)
            and all(_within(note, share) for note in d.get("notes", ())))


def judge_against_baseline(fingerprint: dict, baseline_path, issues: list[str] = ()) -> dict:
    """What a recorded sound is against its baseline: {"passed", "score", "note"}.

    Passes within LEVEL_TOLERANCE_DB, CENTROID_TOLERANCE_CENTS and
    SHAPE_TOLERANCE_DB, and the TIME_TOLERANCES_MS where the fingerprint has
    those times; so does each of its `notes`, where it has them: 10 within half
    of each, 9 within them, 5 beyond.

    Where there is nothing to compare with (no baseline, one of silence, one
    the registry did not approve, one without band levels) the verdict is `not_checked`, and nothing is
    written: only a run with `--new-baselines` writes one (core/baselines.py).
    It never keeps what is no sound: a failed capture stored as a baseline
    (RMS -200 dB) made every later run a drift of 170 dB. Nor what is not a
    number, nor a recording with `issues` (audio_health_check; the caller of
    a held note names them, in a phrase a rest reads as a dropout).
    """
    import json
    import math

    from ..core import baselines

    values = [v for v in fingerprint.values() if isinstance(v, (int, float))] + list(fingerprint.get("bands_db") or [])
    if not all(math.isfinite(v) for v in values):
        return {"passed": False, "score": 0,
                "note": "the recording is not finite (NaN or Inf): no verdict, no baseline stored"}
    if fingerprint["rms"] < NOT_A_SOUND_DB:
        return {"passed": False, "score": 0,
                "note": f"nothing was recorded (RMS {fingerprint['rms']:.1f} dB): no verdict, no baseline stored"}
    if baselines.recording() and issues:
        return {"passed": False, "score": 0, "note": f"no baseline stored of a sick recording: {', '.join(issues)}"}
    if fingerprint.get("onset_ms", 0.0) is None:
        return baselines.not_checked("when its first note was struck is not known: "
                                     "the engine wrote no notes beside the take, or lost some")
    if baselines.recording():
        baselines.store(baseline_path, fingerprint)
        return baselines.not_checked(f"recorded as the new baseline {baseline_path}")
    if not baseline_path.exists():
        return baselines.not_checked(baselines.NO_BASELINE)
    baseline = json.loads(baseline_path.read_text())
    if baseline.get("rms", -200.0) < NOT_A_SOUND_DB:
        return baselines.not_checked(f"the baseline {baseline_path} is silence (RMS {baseline.get('rms')} dB)")
    if why := baselines.unapproved(baseline_path):
        return baselines.not_checked(why)
    d = baseline_drift(fingerprint, baseline)
    moved = (f"level {d['level_db']:.2f} dB, centroid {d['centroid_cents']:.0f} cents, shape "
             + (f"{d['shape_db']:.2f} dB" if d["shape_db"] is not None else "not in the baseline"))
    if d["shape_db"] is None:
        return baselines.not_checked(f"the baseline {baseline_path} has no band levels ({moved})", drift=d)
    for name in TIME_TOLERANCES_MS:
        if d.get(name, 0.0) is None:
            return baselines.not_checked(f"the baseline {baseline_path} has no {name.removesuffix('_ms')} ({moved})", drift=d)
    if d.get("notes", ()) is None:
        return baselines.not_checked(f"the baseline {baseline_path} has not the notes of this phrase ({moved})", drift=d)
    moved += "".join(f", {name.removesuffix('_ms')} {d[name]:.2f} ms" for name in TIME_TOLERANCES_MS if name in d)
    for i, note in enumerate(d.get("notes", ()), 1):
        if "gone" in note:
            moved += f"; note {i} is missing" if note["gone"] else f"; note {i} sounds, in the baseline it is silent"
    if heard := [note for note in d.get("notes", ()) if "gone" not in note]:
        moved += (f"; of its notes the furthest off: level {max(n['level_db'] for n in heard):.2f} dB, centroid "
                  f"{max(n['centroid_cents'] for n in heard):.0f} cents, shape {max(n['shape_db'] for n in heard):.2f} dB")
    ok, close = _within(d, 1.0), _within(d, 0.5)
    score = 10 if close else 9 if ok else 5
    of = f" of {baseline['engine_commit']}, {baseline.get('recorded')}" if baseline.get("engine_commit") else ""
    return {"passed": ok, "score": score, "drift": d,
            "note": f"vs baseline{of}: {moved} {'PASS' if ok else 'DRIFT'}"}


def get_result_recording_map() -> dict[str, list[str]]:
    """The takes of each taste test (the internal and the one through the UI), for the judgement of
    their UR22 copies (gate D, #538: the taste gate was left out of it as 'digital-only')."""
    return {f"T-{patch['name']}": [f"taste_{patch_id}_int", f"taste_{patch_id}"]
            for patch_id, patch in GOLDEN_PATCHES.items()}


TASTE_TAIL_S = 1.0  # recorded and judged after the last note of a phrase


def taste_pattern(patch_id: str) -> dict:
    """The phrase of a taste patch as golden_runner plays it: every note at its time on the engine's clock.

    Python slept between the notes, and what the machine did meanwhile was in the take: the chord of the pad
    was held for 2.9 s in one and 3.2 s in the next, 0.8 dB apart where the baseline allows 1 dB.
    """
    from .golden_runner import BEAT_S
    notes, at_s = [], 0.0
    for note, dur_ms in GOLDEN_PATCHES[patch_id]["phrase"]:
        notes.append({"bar": 1, "beat": 1.0 + at_s / BEAT_S, "note": note, "velocity": 100, "length_beats": dur_ms / 1000.0 / BEAT_S})
        if patch_id != "pad":  # the pad's is a chord
            at_s += dur_ms / 1000.0 + 0.020
    end_s = max((n["beat"] - 1.0 + n["length_beats"]) * BEAT_S for n in notes)
    return {"bars": (end_s + TASTE_TAIL_S) / (4 * BEAT_S), "notes": notes, "heard_s": end_s + TASTE_TAIL_S}


def _sounding(signal: np.ndarray) -> np.ndarray:
    """The samples of a take within 60 dB of its peak; none in silence."""
    size = np.abs(signal)
    return np.flatnonzero(size > 1e-3 * np.max(size, initial=0.0))


def first_sound(signal: np.ndarray) -> int | None:
    """The first sample of a take within 60 dB of its peak; None in silence."""
    loud = _sounding(signal)
    return int(loud[0]) if len(loud) else None


def length_ms(signal: np.ndarray, sr: int) -> float:
    """From the first to the last sound of a take. Notes held too short, or a release cut off, hardly move the
    level and the bands of a whole phrase: this moves."""
    loud = _sounding(signal)
    return round(1000.0 * (int(loud[-1]) - int(loud[0])) / sr, 2) if len(loud) else 0.0


def spectral_print(signal: np.ndarray, sr: int) -> dict:
    """What a baseline holds of a sound: its level, its centroid weighted by power (a mean of frame centroids counts
    the quiet frames between the notes of a phrase like the notes, #538, A10) and its third-octave bands."""
    size = min(8192, len(signal))
    return {"rms": round(float(20 * np.log10(np.sqrt(np.mean(np.asarray(signal, dtype=np.float64) ** 2)) + 1e-30)), 2),
            "centroid": round(power_centroid_hz(signal, sr, nperseg=size), 1),
            "bands_db": [round(b, 2) for b in band_levels_db(signal, sr, nperseg=size)]}


def note_prints(signal: np.ndarray, sr: int, pattern: dict) -> list[dict]:
    """The print of each note of a phrase, from its place to the next one's (the last with what dies away after it).

    The print of the whole phrase does not know the order of its notes: two of them swapped passed every time, and
    one left out five times in eight.
    """
    from .golden_runner import note_spans
    if first_sound(signal) is None:
        return []  # silence: judge_against_baseline says so
    begins = sorted({round(start * sr) for start, _end, _note in note_spans(pattern)})
    return [spectral_print(signal[a:b], sr) for a, b in zip(begins, [*begins[1:], len(signal)])]


def onset_ms(signal: np.ndarray, sr: int, events: dict | None) -> float | None:
    """From the engine's first note of a take (core/take_events.py) to the first sound.

    What is judged from the first sound on does not see a sound that comes late: this does. None where the engine
    wrote no notes beside the recording, or lost some of them.
    """
    begins = first_sound(signal)
    struck = [e["frame"] for e in (events or {}).get("events", []) if e["kind"] == "note_on"]
    if begins is None or not struck or events.get("dropped"):
        return None
    return round(1000.0 * (begins / sr - min(struck) / float(events["sample_rate"])), 2)


def from_the_first_sound(signal: np.ndarray, sr: int, seconds: float) -> np.ndarray:
    """So many seconds of a take from its first sound on.

    How long a take waits for its first note is another time in every run. With the wait in it the frames of the
    spectrum lay elsewhere in the notes, and a band moved by up to 1.7 dB between takes that are the same bit for
    bit from the first note on.
    """
    begins = first_sound(signal)
    if begins is None:
        return signal  # silence: judge_against_baseline says so
    end = begins + int(sr * seconds)
    if end > len(signal):
        raise RuntimeError(f"the take ends {(end - len(signal)) / sr:.2f} s before its phrase has died away")
    return signal[begins:end]


def run_taste_gate(adapter: TransportAdapter, calibration: dict) -> list[dict]:
    """Taste Gate: Golden Patches with musical phrases.

    Records each patch, measures its spectral fingerprint and compares it
    with the baseline; without one the patch is `not checked`.
    """
    import librosa
    from pathlib import Path
    from . import golden_runner

    results = []
    baseline_dir = Path("quality_results/baselines")

    for patch_id, patch in GOLDEN_PATCHES.items():
        print(f"\n  [Taste] {patch['name']}...")

        # Setup patch params, from the engine's defaults: a patch names a
        # few parameters, and the rest stood where the suite before had left
        # them (in the chain of 2026-11-26 after filters and filter_core the
        # Warm Pad came out ten times as flat as its baseline, which was
        # taken from a fresh engine).
        adapter.silence()
        adapter.reset()
        time.sleep(0.1)
        for param_name, val in patch["params"].items():
            adapter.set_param(param_name, val)
        adapter.fx_bypass()
        time.sleep(0.2)

        # Play the phrase and record it.
        def take(rec_name):
            pattern = taste_pattern(patch_id)
            golden_runner._play_midi_pattern(adapter, pattern, rec_name)
            left, right, sr_r = load_capture(WAV_DIR / f"{rec_name}.f32raw")
            mono = ((left + right) * 0.5).astype(np.float32)
            times = {"onset_ms": onset_ms(mono, sr_r, take_events.fetch(get_run_id(rec_name), WAV_DIR, rec_name)),
                     "length_ms": length_ms(mono, sr_r)}
            return from_the_first_sound(mono, sr_r, pattern["heard_s"]), sr_r, times, pattern

        # Tier 1: the patch is set (through the window, on the UI path), the notes go straight to the engine
        before = adapter.internal_mode
        adapter.internal_mode = True
        take(f"taste_{patch_id}_int")

        # Tier 2: the notes by the way of this pass
        adapter.internal_mode = before
        sig_ui, s, times, pattern = take(f"taste_{patch_id}")

        # Analyze
        flatness = float(np.mean(librosa.feature.spectral_flatness(
            y=sig_ui.astype(np.float32))[0]))
        fingerprint = {**spectral_print(sig_ui, s), "flatness": round(flatness, 6), **times,
                       "notes": note_prints(sig_ui, s, pattern)}
        rms, centroid = fingerprint["rms"], fingerprint["centroid"]

        # Compare against baseline
        verdict = judge_against_baseline(fingerprint, baseline_dir / f"{patch_id}.json")
        ok, score = verdict["passed"], verdict["score"]
        print(f"    RMS={rms:.1f}dB centroid={centroid:.0f}Hz flat={flatness:.4f}")
        print(f"    {verdict['note']}")

        results.append({
            "name": f"T-{patch['name']}", "objective_score": score, "passed": ok,
            "gate": "taste", "weight": 0, "not_checked": verdict.get("not_checked"),
            "detail": f"RMS={rms:.1f} cent={centroid:.0f} flat={flatness:.4f}; {verdict['note']}",
        })

    # Taste Gate summary
    from ..core.baselines import tally
    compared = [r for r in results if not r["not_checked"]]
    state = ("NOT CHECKED" if len(compared) < len(results) and all(r["passed"] for r in compared)
             else "PASS" if all(r["passed"] for r in compared) else "DRIFT")
    print(f"\n  TASTE GATE: {state} ({tally(results)})")
    for r in results:
        sym = "✓" if r["passed"] else "?" if r["not_checked"] else "△"
        print(f"    {sym} {r['name']:20s} {r['objective_score']:.1f}/10  {r.get('detail','')}")

    return results
