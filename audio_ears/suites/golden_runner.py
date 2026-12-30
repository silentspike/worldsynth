"""Golden Patch Runner — renders 10 patches × 3 variants, scores against baselines.

Usage:
    python3 -m audio_ears --suite taste   (runs golden patches via __main__.py)
"""
import json
import time
import numpy as np
from pathlib import Path

from ..core import take_events
from ..core.capture import CAPTURE_READY_DEADLINE_S, get_run_id, record_and_load, SAMPLE_RATE, WAV_DIR
from ..core.patch_engine import load_pack, apply_patch, apply_variant, hard_reset
from ..analyzers.objective import rms_db


BPM = 120  # Default tempo
BEAT_S = 60.0 / BPM  # Seconds per beat

# After its end a recording waits for its marker, and is then copied: three attempts of at most 30 s, 6 s between them.
RECORDING_ENDS_S = CAPTURE_READY_DEADLINE_S + 120.0

RENDER_TAIL_S = 1.0  # judged after the last note of a pattern
RENDER_SPARE_S = 0.5  # recorded beyond that: a slow attack sounds later than its note

_recording = None  # the thread of the recording started last


def _play_midi_pattern(adapter, pattern: dict, record_name: str, warmup_ms: int = 300) -> dict:
    """Play a MIDI pattern and record the output.

    Pattern has: bars, notes[{bar, beat, note, velocity, length_beats}]
    Recording runs in a background thread while notes play in foreground.
    """
    import threading
    global _recording

    notes = pattern.get("notes", [])
    bars = pattern.get("bars", 4)
    total_beats = bars * 4  # 4/4 time
    total_dur_s = total_beats * BEAT_S

    # Sort note events by time
    events = []
    for n in notes:
        start_beat = (n["bar"] - 1) * 4 + (n["beat"] - 1)
        start_s = start_beat * BEAT_S
        end_s = start_s + n["length_beats"] * BEAT_S
        events.append(("on", start_s, n["note"], n.get("velocity", 100)))
        events.append(("off", end_s, n["note"], 0))
    events.sort(key=lambda e: (e[1], 0 if e[0] == "off" else 1))

    warmup_s = warmup_ms / 1000.0
    record_dur = total_dur_s + 0.5

    # Recordings go one after the other: behind one that has not ended this
    # one would begin somewhere in its notes, and nothing would say so.
    if _recording is not None and _recording.is_alive():
        raise RuntimeError("the recording before this one has not ended")

    # Every value of the take is in the engine before its clock starts. The
    # recording let the window's controls work first, in a thread of its own:
    # seconds in which the clock of the notes ran already, and the pattern
    # was squeezed behind them. What the engine does not take raises here:
    # another sound is no take, and never a baseline.
    for line in adapter.ready():
        print(f"    {record_name}: {line}")

    # Start recording in background thread (record_raw is synchronous/blocking)
    from ..core.capture import record_raw
    failed: list[BaseException] = []

    def _do_record():
        try:
            record_raw(adapter.ws_send, record_name, record_dur)
        except Exception as error:  # raised below: in a thread it is only printed
            failed.append(error)
    rec_thread = _recording = threading.Thread(target=_do_record, daemon=True)
    rec_thread.start()

    try:
        # Small delay to ensure recording is active before notes
        time.sleep(0.3)

        # Play all note events with real-time timing. What falls on one moment
        # goes as one chord: the notes of a chord begin in the same block (one
        # by one, 20 ms apart, a chord of twelve notes spread over 240 ms
        # and sounded different every take).
        t0 = time.time()
        groups: list[tuple[str, float, int, list[int]]] = []
        for typ, t_s, note, vel in events:
            if groups and groups[-1][0] == typ and groups[-1][1] == t_s and groups[-1][2] == vel:
                groups[-1][3].append(note)
            else:
                groups.append((typ, t_s, vel, [note]))
        # The whole take planned ahead from one base: sent in real time, every
        # note after the first landed in another block each take, and two takes
        # of vocal_stab parted at its first note-off, 248 ms in. Through
        # the UI its harness hands the same plan to the engine.
        play_plan = getattr(adapter, "play_plan", None)
        planned = bool(groups) and play_plan is not None and play_plan(groups)
        if planned:
            rest = t0 + groups[-1][1] - time.time()
            if rest > 0:
                time.sleep(rest)
        for typ, t_s, vel, chord in ([] if planned else groups):
            target = t0 + t_s
            now = time.time()
            if target > now:
                time.sleep(target - now)
            if typ == "on":
                adapter.note_on_many(chord, vel)
            else:
                adapter.note_off_many(chord)
    finally:
        # Also when the playing failed: the next take starts with no note held and no recording under way.
        rec_thread.join(timeout=record_dur + RECORDING_ENDS_S)
        for note in {n["note"] for n in notes}:
            try:
                adapter.note_off(note)
            except Exception:
                pass
    time.sleep(0.2)

    # Without its recording the take has no result: the file of its name is the one of the run before.
    if rec_thread.is_alive():
        raise RuntimeError(f"recording {record_name} did not end")
    if failed:
        raise failed[0]

    return {"name": record_name, "sr": SAMPLE_RATE, "dur": record_dur}


