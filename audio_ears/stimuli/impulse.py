"""Impulse stimuli — impulse, step, click."""
import numpy as np


def impulse(duration_s: float = 0.5, sr: int = 48000, amplitude: float = 1.0) -> np.ndarray:
    """Single-sample impulse at t=0."""
    n = int(sr * duration_s)
    sig = np.zeros(n, dtype=np.float32)
    sig[0] = amplitude
    return sig


def step(duration_s: float = 0.5, sr: int = 48000, amplitude: float = 1.0) -> np.ndarray:
    """Unit step at t=0."""
    n = int(sr * duration_s)
    return np.full(n, amplitude, dtype=np.float32)


def click_train(interval_ms: float = 100, count: int = 10, sr: int = 48000, amplitude: float = 1.0) -> np.ndarray:
    """Train of single-sample clicks at regular intervals."""
    interval_samples = int(sr * interval_ms / 1000)
    total = interval_samples * count
    sig = np.zeros(total, dtype=np.float32)
    for i in range(count):
        sig[i * interval_samples] = amplitude
    return sig
