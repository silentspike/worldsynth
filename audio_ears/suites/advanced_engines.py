"""Advanced Engine suite (WP-191).

Strict two-phase execution:
1. Capture all requested recordings while the engine is under RT load.
2. Analyze captured files after notes are off and the engine is idle.

The suite reuses Audio Ears transport, fixture mapping, local capture loading,
HTML/JSON report integration, UI rerun handling and UR22 attachment from the
standard suite runner path.
"""
from __future__ import annotations

import time
from datetime import datetime
from pathlib import Path

import numpy as np

from ..core import capture
from ..core.capture import SAMPLE_RATE, WAV_DIR, load_capture, record_and_load
from ..core.loop_verdicts import judge_copies
from ..core.path_scoring import loop_least_db
from ..core.transport import TransportAdapter
from ..core.reading import TARGET
from .advanced_test_registry import AGGREGATES, RECORDINGS, expand_test_filter, reference_of
from .osc_analyzers import is_clipped, is_finite


_PROGRESS_LOG = WAV_DIR.parent / "progress.log"


def _plog(line: str) -> None:
    print(line, flush=True)
    with open(_PROGRESS_LOG, "a") as handle:
        handle.write(line + "\n")
        handle.flush()


def _sr_meta_path(name: str) -> Path:
    return WAV_DIR / f"{name}.sr"


def _write_capture_sr(name: str, sample_rate: int) -> None:
    _sr_meta_path(name).write_text(str(int(sample_rate)))


def _read_capture_sr(name: str) -> int:
    try:
        return int(_sr_meta_path(name).read_text().strip())
    except Exception:
        return SAMPLE_RATE


def get_result_recording_map() -> dict[str, list[str]]:
    """Result name -> its recordings: the groups', and each test's own with the one it is compared to."""
    from .advanced_test_registry import get_result_recording_map as _get

    return {**_get(), **{name: _recordings_of(name) for name in RECORDINGS}}


def _recordings_of(name: str) -> list[str]:
    reference = reference_of(name)
    return [name] if reference is None else [name, reference]


# The loop is at -99.5 dBFS when nothing plays. With ten times the power a line of the spectrum could still be seen
# 60 dB under the quietest sound of this suite (-46 dBFS); over that a floor would hide what is asked for.
LOOP_NOISE_MOST_DB = -90.0
# A copy is as loud as its capture. Half a decibel is about the smallest change of level one hears.
COPY_LEVEL_OFF_DB = 0.5
# Partials down to 60 dB under the loudest are judged, so they have to lie over the noise of the loop: two spectra that
# hardly leave it are alike whatever they were. (Not a number of lines: a sound that is nearly a sine has 25 of them,
# however loud.)
RANGE_LEAST_DB = 60.0


def _not_judged(why: str) -> dict:
    return {"objective_score": 0.0, "detail": f"NOT JUDGED: {why}"}


def _capture_rms_db(name: str) -> float:
    left, right = load_capture(WAV_DIR / f"{name}.f32raw")[:2]
    return _rms_db(0.5 * (left + right))


def _rms_db(signal: np.ndarray) -> float:
    return 10.0 * float(np.log10(max(float(np.mean(np.square(signal))), 1e-30)))


