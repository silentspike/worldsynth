"""How the centroid of a saw moves while its warp goes from 0 to 1, computed from the shapes of src/dsp/warp.zig, and how far a take lies off that course.

The engine warps the naive saw and band-limits the edges that come out of it (src/dsp/warp_edges.zig): the partials of one
period of the warped shape, up to where hearing ends, are what is heard. Folding makes the centroid fall three or four
times on its way, wherever the folded saw meets itself at its return and the jump is gone; the width of the pulse
makes it rise slowly. Both courses are compared by their form, each over its own mean, so no level and no roll-off of a
path enters. The one thing taken from the take is when the way began: a recording starts a little after it is asked for.
"""
from __future__ import annotations

from functools import lru_cache

import numpy as np

HOP_S = 0.1               # one centroid for each piece of this length
BEGINS_WITHIN_S = 0.3     # a take is 0.3 s longer than the way
AUDIBLE_HZ = 20000.0
_PERIOD = 1 << 14
_AMOUNTS = np.linspace(0.0, 1.0, 501)


def shape(kind: str, amount: float) -> np.ndarray:
    """One period of the warped naive saw."""
    phase = (np.arange(_PERIOD) + 0.5) / _PERIOD
    if kind == "warp":  # wave_fold: sin(pi k s), k = 5 a; its factor in front does not move a centroid
        k = 5.0 * amount
        return np.sin(np.pi * k * (2.0 * phase - 1.0)) if k > 1e-6 else 2.0 * phase - 1.0
    if kind == "pwm":  # two segments that meet at 0.5 + 0.4 a
        middle = 0.5 + 0.4 * amount
        return 2.0 * np.where(phase < middle, 0.5 * phase / middle, 0.5 + 0.5 * (phase - middle) / (1.0 - middle)) - 1.0
    raise ValueError(f"no course for {kind!r}")


@lru_cache(maxsize=8)
def _centroids(kind: str, hz: float) -> np.ndarray:
    number = np.arange(1, int(AUDIBLE_HZ / hz) + 1)
    out = []
    for amount in _AMOUNTS:
        size = np.abs(np.fft.rfft(shape(kind, amount)))[number]
        out.append(float((size * number).sum() / size.sum()) * hz)
    return np.array(out)


def expected(kind: str, hz: float, amount_at, starts_s: np.ndarray) -> np.ndarray:
    """The centroid over each `HOP_S` from `starts_s` on, for the amount `amount_at` says for a time."""
    within = np.arange(0.002, HOP_S, 0.004)
    amounts = np.clip(amount_at(starts_s[:, None] + within[None, :]), 0.0, 1.0)
    return np.interp(amounts, _AMOUNTS, _centroids(kind, hz)).mean(axis=1)


def in_steps(began_s: float, way_s: float, steps: int):
    """0 to 1 in `steps` steps over `way_s`, from `began_s` on."""
    return lambda t: np.clip(np.floor((t - began_s) * steps / way_s + 1e-6) / steps, 0.0, 1.0)


def off(centroids: np.ndarray, starts_s: np.ndarray, kind: str, hz: float, way_s: float, steps: int) -> dict:
    """The largest distance of the form of `centroids` from that of a whole way, as a share of the mean, at the begin that fits best."""
    form = np.asarray(centroids, dtype=float) / float(np.mean(centroids))
    best = {"off": np.inf}
    for began in np.arange(0.0, BEGINS_WITHIN_S + 1e-9, 0.005):
        course = expected(kind, hz, in_steps(began, way_s, steps), starts_s)
        distance = np.abs(form - course / course.mean())
        if distance.max() < best["off"]:
            best = {"off": float(distance.max()), "began_s": float(began), "at_s": float(starts_s[int(distance.argmax())])}
    return best
