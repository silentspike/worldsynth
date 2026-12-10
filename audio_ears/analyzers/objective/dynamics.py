"""Dynamics analysis — RMS, crest factor, dynamic range, noise floor."""
import numpy as np
from .spectrum import rms_db, welch_psd


def measure_noise_floor(signal: np.ndarray, sr: int) -> dict:
    """Spectral noise floor via Welch PSD median."""
    freqs, psd = welch_psd(signal, sr, nperseg=8192)
    psd_db = 10 * np.log10(psd + 1e-30)
    # Noise floor = median of PSD (peaks are signal, floor is noise)
    floor_db = float(np.median(psd_db))
    # Also measure in bands
    bands = {"low": (20, 200), "mid": (200, 5000), "high": (5000, 20000)}
    band_floors = {}
    for name, (lo, hi) in bands.items():
        mask = (freqs >= lo) & (freqs <= hi)
        if np.any(mask):
            band_floors[f"floor_{name}_db"] = float(np.median(psd_db[mask]))
    return {"noise_floor_db": floor_db, "rms_db": float(rms_db(signal)), **band_floors}


def measure_dynamic_range(signal: np.ndarray, sr: int) -> dict:
    """Dynamic range: peak-to-noise."""
    peak_db = float(20 * np.log10(np.max(np.abs(signal)) + 1e-30))
    nf = measure_noise_floor(signal, sr)
    dr_db = peak_db - nf["noise_floor_db"]
    return {
        "dynamic_range_db": float(dr_db),
        "peak_db": peak_db,
        "noise_floor_db": nf["noise_floor_db"],
        "rms_db": nf["rms_db"],
    }


def measure_crest_factor(signal: np.ndarray) -> dict:
    """Crest factor = peak / RMS."""
    peak = float(np.max(np.abs(signal)))
    rms = float(np.sqrt(np.mean(signal ** 2)))
    crest = peak / rms if rms > 1e-20 else 0
    return {
        "crest_factor": crest,
        "crest_db": float(20 * np.log10(crest)) if crest > 0 else -200,
        "peak": peak,
        "rms": rms,
    }