def score_ur22_semantic(results: list[dict], calibration: dict) -> None:
    """Every single test on its copy by the analysis of the capture; the lower score stands.

    The levels an analysis asks for are those of the engine, so the gain of the loop is taken out first. The noise
    of the loop, read in the pause before the note, goes to the analysis: what lies in it is no part of a spectrum.
    """
    from .advanced_analyzers import noise_line, analyze_advanced_recording, range_over_noise_db

    gain_db = float(calibration.get("gain_offset_db") or 0.0)
    gain = 10.0 ** (gain_db / 20.0)

    def rule_of(name: str, recordings: list[str]):
        def rule(takes) -> dict:
            noises = [capture.ur22_pause_rms_db(recording, RECORDINGS[own].pre_roll_s)
                      for recording, own in zip(recordings, _recordings_of(name))]
            if None in noises:
                return _not_judged("the noise of the loop could not be read before the note")
            if (noise_db := max(noises)) > LOOP_NOISE_MOST_DB:
                return _not_judged(f"the loop was at {noise_db:.1f} dBFS before the note, at most {LOOP_NOISE_MOST_DB:.0f} is allowed")
            # Nothing recorded in that place: without the noise of the loop two copies of one sound are not alike.
            if min(noises) < loop_least_db(calibration):
                return _not_judged(f"the loop was at {min(noises):.1f} dBFS before the note, so quiet that nothing was recorded there")
            levelled = []
            for recording, (take, rate) in zip(recordings, takes):
                off = _rms_db(take) - gain_db - _capture_rms_db(recording)
                if abs(off) > COPY_LEVEL_OFF_DB:
                    return {"objective_score": 0.0, "detail": f"the copy of {recording} is {off:+.1f} dB beside its capture"}
                # At the level of its capture: what two copies are off, one up and one down, is no effect of a control.
                levelled.append((take / (gain * 10.0 ** (off / 20.0)), rate))
            noise_rms = 10.0 ** ((noise_db + COPY_LEVEL_OFF_DB) / 20.0) / gain
            (signal, sr), *reference = levelled
            seen_db = min(range_over_noise_db(take, rate, noise_rms) for take, rate in levelled)
            if seen_db < RANGE_LEAST_DB:
                return _not_judged(f"the loudest partial stands {seen_db:.0f} dB over what the noise of the loop hides, {RANGE_LEAST_DB:.0f} are needed")
            # The peak of the sine that would reach the line: what is quieter is not seen on the copy.
            window = np.hanning(min(32768, len(signal)))
            unseen_db = 20.0 * np.log10(2.0 * noise_line(noise_rms, window) / float(np.sum(window)))
            context = {**_build_context(name), "noise_rms": noise_rms}
            if reference:
                context["reference_signal"], context["reference_sr"] = reference[0]
            found = analyze_advanced_recording(name, signal, sr, RECORDINGS[name].group, **context)
            return {"objective_score": found["score"],
                    "detail": f"{found['detail']}; partials are seen down to {seen_db:.0f} dB under the loudest, from {unseen_db:.0f} dBFS on"}
        return rule

    rules = {}
    for result in results:
        name = result.get("name")
        if name not in RECORDINGS or result.get("informational"):
            continue
        # A run over the UI names its recordings apart; the comparison with the capture has found them.
        compared = [str(entry.get("name", "")) for entry in result.get("ur22_recordings") or []]
        prefix = "ui_" if compared and all(entry.startswith("ui_") for entry in compared) else ""
        recordings = [prefix + recording for recording in _recordings_of(name)]
        rules[name] = recordings, rule_of(name, recordings)
    judge_copies(results, calibration, rules)


def _reset_patch(adapter: TransportAdapter) -> None:
    """Reset to an isolated single-OSC patch for advanced-engine captures."""
    # Keep the caller-selected transport: in --via-ui runs these values go
    # through the controls of the UI and are read back from the engine.
    adapter.silence()
    time.sleep(0.1)
    adapter.reset()
    time.sleep(0.2)
    adapter.set_param("osc1_engine", 0)
    adapter.set_param("osc1_level", 1.0)
    adapter.set_param("osc1_detune", 0.0)
    adapter.set_param("osc1_octave", 0.0)
    adapter.set_param("osc2_engine", 0)
    adapter.set_param("osc2_level", 0.0)
    adapter.set_param("osc2_detune", 0.0)
    adapter.set_param("osc2_octave", 0.0)
    adapter.set_param("osc3_engine", 0)
    adapter.set_param("osc3_level", 0.0)
    adapter.set_param("osc3_detune", 0.0)
    adapter.set_param("osc3_octave", 0.0)
    adapter.set_param("sub_level", 0.0)
    adapter.set_param("filter_type", 0)
    adapter.set_param("filter_cutoff", 20000)
    adapter.set_param("filter_resonance", 0.0)
    adapter.set_param("filter_drive", 0.0)
    adapter.set_param("env_attack", 0.005)
    adapter.set_param("env_decay", 0.1)
    adapter.set_param("env_sustain", 1.0)
    adapter.set_param("env_release", 0.05)
    adapter.set_param("master_volume", 0.8)
    adapter.set_param("master_pan", 0.0)
    adapter.flush_ui()
    adapter.fx_bypass()


def _apply_setup(adapter: TransportAdapter, setup: dict) -> None:
    # Same rule as _reset_patch: internal runs stay raw, --via-ui runs use
    # the controls of the UI.
    for key, value in setup.items():
        adapter.set_param(key, value)
    adapter.flush_ui()
    time.sleep(0.2)


