"""Fatness — low-mid density, harmonic weight. RAW VALUES ONLY, no scores."""
import numpy as np
from ..objective.spectrum import flattop_fft, measure_band_rms, rms_db


def measure_fatness(signal: np.ndarray, sr: int) -> dict:
    """Raw fatness metrics. Scoring via profile_match, NOT here."""
    freqs, mag = flattop_fft(signal, sr)
    mag_db = 20 * np.log10(mag + 1e-30)

    # Fundamental + harmonic weight
    min_bin = max(1, int(30 * len(mag) * 2 / sr))
    max_bin = min(len(mag_db) - 1, int(5000 * len(mag) * 2 / sr))
    fund_idx = min_bin + np.argmax(mag_db[min_bin:max_bin])
    fund_db = float(mag_db[fund_idx])

    h2_db = float(mag_db[fund_idx * 2]) if fund_idx * 2 < len(mag_db) else -200
    h3_db = float(mag_db[fund_idx * 3]) if fund_idx * 3 < len(mag_db) else -200

    # Low-mid density (150-800 Hz relative to full RMS)
    low_mid_db = measure_band_rms(signal, sr, 150, 800)
    full_db = rms_db(signal)

    return {
        "fundamental_db": fund_db,
        "fundamental_freq": float(freqs[fund_idx]),
        "harmonic_2_db_rel": float(h2_db - fund_db),
        "harmonic_3_db_rel": float(h3_db - fund_db),
        "low_mid_density_db": float(low_mid_db - full_db),
    }
