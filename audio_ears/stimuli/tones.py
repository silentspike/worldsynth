"""Tone stimuli — sine, multisine, chirp, sweep."""
import numpy as np


def sine(freq: float, duration_s: float, sr: int = 48000, amplitude: float = 1.0) -> np.ndarray:
    t = np.arange(int(sr * duration_s)) / sr
    return (amplitude * np.sin(2 * np.pi * freq * t)).astype(np.float32)


def multisine(freqs: list[float], duration_s: float, sr: int = 48000, amplitude: float = 0.5) -> np.ndarray:
    t = np.arange(int(sr * duration_s)) / sr
    sig = np.zeros(len(t), dtype=np.float64)
    for f in freqs:
        sig += np.sin(2 * np.pi * f * t)
    sig *= amplitude / max(1, len(freqs))
    return sig.astype(np.float32)


def chirp(f_start: float, f_end: float, duration_s: float, sr: int = 48000, amplitude: float = 1.0) -> np.ndarray:
    """Linear chirp sweep from f_start to f_end."""
    from scipy.signal import chirp as scipy_chirp
    t = np.arange(int(sr * duration_s)) / sr
    return (amplitude * scipy_chirp(t, f_start, duration_s, f_end)).astype(np.float32)


def sweep_log(f_start: float, f_end: float, duration_s: float, sr: int = 48000, amplitude: float = 1.0) -> np.ndarray:
    """Logarithmic sweep from f_start to f_end."""
    from scipy.signal import chirp as scipy_chirp
    t = np.arange(int(sr * duration_s)) / sr
    return (amplitude * scipy_chirp(t, f_start, duration_s, f_end, method='logarithmic')).astype(np.float32)
