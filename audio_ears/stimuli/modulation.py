"""Modulation stimuli — the LFO and the envelope as they ought to be, to compare with."""
import numpy as np


def lfo_sine(duration_s: float, rate_hz: float, depth: float = 1.0,
             sr: int = 48000) -> np.ndarray:
    """Generate LFO sine waveform (for reference comparison)."""
    t = np.arange(int(sr * duration_s)) / sr
    return (depth * np.sin(2 * np.pi * rate_hz * t)).astype(np.float32)


def envelope_adsr(attack_s: float, decay_s: float, sustain: float,
                  release_s: float, hold_s: float = 1.0, sr: int = 48000) -> np.ndarray:
    """Generate reference ADSR envelope."""
    a_samples = int(attack_s * sr)
    d_samples = int(decay_s * sr)
    h_samples = int(hold_s * sr)
    r_samples = int(release_s * sr)
    env = np.concatenate([
        np.linspace(0, 1, a_samples),
        np.linspace(1, sustain, d_samples),
        np.full(h_samples, sustain),
        np.linspace(sustain, 0, r_samples),
    ])
    return env.astype(np.float32)
