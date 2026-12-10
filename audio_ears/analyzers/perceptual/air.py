"""Air — 8-16 kHz structure vs hiss. RAW VALUES ONLY."""
import numpy as np
from ..objective.spectrum import measure_band_rms, rms_db, measure_spectral_flatness


def measure_air(signal: np.ndarray, sr: int) -> dict:
    """Raw air metrics. Structure = good, hiss = bad."""
    if sr < 32000:
        return {"air_band_db": -200, "error": "sample rate too low for air analysis"}

    air_band_db = measure_band_rms(signal, sr, 8000, min(16000, sr // 2 - 100))
    full_db = rms_db(signal)

    # Flatness in air band: low = structured (harmonics), high = hiss
    from scipy.signal import butter, sosfilt
    f_hi = min(16000, sr // 2 - 100)
    sos = butter(4, [8000, f_hi], btype='band', fs=sr, output='sos')
    air_filtered = sosfilt(sos, signal)
    air_flatness = measure_spectral_flatness(air_filtered, sr)

    return {
        "air_ratio_db": float(air_band_db - full_db),
        "air_band_db": float(air_band_db),
        "air_flatness": float(air_flatness),  # low = structured, high = hiss
    }
