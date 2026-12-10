"""The partials of a steady tone, and its level from moment to moment.

A partial is read where it is, not in the bin of an FFT that lies nearest:
the signal under a Nuttall window is projected on the partial's own
frequency, so a tone between two bins loses nothing to the window's
scallop. The window's side lobes are 93 dB down and fall 18 dB an octave,
so partials a few hundred hertz apart do not reach into each other. The
frequency has to be the tone's to a fraction of a cent
(pitch.fundamental_hz): partial k is k times as far off. What lies between
the partials is harmonics.between_harmonics.
"""
from __future__ import annotations

import numpy as np

# The four terms of Nuttall's window with a continuous first derivative.
NUTTALL = (0.355768, 0.487396, 0.144232, 0.012604)


def _nuttall(n: int) -> np.ndarray:
    turn = 2.0 * np.pi * np.arange(n) / n
    a0, a1, a2, a3 = NUTTALL
    return a0 - a1 * np.cos(turn) + a2 * np.cos(2.0 * turn) - a3 * np.cos(3.0 * turn)


def partial_amplitudes(signal: np.ndarray, sr: int, f0: float, top_hz: float = 20000.0) -> np.ndarray:
    """Amplitudes of the partials k * f0 (k = 1, 2, ...) up to `top_hz`; the first is the fundamental."""
    x = np.asarray(signal, dtype=np.float64)
    if len(x) < 16 or f0 <= 0.0:
        raise ValueError("partials need a tone and a few samples of it")
    window = _nuttall(len(x))
    weighted = x * window
    scale = 2.0 / float(window.sum())
    t = np.arange(len(x)) / float(sr)
    count = max(1, int(np.floor(top_hz / f0 + 1e-9)))
    out = np.empty(count)
    for k in range(1, count + 1):
        out[k - 1] = scale * abs(np.dot(weighted, np.exp(-2j * np.pi * k * f0 * t)))
    return out


def thd_db(amplitudes: np.ndarray) -> float:
    """The partials above the first against the first, in dB (-300 when there are none)."""
    a = np.asarray(amplitudes, dtype=np.float64)
    if len(a) == 0 or a[0] <= 0.0:
        raise ValueError("no fundamental")
    rest = float(np.sum(a[1:] ** 2))
    return float(10.0 * np.log10(rest / a[0] ** 2)) if rest > 0.0 else -300.0


def tone_window(hz: float, sr: float, periods: float = 4.0) -> np.ndarray:
    """The Hann window `periods` periods of `hz` long that tone_envelope smooths with (summing to 1)."""
    length = max(3, int(round(periods * sr / hz)))
    window = np.hanning(length + 2)[1:-1]
    return window / window.sum()


def tone_envelope(signal: np.ndarray, sr: int, hz: float, periods: float = 4.0) -> np.ndarray:
    """The amplitude of the tone at `hz`, sample by sample.

    The signal is mixed down by `hz` and smoothed by a Hann window `periods`
    periods long: what lies at twice the frequency (the other half of the
    tone) is eight bins of that window away and 62 dB down, so the envelope
    ripples by less than a hundredth of a dB, and it follows changes down to
    about a period. The first and last half window are not the signal's.
    """
    x = np.asarray(signal, dtype=np.float64)
    t = np.arange(len(x)) / float(sr)
    mixed = x * np.exp(-2j * np.pi * hz * t)
    return 2.0 * np.abs(np.convolve(mixed, tone_window(hz, sr, periods), mode="same"))


def deepest_dip_db(envelope: np.ndarray) -> tuple[float, int]:
    """How far the envelope falls below the highest it had reached before, in dB, and where."""
    e = np.maximum(np.asarray(envelope, dtype=np.float64), 1e-30)
    if len(e) == 0:
        raise ValueError("no envelope")
    depth = 20.0 * np.log10(np.maximum.accumulate(e) / e)
    at = int(np.argmax(depth))
    return float(depth[at]), at
