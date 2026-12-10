"""Punch — attack energy, crest factor, transient strength. RAW VALUES ONLY."""
import numpy as np
from ..objective.spectrum import rms_db


def measure_punch(signal: np.ndarray, sr: int) -> dict:
    """Raw punch metrics."""
    attack_samples = int(sr * 0.05)  # first 50ms
    sustain_start = int(sr * 0.1)

    attack = signal[:attack_samples] if len(signal) > attack_samples else signal
    sustain = signal[sustain_start:] if len(signal) > sustain_start else signal

    attack_db = rms_db(attack)
    sustain_db = rms_db(sustain)

    peak = float(np.max(np.abs(attack)))
    rms = float(np.sqrt(np.mean(attack ** 2)))
    crest = peak / rms if rms > 1e-20 else 0

    return {
        "attack_db": float(attack_db),
        "sustain_db": float(sustain_db),
        "attack_sustain_ratio": float(attack_db - sustain_db),
        "crest_factor": float(crest),
    }
