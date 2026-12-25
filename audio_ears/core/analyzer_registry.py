"""Analyzer Registry — maps analyzer names from metrics_catalog.yaml to Python implementations.

This module is the IMPLEMENTATION layer. The SSOT is metrics_catalog.yaml.
Every analyzer referenced in the YAML must be registered here.
Version changes here require re-evaluation of all affected tests + baselines.
"""
from __future__ import annotations

from typing import Callable

from .quiet import beside_tone_dbfs_a
from ..analyzers.objective import (
    # spectrum
    rms_db, flattop_fft, welch_psd, measure_band_rms,
    find_spectral_peaks, compare_spectra, measure_spectral_flatness,
    measure_spectral_centroid,
    # distortion
    measure_thd, measure_aliasing,
    # pitch
    pitch_track, measure_comb_fundamental,
    # dynamics
    measure_noise_floor, measure_dynamic_range, measure_crest_factor,
    # timing
    measure_jitter, measure_slope, measure_cutoff_freq,
    # transient
    detect_clicks, measure_decay_rate,
    # stereo
    measure_stereo_coherence,
    # decay
    measure_t60, check_feedback_stability,
    # health
    audio_health_check, check_clipping, check_dropout, check_finite,
)
from .path_scoring import score_ur22_recording

# ---------------------------------------------------------------------------
# Registry version — bump when ANY analyzer implementation changes
# ---------------------------------------------------------------------------
registry_version: str = "1.0"

# ---------------------------------------------------------------------------
# Analyzer Registry
# ---------------------------------------------------------------------------
# Keys must match the 'analyzer' field in metrics_catalog.yaml.
# Each entry maps to:
#   - functions: dict of function_name → callable
#   - version: str (bump when implementation changes)
#   - module: source module path
# ---------------------------------------------------------------------------

_REGISTRY: dict[str, dict] = {
    "spectrum_v1": {
        "version": "1.0",
        "module": "audio_ears.analyzers.objective.spectrum",
        "functions": {
            "rms_db": rms_db,
            "flattop_fft": flattop_fft,
            "welch_psd": welch_psd,
            "measure_band_rms": measure_band_rms,
            "find_spectral_peaks": find_spectral_peaks,
            "compare_spectra": compare_spectra,
            "measure_spectral_flatness": measure_spectral_flatness,
            "measure_spectral_centroid": measure_spectral_centroid,
        },
    },
    "distortion_v1": {
        "version": "1.0",
        "module": "audio_ears.analyzers.objective.distortion",
        "functions": {
            "measure_thd": measure_thd,
            "measure_aliasing": measure_aliasing,
        },
    },
    "pitch_v1": {
        "version": "1.0",
        "module": "audio_ears.analyzers.objective.pitch",
        "functions": {
            "pitch_track": pitch_track,
            "measure_comb_fundamental": measure_comb_fundamental,
        },
    },
    "dynamics_v1": {
        "version": "1.0",
        "module": "audio_ears.analyzers.objective.dynamics",
        "functions": {
            "measure_noise_floor": measure_noise_floor,
            "measure_dynamic_range": measure_dynamic_range,
            "measure_crest_factor": measure_crest_factor,
        },
    },
    "quiet_v1": {
        "version": "1.0",
        "module": "audio_ears.core.quiet",
        "functions": {"beside_tone_dbfs_a": beside_tone_dbfs_a},
    },
    "timing_v1": {
        "version": "1.0",
        "module": "audio_ears.analyzers.objective.timing",
        "functions": {
            "measure_jitter": measure_jitter,
            "measure_slope": measure_slope,
            "measure_cutoff_freq": measure_cutoff_freq,
        },
    },
    "transient_v1": {
        "version": "1.0",
        "module": "audio_ears.analyzers.objective.transient",
        "functions": {
            "detect_clicks": detect_clicks,
            "measure_decay_rate": measure_decay_rate,
        },
    },
    "stereo_v1": {
        "version": "1.0",
        "module": "audio_ears.analyzers.objective.stereo",
        "functions": {
            "measure_stereo_coherence": measure_stereo_coherence,
            # np.corrcoef, side_rms_over_mid_rms, decorrelation are inline in filters_v2.py
            # They will be extracted into proper functions when filters_v2 migrates to catalog scoring
            "np.corrcoef": None,  # placeholder — computed inline
            "side_rms_over_mid_rms": None,
            "decorrelation": None,
            # suites/filter_limits.py, called by filters_v2.py
            "filter_limits.centre": None,
            "filter_limits.sides": None,
        },
    },
    "decay_v1": {
        "version": "1.0",
        "module": "audio_ears.analyzers.objective.decay",
        "functions": {
            "measure_t60": measure_t60,
            "check_feedback_stability": check_feedback_stability,
        },
    },
    "health_v1": {
        "version": "1.0",
        "module": "audio_ears.analyzers.objective.health",
        "functions": {
            "check_clipping": check_clipping,
            "check_dropout": check_dropout,
            "check_finite": check_finite,
            "audio_health_check": audio_health_check,
        },
    },
    "composite_v1": {
        "version": "1.0",
        "module": "audio_ears.suites.filters_v2",
        "functions": {
            # These are higher-level metrics computed from multiple analyzer outputs
            # within filters_v2.py test functions. They will be formalized when
            # filters_v2 migrates to catalog-driven scoring (Phase 3.1).
            "dispatch_analysis": None,
            "gain_match_analysis": None,
            "bass_comp_analysis": None,
            "sweet_spot_analysis": None,
            "rms_segmented": None,
            "filter_limits.notes_missing": None,  # suites/filter_limits.py
            "filter_limits.voices_open": None,
            "centroid_coefficient_of_variation": None,
            "topo_morph_analysis": None,
            # Derived/Composite metrics (Weg 1: complex logic → single result)
            "reso_char_analysis": None,        # thd_order_correct
            "selfosc_analysis": None,          # selfosc_stable_count
            "cutoff_accuracy_analysis": None,  # cutoff_accuracy_pass_count, cutoff_ratio_ok
            "formant_analysis": None,          # formant_targets_matched
            "stability_analysis": None,        # stability_pass_count, stability_total_count
            "morph_analysis": None,            # morph_centroid_monotonic
            "keytrack_analysis": None,         # keytrack_ratio, keytrack_worst_error_pct
            "vowelmorph_analysis": None,       # vowelmorph_distinct_count
            "dualrouting_analysis": None,      # dualrouting_bandshape_correct
            "stereo_analysis": None,           # stereo_mono_by_design
            "comb_char_analysis": None,        # comb_char_diff_db
            "reso_beauty_analysis": None,      # reso_beauty_harsh_db, reso_beauty_bass_db
            "chord_stability_analysis": None,  # chord_off_db
            "osc_bufsize_analysis": None,      # harmonic_diff_db, level_diff_db (O26, #538)
        },
    },
    "ur22_path_v1": {
        "version": "1.0",
        "module": "audio_ears.core.path_scoring",
        "functions": {
            "score_ur22_recording": score_ur22_recording,
        },
    },
}


