"""Mud — 150-400 Hz overload detection. RAW VALUES ONLY."""
import numpy as np
from ..objective.spectrum import measure_band_rms, rms_db


def measure_mud(signal: np.ndarray, sr: int) -> dict:
    """Raw mud metrics. High values = muddy."""
    mud_band_db = measure_band_rms(signal, sr, 150, 400)
    full_db = rms_db(signal)
    clarity_band_db = measure_band_rms(signal, sr, 1000, 4000)

    return {
        "mud_ratio_db": float(mud_band_db - full_db),
        "mud_clarity_ratio_db": float(mud_band_db - clarity_band_db),
        "mud_band_db": float(mud_band_db),
    }
