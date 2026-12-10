"""Chord consistency — same timbre across voicings. RAW VALUES ONLY."""
import numpy as np
from ..objective.spectrum import flattop_fft, measure_spectral_centroid


def measure_chord_consistency(signals: list[np.ndarray], sr: int) -> dict:
    """Compare spectral characteristics across multiple notes/voicings.

    Input: list of mono signals (one per note in chord or voicing).
    """
    if len(signals) < 2:
        return {"consistency": 1.0, "centroid_std": 0, "note_count": len(signals)}

    centroids = [measure_spectral_centroid(s, sr) for s in signals]
    centroid_mean = float(np.mean(centroids))
    centroid_std = float(np.std(centroids))
    centroid_cv = centroid_std / (centroid_mean + 1e-10)

    # Spectral correlation between all pairs
    correlations = []
    for i in range(len(signals)):
        for j in range(i + 1, len(signals)):
            _, mag_i = flattop_fft(signals[i], sr)
            _, mag_j = flattop_fft(signals[j], sr)
            m = min(len(mag_i), len(mag_j))
            if m > 10:
                corr = float(np.corrcoef(mag_i[:m], mag_j[:m])[0, 1])
                correlations.append(corr)

    return {
        "centroid_mean_hz": centroid_mean,
        "centroid_std_hz": centroid_std,
        "centroid_cv": float(centroid_cv),
        "spectral_correlation_mean": float(np.mean(correlations)) if correlations else 0,
        "note_count": len(signals),
    }