def _fingerprint(signal: np.ndarray, sr: int) -> dict:
    """Compute spectral fingerprint of a recording."""
    import librosa
    if len(signal) < 100:
        return {"rms": -200, "centroid": 0, "flatness": 1.0, "bandwidth": 0}

    rms = float(rms_db(signal))
    flat = librosa.feature.spectral_flatness(y=signal)[0]
    bw = librosa.feature.spectral_bandwidth(y=signal, sr=sr)[0]

    from ..analyzers.objective import band_levels_db, power_centroid_hz
    return {
        "rms": round(rms, 2),
        # Weighted by power, not a mean of frame centroids (#538, A10).
        "centroid": round(power_centroid_hz(signal, sr), 1),
        "flatness": round(float(np.mean(flat)), 6),
        "bandwidth": round(float(np.mean(bw)), 0),
        "bands_db": [round(b, 2) for b in band_levels_db(signal, sr)],
    }


def heard_s(pattern: dict) -> float:
    """What is judged of a render, in seconds from its first sound: the pattern and what dies away after it."""
    return max((end for _, end, _ in note_spans(pattern)), default=0.0) + RENDER_TAIL_S


def with_tail(pattern: dict) -> dict:
    """The pattern, recorded for as long as it is judged and RENDER_SPARE_S more."""
    return {**pattern, "bars": max(pattern.get("bars", 4), (heard_s(pattern) + RENDER_SPARE_S) / (4 * BEAT_S))}


def render_print(mono: np.ndarray, sr: int, pattern: dict, events: dict | None) -> dict:
    """What a baseline holds of a render: the sound of the whole pattern and of each of its notes, when it begins
    after its first note and how long it lasts.

    From the first sound on: how long a recording waits for its first note is another time in every run, and with
    the wait in it the frames of the spectrum lie elsewhere in the notes. The first fifth of the recording was
    left out before, and the attack with it.
    """
    from . import filters
    take = filters.from_the_first_sound(mono, sr, heard_s(pattern))
    return {**_fingerprint(take, sr), "onset_ms": filters.onset_ms(mono, sr, events),
            # Of the part that is judged: a release that outlasts it is as long in every run.
            "length_ms": filters.length_ms(take, sr), "notes": filters.note_prints(take, sr, pattern)}


