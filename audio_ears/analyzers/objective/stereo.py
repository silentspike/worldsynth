"""Stereo analysis — coherence (Welch), CSD group delay, width."""
import numpy as np


def measure_stereo_coherence(left: np.ndarray, right: np.ndarray, sr: int) -> dict:
    """Magnitude-squared coherence (strength) + group delay (phase) per band.

    Uses scipy.signal.coherence for MSC and csd for phase/group delay.
    Group delay is robust against phase-wrapping (unlike mean(abs(phase))).
    """
    from scipy.signal import coherence, csd

    min_len = min(len(left), len(right))
    left, right = left[:min_len], right[:min_len]
    if min_len < 4096:
        return {"overall_coherence": 0, "error": "signal too short"}

    # Magnitude-squared coherence via Welch
    freqs, coh = coherence(left, right, fs=sr, nperseg=4096)

    # Cross-spectral density → group delay
    freqs_c, pxy = csd(left, right, fs=sr, nperseg=4096)
    phase = np.angle(pxy)
    unwrapped = np.unwrap(phase)

    # Group delay = -d(phase)/d(omega)
    omega = freqs_c * 2 * np.pi
    if len(omega) > 1:
        group_delay = -np.diff(unwrapped) / np.diff(omega)
    else:
        group_delay = np.array([0])

    bands = {"low": (20, 500), "mid": (500, 5000), "high": (5000, 20000)}
    result = {"overall_coherence": float(np.mean(coh))}

    for name, (lo, hi) in bands.items():
        mask_coh = (freqs >= lo) & (freqs <= hi)
        mask_gd = (freqs_c[:-1] >= lo) & (freqs_c[:-1] <= hi)
        result[f"coherence_{name}"] = float(np.mean(coh[mask_coh])) if np.any(mask_coh) else 0
        result[f"group_delay_ms_{name}"] = float(np.mean(group_delay[mask_gd]) * 1000) if np.any(mask_gd) else 0

    return result
