"""Two-Phase Runner — captures all recordings first, then analyzes.

Phase 1 (CAPTURE): Setup params, play notes, record. No analysis.
  - Engine is under full RT load
  - No Python FFT/scipy between recordings
  - Only minimal param sending + timing

Phase 2 (ANALYZE): Load recordings, run all analysis.
  - Engine is idle (all notes off)
  - Python can use full CPU for FFT/analysis
  - No risk of audio interference
"""
import time
import json
import numpy as np
from pathlib import Path
from ..core.capture import record_and_load, load_capture, SAMPLE_RATE, WAV_DIR
from ..core.transport import TransportAdapter


def run_capture_phase(adapter: TransportAdapter, plan: list[dict]) -> dict[str, Path]:
    """Phase 1: Execute all recordings. No analysis.

    Returns dict of name → local file path.
    """
    recordings = {}
    total = len(plan)

    print(f"\n  ═══ PHASE 1: CAPTURE ({total} recordings) ═══")
    print(f"  No analysis during this phase — engine under RT load.")

    for i, entry in enumerate(plan):
        name = entry["name"]
        setup_params = entry["setup"]
        note = entry.get("note", 60)
        dur = entry.get("dur", 1.5)

        # Setup params
        adapter.silence()
        time.sleep(0.1)
        for param_name, val in setup_params.items():
            adapter.set_param(param_name, val)
        adapter.fx_bypass()
        time.sleep(0.2)

        # Play + record
        if isinstance(note, list):
            adapter.note_on_many(note, 100)
        else:
            adapter.note_on(note, 100)
        time.sleep(0.8)

        sig, s = record_and_load(adapter.ws_send, name, dur)

        if isinstance(note, list):
            adapter.note_off_many(note)
        else:
            adapter.note_off(note)
        time.sleep(0.3)

        path = WAV_DIR / f"{name}.f32raw"
        recordings[name] = path

        if (i + 1) % 10 == 0 or i == total - 1:
            print(f"    [{i+1}/{total}] captured")

    # All notes off, engine idle
    adapter.silence()
    print(f"  ═══ CAPTURE COMPLETE: {len(recordings)} recordings ═══\n")
    return recordings


def run_analyze_phase(recordings: dict[str, Path], sr: int = SAMPLE_RATE) -> dict[str, dict]:
    """Phase 2: Analyze all recordings. Engine idle — full CPU for analysis.

    Returns dict of name → analysis results.
    """
    from ..analyzers.objective import (
        rms_db, measure_thd, measure_slope, measure_cutoff_freq, measure_band_rms,
        find_spectral_peaks, compare_spectra, measure_aliasing, detect_clicks,
        measure_jitter, pitch_track, measure_noise_floor, measure_dynamic_range,
    )
    import librosa

    print(f"  ═══ PHASE 2: ANALYZE ({len(recordings)} recordings) ═══")
    print(f"  Engine idle — no RT interference.")

    results = {}
    for name, path in recordings.items():
        if not path.exists() or path.stat().st_size == 0:
            results[name] = {"error": "missing", "rms_db": -999}
            continue

        left, right, s = load_capture(path)
        mono = ((left + right) * 0.5).astype(np.float32)
        skip = int(len(mono) * 0.3)
        steady = mono[skip:]

        if len(steady) < 100:
            results[name] = {"error": "too short", "rms_db": -999}
            continue

        # Common metrics for every recording
        r = {
            "rms_db": rms_db(steady),
            "peak": float(np.max(np.abs(steady))),
            "samples": len(steady),
        }

        # Spectral centroid (lightweight)
        cent = librosa.feature.spectral_centroid(y=steady, sr=s)[0]
        r["centroid_mean"] = float(np.mean(cent))
        r["centroid_std"] = float(np.std(cent))

        # Click detection
        clicks = detect_clicks(steady, s)
        r["click_count"] = clicks.get("click_count", 0)

        # Stereo correlation
        l_skip, r_skip = left[skip:], right[skip:]
        n = min(len(l_skip), len(r_skip))
        if n > 100:
            r["lr_corr"] = float(np.corrcoef(l_skip[:n], r_skip[:n])[0, 1])

        results[name] = r

    print(f"  ═══ ANALYZE COMPLETE ═══\n")
    return results
