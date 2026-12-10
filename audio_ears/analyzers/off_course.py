"""A step in a held note that has edges and movement of its own.

A saw has an edge in every period, and a detector of steep samples counts
them. But all a held note has lies at its partials, and what changes it
steadily (a level, a width, a second voice a little off) stays close beside
them. A step does not: it is as strong midway between two partials as at them.
So only the middle between the partials is listened to, by a comb over whole
periods, and what is heard there is told as the size of the step it comes from.

It is blind where the note itself fills the middle: at its beginning and end,
where a control moves in steps that the engine glides over in some
milliseconds, and under a fold or a sync that aliases.
"""
from __future__ import annotations

from functools import lru_cache

import numpy as np

HALF = 8              # periods to each side of the one that is asked about
STOP, GO = 0.15, 0.3  # of the way from one partial to the next: silent up to here, open from there
PARTIALS = 8          # so many of them: above, a partial of a note 30 cent off has wandered into the middle


@lru_cache(maxsize=1)
def _comb() -> np.ndarray:
    from scipy.signal import remez

    return remez(2 * HALF + 1, [0, STOP, GO, 0.5], [0, 1], fs=1.0, weight=[30, 1])


def own_pitch(x: np.ndarray, sr: int, f0: float) -> float:
    """The pitch of the fundamental from its phase over the whole take, `f0` a good guess."""
    size = int(round(8 * sr / f0))
    window, t = np.hanning(size), np.arange(size)
    starts = np.arange(0, len(x) - size, size // 4)
    turned = np.array([np.sum(x[a:a + size] * window * np.exp(-2j * np.pi * f0 / sr * (t + a))) for a in starts])
    return f0 + np.polyfit(starts / sr, np.unwrap(np.angle(turned)), 1, w=np.abs(turned))[0] / (2 * np.pi)


def off_course(signal: np.ndarray, sr: int, f0: float) -> dict:
    """{"worst": the largest step as a share of the peak, "at_s": where}. For a held note of `f0`, its own pitch standing."""
    x = np.asarray(signal, dtype=np.float64)
    peak = float(np.max(np.abs(x))) if len(x) else 0.0
    if peak <= 0.0 or len(x) < 4 * HALF * sr / f0:
        return {"worst": float("inf"), "at_s": 0.0}
    period = sr / own_pitch(x, sr, f0)
    size = len(x) + int((4 * HALF + 4) * period) + 1024
    per_sample = np.fft.rfftfreq(size)
    middle = sum(c * np.exp(-2j * np.pi * per_sample * period * (m - HALF)) for m, c in enumerate(_comb())).real
    top = PARTIALS / period
    open_to = np.clip((1.25 * top - per_sample) / (0.25 * top), 0.0, 1.0)
    middle *= 0.5 - 0.5 * np.cos(np.pi * open_to)

    def heard(y: np.ndarray) -> np.ndarray:
        return np.abs(np.fft.irfft(np.fft.rfft(y, size) * middle, size))

    # A step of one that rings out in a millisecond or two, as a filter lets it: what it reads is the unit.
    one = np.zeros(size)
    one[size // 2:size // 2 + sr // 120] = np.exp(-np.arange(sr // 120) / (sr / 1200))
    lo, hi = int(HALF * period) + 64, len(x) - int(HALF * period) - 64  # clear of the ends of the take
    left = heard(x)[lo:hi]
    at = int(np.argmax(left))
    return {"worst": float(left[at] / np.max(heard(one))) / peak, "at_s": (at + lo) / sr}
