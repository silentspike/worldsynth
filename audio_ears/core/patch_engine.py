"""WorldSynth QA System v3 — Golden Patch Engine.

Loads patches from golden_patch_pack.yaml, applies synth parameters,
plays MIDI patterns, manages render variants and warmup.
"""
from __future__ import annotations

import time
from pathlib import Path
from typing import Any

import yaml


def load_pack(pack_path: str | Path | None = None) -> dict:
    """Load the golden patch pack YAML."""
    if pack_path is None:
        pack_path = Path(__file__).parent.parent / "data" / "golden_patch_pack.yaml"
    with open(pack_path) as f:
        return yaml.safe_load(f)


def load_manifest(manifest_path: str | Path | None = None) -> dict:
    """Load the execution manifest YAML."""
    if manifest_path is None:
        manifest_path = Path(__file__).parent.parent / "data" / "golden_patch_manifest.yaml"
    with open(manifest_path) as f:
        return yaml.safe_load(f)


# The noise wave of the subtractive oscillator (engine values 0-5 are its waves).
NOISE_WAVE = 4


def hard_reset(adapter: Any, manifest: dict | None = None) -> None:
    """Reset engine to known-good state from manifest engine_defaults.

    Args:
        adapter: TransportAdapter with send_param(param_id, value)
        manifest: Manifest dict (loaded if None)
    """
    if manifest is None:
        manifest = load_manifest()

    defaults = manifest.get("engine_defaults", {})

    # The engine's own reset first: the defaults below are some 27
    # parameters, and the unison, chorus and filter envelope of one patch
    # stayed in the next.
    adapter.reset()

    # Map default names to param IDs (from fixtures.yaml)
    PARAM_MAP = {
        "master_volume": 5,
        "osc1_engine": 10, "osc1_level": 13, "osc1_detune": 11, "osc1_octave": 12,
        "osc2_level": 18, "osc3_level": 23, "osc3_engine": 20,
        "sub_level": 27, "sub_shape": 26, "sub_octave": 194,
        "filter_type": 30, "filter_cutoff": 31, "filter_resonance": 32,
        "filter_drive": 33, "filter_morph": 39, "filter_keytrack": 48,
        "filter2_cutoff": 45, "filter2_resonance": 46,
        "env_attack": 40, "env_decay": 41, "env_sustain": 42, "env_release": 43,
        "lfo_rate": 51, "lfo_depth": 52,
        "fx_reverb_mix": 61, "fx_delay_mix": 65, "fx_distortion_mix": 72,
    }

    for name, value in defaults.items():
        param_id = PARAM_MAP.get(name)
        if param_id is not None:
            adapter.set_param(param_id, value)

    time.sleep(0.05)  # let params settle


def apply_patch(adapter: Any, patch: dict, fixture: dict | None = None) -> None:
    """Apply a golden patch to the engine.

    Args:
        adapter: TransportAdapter
        patch: Patch definition from golden_patch_pack.yaml
        fixture: Fixture data for param mapping
    """
    synth = patch.get("synth", {})

    # Filter type mapping
    FILTER_TYPE_MAP = {
        "SVF": 0, "Ladder": 1, "Comb": 2, "Formant": 3,
        "Phaser": 4, "Diode": 5, "K35": 6, "SallenKey": 7,
    }

    # Oscillators
    for osc in synth.get("oscillators", []):
        osc_id = osc.get("id", 1)
        base = {1: 10, 2: 15, 3: 20}.get(osc_id, 10)  # engine param offset
        level_id = {1: 13, 2: 18, 3: 23}.get(osc_id, 13)
        detune_id = {1: 11, 2: 16, 3: 21}.get(osc_id, 11)
        octave_id = {1: 12, 2: 17, 3: 22}.get(osc_id, 12)

        if "engine" in osc:
            adapter.set_param(base, osc["engine"])
        if "level" in osc:
            adapter.set_param(level_id, osc["level"])
        if "detune" in osc:
            adapter.set_param(detune_id, osc["detune"])
        if "octave" in osc:
            adapter.set_param(octave_id, osc["octave"])

    # Sub oscillator and noise. Every patch of the pack names both, and
    # neither reached the engine: the ladder bass, drawn with a sub at 0.3,
    # played without one, and its fundamental sat 23.7 dB under its target
    # profile (daily chain 2026-11-26). The engine has no noise source of
    # its own: noise is a wave of an oscillator, here the third, which no
    # patch of the pack takes.
    sub = synth.get("sub", {})
    if "level" in sub:
        adapter.set_param(27, sub["level"])
    if "shape" in sub:
        adapter.set_param(26, sub["shape"])
    if "octave" in sub:
        adapter.set_param(194, sub["octave"])
    noise = synth.get("noise", {})
    if noise.get("level", 0.0) > 0.0:
        if any(osc.get("id") == 3 for osc in synth.get("oscillators", [])):
            raise ValueError(f"{patch.get('id')}: oscillator 3 carries the noise and is taken")
        adapter.set_param(20, NOISE_WAVE)
        adapter.set_param(23, noise["level"])
    # `voices` has no parameter in the engine (every voice of its pool
    # plays): a patch drawn mono still plays its overlapping notes at once.

    # Filter
    filt = synth.get("filter", {})
    if "type" in filt:
        ftype = FILTER_TYPE_MAP.get(filt["type"], 0)
        adapter.set_param(30, ftype)
    if "cutoff" in filt:
        adapter.set_param(31, filt["cutoff"])
    if "resonance" in filt:
        adapter.set_param(32, filt["resonance"])
    if "drive" in filt:
        adapter.set_param(33, filt["drive"])
    if "morph" in filt:
        adapter.set_param(39, filt["morph"])

    # Amp envelope
    env = synth.get("amp_env", {})
    if "attack" in env:
        adapter.set_param(40, env["attack"])
    if "decay" in env:
        adapter.set_param(41, env["decay"])
    if "sustain" in env:
        adapter.set_param(42, env["sustain"])
    if "release" in env:
        adapter.set_param(43, env["release"])

    # Master volume / output trim
    output = synth.get("output", {})
    if "trim_db" in output:
        # Convert dB trim to linear (approximate for small values)
        import math
        linear = math.pow(10, output["trim_db"] / 20.0)
        adapter.set_param(5, min(1.0, linear * 0.8))  # scale relative to default 0.8

    time.sleep(0.05)