def _capture_one(
    adapter: TransportAdapter,
    name: str,
    note: int | list[int],
    dur: float,
    name_prefix: str,
    pre_roll_s: float,
) -> str:
    file_name = f"{name_prefix}{name}"
    if isinstance(note, list):
        adapter.note_on_many(note, 100)
    else:
        adapter.note_on(note, 100)
    time.sleep(pre_roll_s)
    record_and_load(adapter.ws_send, file_name, dur)
    if isinstance(note, list):
        adapter.note_off_many(note)
    else:
        adapter.note_off(note)
    time.sleep(0.3)
    _write_capture_sr(file_name, SAMPLE_RATE)
    return file_name


def _capture_all(
    adapter: TransportAdapter,
    *,
    use_ui: bool = False,
    test_filter: set[str] | None = None,
    name_prefix: str = "",
) -> list[dict]:
    """Capture requested advanced-engine recordings without analysis."""
    needed = expand_test_filter(test_filter)
    adapter.internal_mode = not use_ui
    captures: list[dict] = []

    total_dur = sum(RECORDINGS[name].expected_dur_s for name in needed if name in RECORDINGS)
    path_label = "UI" if use_ui else "Internal"
    _plog(f"  ADV CAPTURE {datetime.now().strftime('%H:%M:%S')} {path_label}: {len(needed)} recordings ~{total_dur:.0f}s")

    if not needed:
        _plog("  ADV CAPTURE: no recordings selected")
        adapter.silence()
        return captures

    previous_group = None
    for idx, rec_name in enumerate(sorted(needed), start=1):
        spec = RECORDINGS[rec_name]
        if previous_group is not None and previous_group != spec.group:
            adapter.silence()
            time.sleep(0.2)
        previous_group = spec.group

        _plog(f"  CAP {idx}/{len(needed)} {rec_name} ~{spec.expected_dur_s:.0f}s")
        _reset_patch(adapter)
        _apply_setup(adapter, spec.setup)
        file_name = _capture_one(adapter, spec.name, spec.note, spec.dur, name_prefix, spec.pre_roll_s)
        captures.append({"name": spec.name, "file_name": file_name, "sr": SAMPLE_RATE})

    adapter.silence()
    if use_ui:
        rejected = len(getattr(adapter, "ui_command_errors", []))
        retries = getattr(adapter, "ui_sync_retries", 0)
        _plog(f"  ADV CAPTURE UI sync: {rejected} rejected UI commands, {retries} resent batches")
    return captures


def _load_recording(file_name: str) -> tuple[np.ndarray, int]:
    path = WAV_DIR / f"{file_name}.f32raw"
    sample_rate = _read_capture_sr(file_name)
    if path.exists():
        raw = np.fromfile(path, dtype=np.float32)
        if raw.size > 100:
            left = raw[0::2]
            right = raw[1::2]
            return ((left + right) * 0.5).astype(np.float32), sample_rate

    raw_path = WAV_DIR / f"{file_name}.raw"
    if raw_path.exists():
        left, right, _ = load_capture(raw_path, sample_rate)
        return ((left + right) * 0.5).astype(np.float32), sample_rate

    return np.zeros(1, dtype=np.float32), sample_rate


def _build_context(rec_name: str) -> dict:
    spec = RECORDINGS.get(rec_name)
    if spec is None:
        return {}
    return {
        "setup": dict(spec.setup),
        "analysis": dict(spec.analysis or {}),
        "role": spec.role,
    }


def _reference_context(context: dict, capture_by_name: dict[str, dict]) -> dict:
    """With the take of this run it is compared with; one left over from another run is none of it."""
    taken = capture_by_name.get(context.get("analysis", {}).get("reference"))
    if taken is not None:
        context["reference_signal"], context["reference_sr"] = _load_recording(taken["file_name"])
    return context


