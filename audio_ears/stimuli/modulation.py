"""Modulation stimuli — ramps, LFO probes, envelope probes via synth commands."""
import time
import numpy as np
from ..core.transport import fire_and_forget


def param_ramp(client, param_id: int, start: float, end: float,
               duration_s: float = 1.0, steps: int = 20):
    """Ramp a parameter from start to end over duration."""
    dt = duration_s / steps
    for i in range(steps + 1):
        value = start + (end - start) * i / steps
        fire_and_forget(client, "set_knob", param_id=param_id, value=value)
        time.sleep(dt)


def param_step(client, param_id: int, values: list[float], hold_s: float = 0.5):
    """Step through discrete parameter values."""
    for v in values:
        fire_and_forget(client, "set_knob", param_id=param_id, value=v)
        time.sleep(hold_s)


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