def apply_variant(adapter: Any, variant: dict, pack: dict, patch: dict) -> None:
    """Apply a render variant's macro states.

    Args:
        adapter: TransportAdapter
        variant: Variant definition (dry/slow_mod/extreme_mod)
        pack: Full pack for macro definitions
        patch: Current patch for per-filter targets
    """
    macros = pack.get("macros", {})
    macro_states = variant.get("macro_states", {})

    for macro_name, intensity in macro_states.items():
        if intensity == 0:
            continue
        macro = macros.get(macro_name, {})

        # Check for per-filter targets
        filter_type = patch.get("synth", {}).get("filter", {}).get("type")
        per_filter = macro.get("per_filter_targets", {})
        if filter_type and filter_type in per_filter:
            targets = per_filter[filter_type]
        else:
            targets = macro.get("targets", [])

        for target in targets:
            if isinstance(target, dict):
                param_id = target.get("param_id")
                amount = target.get("amount", 1.0)
                if param_id is None:
                    continue
                # A fixed setting the macro needs (a mode), not scaled by its intensity.
                if "value" in target:
                    adapter.set_param(param_id, target["value"])
                else:
                    adapter.set_param(param_id, intensity * amount)

    time.sleep(0.02)


def play_midi_pattern(
    adapter: Any,
    pattern: dict,
    bpm: float = 120.0,
    warmup_ms: int = 200,
) -> float:
    """Play a MIDI pattern through the adapter.

    Args:
        adapter: TransportAdapter with note_on/note_off methods
        pattern: MIDI pattern definition
        bpm: Tempo in BPM
        warmup_ms: Additional warmup before first note

    Returns:
        Total duration in seconds
    """
    beat_duration = 60.0 / bpm
    notes = pattern.get("notes", [])
    bars = pattern.get("bars", 4)

    # Sort notes by time
    timed_events = []
    for note in notes:
        bar = note.get("bar", 1) - 1  # 0-indexed
        beat = note.get("beat", 1) - 1  # 0-indexed
        start_time = (bar * 4 + beat) * beat_duration
        length = note.get("length_beats", 1) * beat_duration
        timed_events.append({
            "type": "on",
            "time": start_time,
            "note": note.get("note", 60),
            "velocity": note.get("velocity", 100),
        })
        timed_events.append({
            "type": "off",
            "time": start_time + length,
            "note": note.get("note", 60),
        })

    timed_events.sort(key=lambda e: e["time"])

    # Play with warmup
    time.sleep(warmup_ms / 1000.0)

    start = time.time()
    for event in timed_events:
        wait = event["time"] - (time.time() - start)
        if wait > 0:
            time.sleep(wait)
        if event["type"] == "on":
            adapter.note_on(event["note"], event["velocity"])
        else:
            adapter.note_off(event["note"])

    # Wait for pattern to complete
    total_duration = bars * 4 * beat_duration
    remaining = total_duration - (time.time() - start)
    if remaining > 0:
        time.sleep(remaining)

    return total_duration


