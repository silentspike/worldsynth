"""How the centroid of a saw moves while its warp goes from 0 to 1, computed from the shapes of src/dsp/warp.zig, and how far a take lies off that course.

The engine warps the naive saw and band-limits the edges that come out of it (src/dsp/warp_edges.zig): the partials of one
period of the warped shape, up to where hearing ends, are what is heard. Folding makes the centroid fall three or four
times on its way, wherever the folded saw meets itself at its return and the jump is gone; the width of the pulse
makes it rise slowly. Both courses are compared by their form, each over its own mean, so no level and no roll-off of a
path enters. The engine approaches every new amount with a smoother of 20 ms, and so does the course: left out, the sharp
dips lay up to 10 % off, with it 6 %. The steps
lie where they were sent (suites/led_take.py): 2 ms more for each would put a sound without fault 25 % off a way of just
3 s. The one thing taken from the take is where the way lies in it.
"""
from __future__ import annotations

from functools import lru_cache

import numpy as np

HOP_S = 0.1               # one centroid for each piece of this length
MOVED_WITHIN_S = (0.15, 0.3)  # a take begins up to so long after the way, or before it: it is 0.3 s longer
AUDIBLE_HZ = 20000.0
GLIDE_S = 0.020           # the time constant of the engine's smoother of a warp amount (warp_smoothers, engine.zig)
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


def led(sent_s, glide_s: float = GLIDE_S):
    """The amount over the time for a way from 0 to 1 in equal steps, the first at 0, each sent at its time in `sent_s`
    and approached as the engine approaches it."""
    sent = np.asarray(sent_s, dtype=float)[1:]
    at = np.arange(sent[0] - 0.01, sent[-1] + 10 * glide_s, 0.001)
    since = at[:, None] - sent[None, :]
    amounts = np.where(since > 0, 1.0 - np.exp(-np.maximum(since, 0.0) / glide_s), 0.0).mean(axis=1)
    return lambda t: np.interp(t, at, amounts, left=0.0, right=1.0)


def off(centroids: np.ndarray, starts_s: np.ndarray, kind: str, hz: float, sent_s) -> dict:
    """The largest distance of the form of `centroids` from that of the way sent at `sent_s`, as a share of the mean,
    with the way moved in the take to where it fits best."""
    form = np.asarray(centroids, dtype=float) / float(np.mean(centroids))
    way = led(sent_s)
    best = {"off": np.inf}
    for moved in np.arange(-MOVED_WITHIN_S[0], MOVED_WITHIN_S[1] + 1e-9, 0.005):
        course = expected(kind, hz, lambda t: way(t - moved), starts_s)
        distance = np.abs(form - course / course.mean())
        if distance.max() < best["off"]:
            best = {"off": float(distance.max()), "moved_s": float(moved), "at_s": float(starts_s[int(distance.argmax())])}
    return best
