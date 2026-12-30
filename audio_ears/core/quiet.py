"""How quiet a sound is: what is heard of it when nothing plays, and what stands beside a soft tone.

Levels are A-weighted (IEC 61672), as the threshold of hearing is given, and
against a sine at full scale. The bound of -120 dBFS(A) is the threshold of hearing when
full scale is played at 120 dB SPL, louder than any monitoring.
"""
from __future__ import annotations

import numpy as np

HEARD_DBFS_A = -120.0
# How far what is taken out of a recording reaches on either side of the tone.
TONE_HZ = 20.0


def a_weight(f: np.ndarray) -> np.ndarray:
    """The gain of the A curve at each frequency, 1 at 1 kHz."""
    f2 = np.square(np.asarray(f, dtype=np.float64))
    curve = (12194.0 ** 2 * f2 * f2) / (
        (f2 + 20.6 ** 2) * np.sqrt((f2 + 107.7 ** 2) * (f2 + 737.9 ** 2)) * (f2 + 12194.0 ** 2))
    return curve * 10.0 ** (2.0 / 20.0)


def _power(signal: np.ndarray, sr: int) -> tuple[np.ndarray, np.ndarray]:
    """Mean power of each bin over half overlapping seconds, so that the bins sum to the mean square."""
    from scipy.signal import get_window, welch
    signal = np.asarray(signal, dtype=np.float64)
    size = min(len(signal), int(sr))
    f, power = welch(signal, sr, window=get_window("blackmanharris", size), nperseg=size,
                     detrend=False, scaling="density")
    return f, power * (f[1] - f[0])


def _dbfs(mean_square: float) -> float:
    """Against a sine at full scale, whose mean square is a half."""
    return float(10.0 * np.log10(max(2.0 * mean_square, 1e-30)))


def level_dbfs_a(signal: np.ndarray, sr: int) -> float:
    """The A-weighted level of a recording."""
    f, power = _power(signal, sr)
    return _dbfs(float(np.sum(power * a_weight(f) ** 2)))


def beside_tone_dbfs_a(signal: np.ndarray, sr: int, tone_hz: float) -> tuple[float, float]:
    """The level of the tone, and the A-weighted level of everything else from 20 Hz to 20 kHz."""
    f, power = _power(signal, sr)
    tone = np.abs(f - tone_hz) <= TONE_HZ
    rest = ~tone & (f >= 20.0) & (f <= 20000.0)
    return _dbfs(float(np.sum(power[tone]))), _dbfs(float(np.sum(power[rest] * a_weight(f[rest]) ** 2)))
