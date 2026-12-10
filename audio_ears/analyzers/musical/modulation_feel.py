"""Modulation feel — musical vs mechanical. RAW VALUES ONLY."""
import numpy as np


def measure_modulation_feel(signal: np.ndarray, sr: int, expected_rate_hz: float = 0) -> dict:
    """Analyze whether modulation feels musical or mechanical.

    Measures smoothness, regularity, and spectral impact of modulation.
    """
    import librosa

    # Spectral centroid over time → modulation trajectory
    cent = librosa.feature.spectral_centroid(y=signal.astype(np.float32), sr=sr, hop_length=256)[0]
    if len(cent) < 10:
        return {"error": "signal too short"}

    # Smoothness: high-frequency content in centroid trajectory = mechanical
    cent_diff = np.abs(np.diff(cent))
    smoothness = 1.0 - float(np.std(cent_diff) / (np.mean(cent_diff) + 1e-10))
    smoothness = max(0, min(1, smoothness))

    # Regularity: how periodic is the modulation
    if expected_rate_hz > 0 and len(cent) > 100:
        # Autocorrelation to find periodicity
        cent_norm = cent - np.mean(cent)
        autocorr = np.correlate(cent_norm, cent_norm, mode='full')
        autocorr = autocorr[len(autocorr) // 2:]
        autocorr /= autocorr[0] + 1e-30
        # Expected period in frames
        hop_rate = sr / 256
        expected_period = hop_rate / expected_rate_hz
        if expected_period < len(autocorr):
            period_idx = int(expected_period)
            regularity = float(autocorr[period_idx])
        else:
            regularity = 0
    else:
        regularity = 0

    return {
        "smoothness": float(smoothness),
        "regularity": float(regularity),
        "centroid_cv": float(np.std(cent) / (np.mean(cent) + 1e-10)),
        "max_step_hz": float(np.max(cent_diff)),
        "mean_step_hz": float(np.mean(cent_diff)),
    }