def expected_of(model: str | None, patch: dict, variant: dict, note: int, sr: int) -> dict | None:
    """What a profile's `_model` gives for this patch, `note` the first it plays;
    None where it says nothing, and its rules are missing then, not met."""
    filt = patch.get("synth", {}).get("filter", {})
    # Each is worked out for a filter that stands still at the patch's own
    # values. The macros of a variant move it with an LFO and add drive and
    # resonance: held against the patch's values, such a take misses them by
    # what it is meant to do.
    if any(variant.get("macro_states", {}).values()):
        return None
    if model == "tb303":
        from ..core.tb303_model import reference_for
        return {"per_note_partials": reference_for(patch["id"], float(filt["cutoff"]), float(filt["resonance"]))}
    if model == "vowel":
        from ..core.profiles import vowel_formants
        return dict(zip(("formant_1_hz", "formant_2_hz"), vowel_formants(float(filt["morph"]), float(filt["cutoff"]))))
    if model == "saw_through_svf":
        from ..core.profiles import midi_hz, saw_through_svf
        h2, h3 = saw_through_svf(midi_hz(note), float(filt["cutoff"]), float(filt["resonance"]), sr)
        return {"harmonic_2_db_rel": h2, "harmonic_3_db_rel": h3}
    return None


def profile_line(profile: dict) -> str:
    """What the run says of a take's profile: a rule nothing was held against is named, not counted."""
    missing = ", ".join(profile["missing"])
    if profile["match_pct"] is None:
        return f"not judged ({missing})"
    judged = len(profile["met"]) + len(profile["failed"])
    share = f"{profile['match_pct']} %" + (f" of the {judged} judged of {judged + len(profile['missing'])} rules" if missing else "")
    return f"{share} (failed: {', '.join(profile['failed']) or 'none'}{f'; not judged: {missing}' if missing else ''})"


def _profile_match(patch: dict, midi_pattern: dict, left: np.ndarray, right: np.ndarray, sr: int,
                   variant: dict | None = None) -> dict | None:
    """The patch's target profile against its recording, measured note by
    note from the onset of the first; None for a patch without one (#535)."""
    from ..core.profiles import match_named, profile_metrics
    name = patch.get("target_profile")
    if not name:
        return None
    # The note that sounds: the loudest oscillator's octave on the key (of a
    # bass an octave down the key's frequency is the second partial, not the
    # fundamental).
    oscillators = patch.get("synth", {}).get("oscillators", [])
    shift = 12 * int(max(oscillators, key=lambda o: o.get("level", 0.0)).get("octave", 0)) if oscillators else 0
    spans = [(start, end, note + shift) for start, end, note in note_spans(midi_pattern)]
    # A profile against a model (tb303_acid): the values the TB-303 ladder
    # gives each note of this patch (data/tb303_reference.yaml, written by
    # core/tb303_model.py); none for changed filter settings, and then the
    # rule is missing, not met.
    from ..core.fixtures import load_target_profiles
    expected = expected_of(load_target_profiles().get(name, {}).get("_model"), patch, variant or {}, spans[0][2] if spans else 60, sr)
    return match_named(name, profile_metrics(left, right, sr, notes=spans), expected)


def note_spans(pattern: dict) -> list[tuple[float, float, int]]:
    """The pattern's notes as (start, end, note) in seconds from its first note, as _play_midi_pattern plays them."""
    spans = []
    for n in pattern.get("notes", []):
        if "note" not in n:
            continue
        start = ((n["bar"] - 1) * 4 + (n["beat"] - 1)) * BEAT_S
        spans.append((start, start + n["length_beats"] * BEAT_S, int(n["note"])))
    first = min((s for s, _, _ in spans), default=0.0)
    return [(s - first, e - first, k) for s, e, k in spans]


# The renders of the last run, each the recording of the result of its name (gate D, #538).
_RENDERS: list[str] = []


def get_result_recording_map() -> dict[str, list[str]]:
    """Each golden render is the recording of its own result, judged on its UR22 copy as well."""
    return {name: [name] for name in _RENDERS}


