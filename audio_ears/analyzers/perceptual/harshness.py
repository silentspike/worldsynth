"""Harshness — 2-6 kHz stress, narrow resonance spikes. RAW VALUES ONLY."""
import numpy as np
from ..objective.spectrum import measure_band_rms, rms_db, find_spectral_peaks
from ...core.levels import at_voice_level


def measure_harshness(signal: np.ndarray, sr: int) -> dict:
    """Raw harshness metrics."""
    harsh_band_db = measure_band_rms(signal, sr, 2000, 6000)
    full_db = rms_db(signal)
    harsh_ratio = float(harsh_band_db - full_db)

    # Narrow peaks (potential resonance spikes) in 2-6 kHz
    # A ceiling on what is unwanted: it moves with the voice, or the count would have got easier by 9 dB.
    peaks = find_spectral_peaks(signal, sr, min_height_dB=at_voice_level(-20), min_distance_hz=50)
    narrow_peaks_2_6k = len([p for p in peaks if 2000 <= p[0] <= 6000])

    return {
        "harsh_ratio_db": harsh_ratio,
        "narrow_peaks_2_6k": narrow_peaks_2_6k,
        "harsh_band_db": float(harsh_band_db),
    }
