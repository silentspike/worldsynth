"""Decay analysis — T60, damping, tail shape, feedback stability."""
import numpy as np


def measure_t60(signal: np.ndarray, sr: int) -> dict:
    """Estimate T60 (time for 60dB decay) from signal envelope."""
    import librosa
    rms = librosa.feature.rms(y=signal.astype(np.float32), frame_length=2048, hop_length=512)[0]
    times = librosa.frames_to_time(np.arange(len(rms)), sr=sr, hop_length=512)

    if len(rms) < 5 or np.max(rms) < 1e-10:
        return {"t60_s": 0, "error": "no signal"}

    rms_db = 20 * np.log10(rms + 1e-30)
    peak_idx = np.argmax(rms_db)
    peak_db = rms_db[peak_idx]

    # Find -60dB point after peak
    target = peak_db - 60
    decay_region = rms_db[peak_idx:]
    crossings = np.where(decay_region <= target)[0]

    if len(crossings) > 0:
        t60_samples = crossings[0]
        t60_s = float(times[peak_idx + t60_samples] - times[peak_idx])
    else:
        # Extrapolate from -20dB slope
        target_20 = peak_db - 20
        crossings_20 = np.where(decay_region <= target_20)[0]
        if len(crossings_20) > 0:
            t20_s = float(times[peak_idx + crossings_20[0]] - times[peak_idx])
            t60_s = t20_s * 3  # extrapolate
        else:
            t60_s = 0

    return {
        "t60_s": t60_s,
        "peak_db": float(peak_db),
        "peak_time_s": float(times[peak_idx]),
    }


def check_feedback_stability(signal: np.ndarray, sr: int, threshold_db: float = 0) -> dict:
    """Check if feedback causes runaway (signal growing over time)."""
    import librosa
    rms = librosa.feature.rms(y=signal.astype(np.float32), frame_length=2048, hop_length=512)[0]
    rms_db = 20 * np.log10(rms + 1e-30)

    # Check last quarter vs first quarter
    q1 = rms_db[:len(rms_db) // 4]
    q4 = rms_db[-len(rms_db) // 4:]
    growth = float(np.mean(q4) - np.mean(q1))

    has_nan = bool(np.any(np.isnan(signal)))
    has_inf = bool(np.any(np.isinf(signal)))
    is_stable = growth < threshold_db and not has_nan and not has_inf

    return {
        "stable": is_stable,
        "growth_db": growth,
        "has_nan": has_nan,
        "has_inf": has_inf,
        "peak_db": float(np.max(rms_db)),
    }
