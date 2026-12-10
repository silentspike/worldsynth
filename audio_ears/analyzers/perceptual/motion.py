"""Motion — modulation smoothness (LFO/chorus), zipper detection. RAW VALUES ONLY."""
import numpy as np


def measure_motion(signal: np.ndarray, sr: int) -> dict:
    """Raw motion/modulation metrics."""
    import librosa

    # Spectral centroid over time — smooth motion = low std
    cent = librosa.feature.spectral_centroid(y=signal.astype(np.float32), sr=sr, hop_length=256)[0]

    if len(cent) < 10:
        return {"centroid_std": 0, "error": "signal too short"}

    centroid_mean = float(np.mean(cent))
    centroid_std = float(np.std(cent))

    # Zipper detection: high-frequency content in centroid trajectory
    # Smooth modulation = low-freq changes; zipper = high-freq steps
    cent_diff = np.abs(np.diff(cent))
    median_diff = float(np.median(cent_diff))
    max_diff = float(np.max(cent_diff))
    zipper_ratio = max_diff / (median_diff + 1e-10)

    return {
        "centroid_mean_hz": centroid_mean,
        "centroid_std_hz": centroid_std,
        "centroid_cv": float(centroid_std / (centroid_mean + 1e-10)),
        "zipper_ratio": float(zipper_ratio),
        "has_zipper": zipper_ratio > 20,
    }