def run_golden_patches(adapter, calibration: dict) -> list[dict]:
    """Render 10 golden patches × 3 variants, score against baselines.

    Returns list of result dicts for the report.
    """
    _RENDERS.clear()
    pack = load_pack()
    patches = pack.get("patches", [])
    midi_patterns = pack.get("midi_patterns", {})
    variant_defs = pack.get("render_variants", {})
    variant_ids = list(variant_defs.keys())  # ['dry', 'slow_mod', 'extreme_mod']

    baseline_dir = Path("quality_results/baselines")

    results = []
    total = len(patches) * len(variant_ids)
    idx = 0

    print(f"\n  ═══ GOLDEN PATCHES: {len(patches)} patches × {len(variant_ids)} variants = {total} renders ═══")

    for patch in patches:
        patch_id = patch["id"]
        patch_name = patch.get("name", patch_id)
        midi_id = patch.get("midi_pattern_id")
        midi_pattern = midi_patterns.get(midi_id, {"bars": 2, "notes": [{"bar": 1, "beat": 1, "note": 60, "velocity": 100, "length_beats": 8}]})
        warmup = patch.get("warmup_ms", 300)

        for var_id in variant_ids:
            idx += 1
            render_name = f"gp_{patch_id}_{var_id}"
            _RENDERS.append(render_name)
            print(f"  GP {idx}/{total} {render_name}")

            try:
                # Reset engine
                hard_reset(adapter)
                time.sleep(0.1)

                # Apply patch
                apply_patch(adapter, patch)
                time.sleep(0.1)

                # Apply variant
                variant = variant_defs.get(var_id, {})
                apply_variant(adapter, variant, pack, patch)
                time.sleep(0.1)

                # Play pattern + record
                cap = _play_midi_pattern(adapter, with_tail(midi_pattern), render_name, warmup)

                # Load and fingerprint
                rec_path = WAV_DIR / f"{render_name}.f32raw"
                if rec_path.exists() and rec_path.stat().st_size > 0:
                    from ..core.capture import load_capture
                    left, right, sr = load_capture(rec_path)
                    mono = ((left + right) * 0.5).astype(np.float32)
                    fp = render_print(mono, sr, midi_pattern,
                                      take_events.fetch(get_run_id(render_name), WAV_DIR, render_name))
                    # The profile from the onset on: the attack is part of it (#513).
                    profile = _profile_match(patch, midi_pattern, left, right, sr, variant)
                else:
                    fp = {"rms": -200, "centroid": 0, "flatness": 1.0, "bandwidth": 0}
                    profile = None

                # Against its baseline, by the rule of the taste gate: a
                # recording that failed is never compared with (`fp` above is
                # RMS -200 dB then), and without a baseline the render is
                # `not checked`.
                from .filters import judge_against_baseline
                fp_clean = {k: float(v) if hasattr(v, 'item') else v for k, v in fp.items()}
                verdict = judge_against_baseline(fp_clean, baseline_dir / f"{render_name}.json")
                ok, score, detail = verdict["passed"], verdict["score"], verdict["note"]

                print(f"    {detail}")
                results.append({
                    "name": render_name,
                    "objective_score": score,
                    "passed": ok,
                    "gate": "taste",
                    "detail": detail,
                    "not_checked": verdict.get("not_checked"),
                    "patch_id": patch_id,
                    "variant": var_id,
                    "fingerprint": fp,
                    # Informational: the patch's target profile (#535).
                    "profile_match_pct": profile["match_pct"] if profile else None,
                    "profile": profile,
                })
                if profile:
                    print(f"    profile {patch.get('target_profile')}: {profile_line(profile)}")

            except Exception as e:
                print(f"    ERROR: {e}")
                results.append({
                    "name": render_name,
                    "objective_score": 0,
                    "passed": False,
                    "gate": "taste",
                    "detail": f"ERROR: {e}",
                    "patch_id": patch_id,
                    "variant": var_id,
                })

    # Summary
    from ..core.baselines import tally
    print(f"\n  Golden Patches: {tally(results)}")

    return results