def get_analysis_window(patch: dict, total_duration: float, sr: int = 48000) -> tuple[int, int]:
    """Get analysis window in samples from patch definition.

    Args:
        patch: Patch definition
        total_duration: Total recording duration in seconds
        sr: Sample rate

    Returns:
        (start_sample, end_sample)
    """
    start_ms = patch.get("analysis_window_start_ms", 300)
    end_ms = patch.get("analysis_window_end_ms", -100)

    start_sample = int(start_ms / 1000.0 * sr)

    if end_ms < 0:
        # Negative = from end
        end_sample = int(total_duration * sr) + int(end_ms / 1000.0 * sr)
    else:
        end_sample = int(end_ms / 1000.0 * sr)

    return max(0, start_sample), max(start_sample + sr, end_sample)


def check_assertions(patch: dict, test_results: dict[str, dict]) -> list[dict]:
    """Check patch assertions against test results.

    Args:
        patch: Patch definition with assertions.tests[] and assertions.expected{}
        test_results: Dict of test_id → result dict

    Returns:
        List of assertion check results [{test_id, expected, actual, passed}]
    """
    assertions = patch.get("assertions", {})
    expected_tests = assertions.get("tests", [])
    expected_values = assertions.get("expected", {})

    checks = []
    for test_id in expected_tests:
        result = test_results.get(test_id)
        if result is None:
            checks.append({"test_id": test_id, "expected": "PASS", "actual": "NOT_RUN", "passed": False})
            continue

        passed = result.get("passed", False)
        score = result.get("objective_score", 0)
        checks.append({
            "test_id": test_id,
            "expected": "PASS (>=9)",
            "actual": f"{'PASS' if passed else 'FAIL'} ({score:.1f})",
            "passed": passed and score >= 9,
        })

    # Check expected metric values
    for metric, expected_val in expected_values.items():
        actual_val = None
        for r in test_results.values():
            if metric in r:
                actual_val = r[metric]
                break
        checks.append({
            "test_id": f"metric:{metric}",
            "expected": str(expected_val),
            "actual": str(actual_val) if actual_val is not None else "N/A",
            "passed": actual_val is not None,
        })

    return checks


def render_all_patches(
    adapter: Any,
    record_fn,
    pack: dict | None = None,
    variants: list[str] | None = None,
) -> list[dict]:
    """Render all golden patches in all variants.

    Args:
        adapter: TransportAdapter
        record_fn: callable(name, duration) → recording path
        pack: Loaded pack (auto-loaded if None)
        variants: ["dry", "slow_mod", "extreme_mod"] (default: all 3)

    Returns:
        List of render results [{patch_id, variant_id, recording_name, duration}]
    """
    if pack is None:
        pack = load_pack()
    manifest = load_manifest()

    if variants is None:
        variants = list(pack.get("render_variants", {}).keys())

    patches = pack.get("patches", [])
    if isinstance(patches, dict):
        patches = list(patches.values())

    renders = []
    usage_order = pack.get("usage_order", [p.get("id", str(i)) for i, p in enumerate(patches)])

    for patch_id in usage_order:
        patch = next((p for p in patches if p.get("id") == patch_id), None)
        if patch is None:
            continue

        midi_pattern_id = patch.get("midi_pattern_id")
        pattern = pack.get("midi_patterns", {}).get(midi_pattern_id, {})
        warmup_ms = patch.get("warmup_ms", 200)

        for variant_id in variants:
            variant = pack.get("render_variants", {}).get(variant_id, {})
            rec_name = f"gp_{patch_id}__{variant_id}"

            # Hard reset → apply patch → apply variant → play + record
            hard_reset(adapter, manifest)
            apply_patch(adapter, patch)
            apply_variant(adapter, variant, pack, patch)
            time.sleep(warmup_ms / 1000.0)

            # Play MIDI pattern while recording
            total_dur = play_midi_pattern(adapter, pattern, warmup_ms=0)
            record_fn(rec_name, total_dur + 0.5)

            # Silence between patches
            adapter.silence()
            time.sleep(0.2)

            renders.append({
                "patch_id": patch_id,
                "variant_id": variant_id,
                "recording_name": rec_name,
                "duration": total_dur,
            })
            print(f"    {patch_id}/{variant_id}: {total_dur:.1f}s recorded")

    return renders