def get_analyzer(name: str) -> dict:
    """Get analyzer entry by name. Raises KeyError if not found."""
    if name not in _REGISTRY:
        raise KeyError(f"Unknown analyzer '{name}' — not registered in analyzer_registry.py")
    return _REGISTRY[name]


def get_analyzer_function(analyzer_name: str, function_name: str) -> Callable | None:
    """Get a specific function from an analyzer. Returns None for placeholder entries."""
    entry = get_analyzer(analyzer_name)
    functions = entry.get("functions", {})
    if function_name not in functions:
        raise KeyError(
            f"Function '{function_name}' not found in analyzer '{analyzer_name}'. "
            f"Available: {list(functions.keys())}"
        )
    return functions[function_name]


def get_analyzer_version(name: str) -> str:
    """Get version string for a specific analyzer."""
    return get_analyzer(name)["version"]


def list_analyzers() -> list[str]:
    """List all registered analyzer names."""
    return sorted(_REGISTRY.keys())


def validate_against_metrics_catalog(metrics: dict) -> list[str]:
    """Validate that every analyzer referenced in metrics_catalog exists in registry.

    Args:
        metrics: The 'metrics' dict from metrics_catalog.yaml

    Returns:
        List of error messages (empty = all valid)
    """
    errors = []
    for metric_name, metric_def in metrics.items():
        analyzer_name = metric_def.get("analyzer")
        if not analyzer_name:
            errors.append(f"Metric '{metric_name}' has no analyzer field")
            continue
        if analyzer_name not in _REGISTRY:
            errors.append(
                f"Metric '{metric_name}' references analyzer '{analyzer_name}' "
                f"which is not registered. Available: {list_analyzers()}"
            )
            continue
        # Check function exists if specified
        func_name = metric_def.get("function")
        if func_name:
            functions = _REGISTRY[analyzer_name].get("functions", {})
            if func_name not in functions:
                errors.append(
                    f"Metric '{metric_name}' references function '{func_name}' "
                    f"in analyzer '{analyzer_name}' but it's not registered. "
                    f"Available: {list(functions.keys())}"
                )
    return errors
