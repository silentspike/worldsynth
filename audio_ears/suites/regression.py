"""Regression Suite — Compare current version against saved baselines.

Ensures no regressions between releases:
  - Same patches, same fixtures, same parameters
  - Compare level, spectral centroid and the third-octave shape
  - Bounds: filters.judge_against_baseline (1 dB, 50 cents, 2 dB a band)
  - Any regression = FAIL; without a baseline a patch is `not checked`
"""
import json
import time
from pathlib import Path

import numpy as np

from ..core.capture import record_and_load
from ..analyzers.objective import rms_db, find_spectral_peaks, audio_health_check, band_levels_db
from ..core.baselines import tally
from .filters import judge_against_baseline


REGRESSION_PATCHES = [
    {"name": "Reese Bass", "osc": 1, "ftype": 1, "cutoff": 400, "reso": 0.6,
     "drive": 0.3, "note": 36, "vel": 100},
    {"name": "Acid Lead", "osc": 1, "ftype": 0, "cutoff": 3000, "reso": 0.85,
     "drive": 0.0, "note": 60, "vel": 100},
    {"name": "Warm Pad", "osc": 1, "ftype": 7, "cutoff": 5000, "reso": 0.2,
     "drive": 0.0, "note": 60, "vel": 80},
    {"name": "Comb String", "osc": 4, "ftype": 2, "cutoff": 440, "reso": 0.7,
     "drive": 0.3, "note": 60, "vel": 100},
    {"name": "Formant Vowel", "osc": 4, "ftype": 3, "cutoff": 1000, "reso": 0.0,
     "drive": 0.0, "note": 60, "vel": 100},
    {"name": "Phaser Sweep", "osc": 1, "ftype": 4, "cutoff": 2000, "reso": 0.5,
     "drive": 0.0, "note": 60, "vel": 100},
    {"name": "Diode Screech", "osc": 1, "ftype": 5, "cutoff": 5000, "reso": 0.9,
     "drive": 0.5, "note": 72, "vel": 100},
    {"name": "K35 Acid", "osc": 1, "ftype": 6, "cutoff": 1500, "reso": 0.8,
     "drive": 0.0, "note": 48, "vel": 100},
]

# Long enough that the third-octave bands of the noise patches hold still.
RECORD_S = 3.0


def _compute_fingerprint(sig: np.ndarray, sr: int) -> dict:
    """Compute a spectral fingerprint for regression comparison."""
    from ..analyzers.objective.spectrum import welch_psd
    steady = sig[int(sr * 0.3):]
    rms = float(rms_db(steady))

    # Spectral centroid
    freqs, psd = welch_psd(steady, sr)
    psd_sum = np.sum(psd)
    centroid = float(np.sum(freqs * psd) / psd_sum) if psd_sum > 0 else 0.0

    # Peak frequency
    peaks = find_spectral_peaks(steady, sr, min_height_dB=-40, min_distance_hz=100)
    peak_f = peaks[0][0] if peaks else 0.0

    return {
        "rms": rms,
        "centroid": centroid,
        "peak_f": peak_f,
        "n_peaks": len(peaks),
        "bands_db": [round(b, 2) for b in band_levels_db(steady, sr)],
    }


def get_result_recording_map() -> dict[str, list[str]]:
    return {
        f"R-{patch['name']}": [f"reg_{patch['name'].replace(' ', '_').lower()}"]
        for patch in REGRESSION_PATCHES
    }


def run_regression_suite(
    adapter,
    cal,
    baseline_dir: Path | None = None,
    use_ui: bool = False,
) -> list[dict]:
    """Record regression patches and compare against baselines."""
    results = []
    adapter.internal_mode = not use_ui

    if baseline_dir is None:
        baseline_dir = Path("quality_results/baselines/regression")

    print("\n  ═══ REGRESSION SUITE ═══")

    for patch in REGRESSION_PATCHES:
        name_slug = patch["name"].replace(" ", "_").lower()
        print(f"  [{name_slug}]...")

        # Setup
        adapter.reset()
        sp = adapter.set_param
        sp(10, patch["osc"])
        sp(13, 1.0)
        sp(30, patch["ftype"])
        sp(31, patch["cutoff"])
        sp(32, patch["reso"])
        sp(33, patch.get("drive", 0))
        sp(5, 1.0)
        sp(40, 0.005); sp(42, 1.0); sp(43, 0.05)
        time.sleep(0.3)

        # Record
        adapter.note_on(patch["note"], patch["vel"])
        time.sleep(0.8)
        sig, sr = record_and_load(adapter.ws_send, f"reg_{name_slug}", RECORD_S)
        adapter.note_off(patch["note"])
        time.sleep(0.3)

        # Health check
        h = audio_health_check(sig, sr, f"R-{patch['name']}")

        # Fingerprint
        fp = _compute_fingerprint(sig, sr)

        # Compare with baseline: the bounds of the taste gate and the golden
        # patches, one judgement for all three. They were 3 dB and 500 Hz
        # here, and a missing baseline passed with 8.
        fp_clean = {k: float(v) if hasattr(v, "item") else v for k, v in fp.items()}
        verdict = judge_against_baseline(fp_clean, baseline_dir / f"{name_slug}.json",
                                         [] if h["healthy"] else h["issues"])
        ok = verdict["passed"] and h["healthy"]
        score = verdict["score"] if h["healthy"] else min(verdict["score"], 3)
        print(f"    {verdict['note']} health={'OK' if h['healthy'] else 'FAIL'}")

        detail = f"rms={fp['rms']:.1f}dB cent={fp['centroid']:.0f}Hz; {verdict['note']}"
        if not h["healthy"]: detail += f" | HEALTH: {', '.join(h['issues'])}"

        results.append({
            "name": f"R-{patch['name']}",
            "objective_score": score,
            "passed": ok,
            "gate": "regression",
            "detail": detail,
            "drift": verdict.get("drift"),
            # A sick recording is a fault of its own, whatever it could be compared with.
            "not_checked": verdict.get("not_checked") if h["healthy"] else None,
        })

    adapter.reset()
    for r in results:
        r.setdefault("suite", "regression")
        r.setdefault("class", "regression")
    print(f"  ═══ REGRESSION: {tally(results)} ═══")
    return results
