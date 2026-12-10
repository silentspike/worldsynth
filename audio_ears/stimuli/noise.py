"""Noise stimuli — white, pink, bursts."""
import numpy as np


def white_noise(duration_s: float, sr: int = 48000, amplitude: float = 1.0) -> np.ndarray:
    n = int(sr * duration_s)
    return (amplitude * np.random.randn(n)).astype(np.float32)


def pink_noise(duration_s: float, sr: int = 48000, amplitude: float = 1.0) -> np.ndarray:
    """Pink noise via Voss-McCartney algorithm."""
    n = int(sr * duration_s)
    num_rows = 16
    array = np.random.randn(num_rows, n)
    # Progressive halving
    for i in range(1, num_rows):
        step = 2 ** i
        array[i, :] = np.repeat(np.random.randn(n // step + 1), step)[:n]
    sig = np.sum(array, axis=0)
    sig = sig / np.max(np.abs(sig)) * amplitude
    return sig.astype(np.float32)


def noise_burst(duration_ms: float = 50, sr: int = 48000, amplitude: float = 1.0) -> np.ndarray:
    """Short noise burst for alignment/excitation."""
    n = int(sr * duration_ms / 1000)
    burst = amplitude * np.random.randn(n)
    # Fade in/out (1ms)
    fade = int(sr * 0.001)
    if fade > 0 and n > 2 * fade:
        burst[:fade] *= np.linspace(0, 1, fade)
        burst[-fade:] *= np.linspace(1, 0, fade)
    return burst.astype(np.float32)