def _analyze_all(captures: list[dict], test_filter: set[str] | None = None, name_prefix: str = "") -> list[dict]:
    """Analyze captured advanced-engine recordings after capture is complete."""
    from ..analyzers.objective import audio_health_check
    from .advanced_analyzers import analyze_advanced_recording

    needed = expand_test_filter(test_filter)
    results: list[dict] = []

    if not needed:
        _plog("  ADV ANALYZE: no recordings selected")
        return results

    capture_by_name = {c["name"]: c for c in captures}
    for idx, rec_name in enumerate(sorted(needed), start=1):
        spec = RECORDINGS[rec_name]
        _plog(f"  ANA {idx}/{len(needed)} {rec_name}")
        # Of this run; a file of that name left over from another one is no recording of it.
        taken = capture_by_name.get(rec_name)
        signal, sr = (np.zeros(0, dtype=np.float32), SAMPLE_RATE) if taken is None else _load_recording(taken["file_name"])

        if signal.size < 100:
            results.append({
                "name": rec_name,
                "group": spec.group,
                "objective_score": 3,
                "passed": False,
                "detail": "no recording found",
                "suite": "advanced_engines",
                "gate": AGGREGATES.get(spec.group, None).gate if spec.group in AGGREGATES else "quality",
            })
            continue

        health = audio_health_check(signal, sr, rec_name)
        # (Both findings were read where the health check does not keep
        # them: a recording with NaN or with clipping was never marked.)
        if not is_finite(health):
            results.append({
                "name": rec_name,
                "group": spec.group,
                "objective_score": 3,
                "passed": False,
                "detail": f"HEALTH FAIL: {health.get('issues', [])}",
                "suite": "advanced_engines",
                "gate": AGGREGATES.get(spec.group, None).gate if spec.group in AGGREGATES else "quality",
            })
            continue

        context = _reference_context(_build_context(rec_name), capture_by_name)
        metrics = analyze_advanced_recording(rec_name, signal, sr, spec.group, **context)
        score = int(metrics.get("score", 3))
        detail = str(metrics.get("detail", ""))
        if is_clipped(health):
            score = min(score, 3)
            detail += " [CLIP]"

        result = {
            "name": rec_name,
            "group": spec.group,
            "objective_score": score,
            "passed": score >= TARGET,
            "detail": detail,
            "suite": "advanced_engines",
            "gate": AGGREGATES.get(spec.group, None).gate if spec.group in AGGREGATES else "quality",
        }
        aggregate = AGGREGATES.get(spec.group)
        if aggregate is not None and aggregate.informational:
            result["informational"] = True
        if spec.role == "baseline":
            result["gate"] = "digital"
            result["informational"] = True
        result.update({k: v for k, v in metrics.items() if k not in ("score", "detail")})
        results.append(result)

    return results


def _aggregate_to_groups(atomic_results: list[dict]) -> list[dict]:
    group_results: list[dict] = []
    by_name = {result["name"]: result for result in atomic_results}

    for group_name, aggregate in AGGREGATES.items():
        atomics = [by_name[name] for name in aggregate.recordings if name in by_name]
        if not atomics:
            continue

        scoring = [
            result
            for result in atomics
            if RECORDINGS.get(result["name"], None) is None or RECORDINGS[result["name"]].role != "baseline"
        ]
        if not scoring:
            scoring = atomics

        scores = [int(result.get("objective_score", 3)) for result in scoring]
        group_score = int(np.min(scores)) if scores else 3
        detail = ", ".join(f"{result['name']}={result.get('objective_score', 3)}" for result in atomics)
        aggregate_passed = group_score >= TARGET and all(result.get("passed", False) for result in scoring)
        group_results.append({
            "name": group_name,
            "objective_score": group_score,
            "passed": True if aggregate.informational else aggregate_passed,
            "detail": f"{len(atomics)} tests: {detail}",
            "suite": "advanced_engines",
            "gate": aggregate.gate,
            "informational": aggregate.informational,
            "quality_target": 9,
            "target_met": group_score >= 9,
            "iteration_required": group_score < 9,
            "internal_score": group_score,
            "internal_detail": detail,
        })

    return group_results


def run_advanced_engine_suite(
    adapter: TransportAdapter,
    calibration: dict,
    *,
    use_ui: bool = False,
    test_filter: set[str] | None = None,
) -> list[dict]:
    """Run the WP-191 Advanced Engine suite."""
    _ = calibration
    name_prefix = "ui_" if use_ui else ""
    captures = _capture_all(adapter, use_ui=use_ui, test_filter=test_filter, name_prefix=name_prefix)
    adapter.silence()
    atomic_results = _analyze_all(captures, test_filter=test_filter, name_prefix=name_prefix)
    group_results = _aggregate_to_groups(atomic_results)

    results = group_results + atomic_results
    if not results:
        print("  Advanced Engine suite has no registered recordings yet.")
    return results
