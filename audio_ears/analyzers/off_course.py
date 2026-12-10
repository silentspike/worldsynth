"""A step in a held note that has edges and movement of its own.

A saw has an edge in every period, and a detector of steep samples counts
them. But all a held note has lies at its partials, and what changes it
steadily (a level, a width, a second voice a little off) stays close beside
them. A step does not: it is as strong midway between two partials as at them.
So only the middle between the partials is listened to, by a comb over whole
periods, and what is heard there is told as the size of the step it comes from.

A step that lasts a millisecond or more is heard in the first partials, where
a note may wander a little. One wrong sample is not: a spike of a hundredth of
the peak reads 0.16 % there. It is as strong at every frequency, so it is
listened for a second time with all the partials (`spike`).

It is blind where the note itself fills the middle: at its beginning and end,
where a control moves in steps that the engine glides over in some
milliseconds, and under a fold or a sync that aliases. What the caller knows of
its take it says, and no figure is given for what cannot be read:
- `beside="voices"`, a voice up to 30 cent beside the note: no spike, the
  middle of the high partials is full (72 %). A step still reads.
- `beside="others"`, any other sound: nothing. A sub an octave below reads
  35 %, a fifth 25 %, noise at -46 dB 0.6 %.
- `moved`, a control led while the note is held: nothing. A width that sets
  off at once reads 1.5 % at C3 and 0.4 % at C4, its spike 29 %.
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


def off_course(signal: np.ndarray, sr: int, f0: float, beside: str = "", moved: bool = False) -> dict:
    """{"worst": the largest step as a share of the peak, "at_s": where, "spike", "spike_at_s": the same for one wrong
    sample}. For a held note of `f0`, its own pitch standing. A reading that does not apply is None, and "why" says why."""
    if beside not in ("", "voices", "others"):
        raise ValueError(f"beside: {beside!r}")
    if moved or beside == "others":
        return {"worst": None, "at_s": None, "spike": None, "spike_at_s": None,
                "why": "a control moves under the note" if moved else "something else sounds beside the note"}
    x = np.asarray(signal, dtype=np.float64)
    peak = float(np.max(np.abs(x))) if len(x) else 0.0
    if not 0.0 < peak < np.inf or len(x) < 4 * HALF * sr / f0:  # silence, what is no number, too short
        return {"worst": float("inf"), "at_s": 0.0, "spike": float("inf"), "spike_at_s": 0.0, "why": ""}
    period = sr / own_pitch(x, sr, f0)
    size = len(x) + int((4 * HALF + 4) * period) + 1024
    per_sample = np.fft.rfftfreq(size)
    middle = sum(c * np.exp(-2j * np.pi * per_sample * period * (m - HALF)) for m, c in enumerate(_comb())).real
    lo, hi = int(HALF * period) + 64, len(x) - int(HALF * period) - 64  # clear of the ends of the take

    def largest(top: float, unit: np.ndarray) -> tuple[float, float]:
        """What is heard in the middle up to `top` cycles a sample, in shares of what `unit` is heard as, and where."""
        open_to = np.clip((1.25 * top - per_sample) / (0.25 * top), 0.0, 1.0)
        through = middle * (0.5 - 0.5 * np.cos(np.pi * open_to))
        heard, one = (np.abs(np.fft.irfft(np.fft.rfft(y, size) * through, size)) for y in (x, unit))
        at = int(np.argmax(heard[lo:hi])) + lo
        return float(heard[at] / np.max(one)) / peak, at / sr

    # A step of one that rings out in a millisecond or two, as a filter lets it, and one wrong sample: each its own unit.
    step, sample = np.zeros(size), np.zeros(size)
    step[size // 2:size // 2 + sr // 120] = np.exp(-np.arange(sr // 120) / (sr / 1200))
    sample[size // 2] = 1.0
    worst, at_s = largest(PARTIALS / period, step)
    if beside:
        return {"worst": worst, "at_s": at_s, "spike": None, "spike_at_s": None, "why": "a second voice beside the note"}
    spike, spike_at_s = largest(16000.0 / sr, sample)
    return {"worst": worst, "at_s": at_s, "spike": spike, "spike_at_s": spike_at_s, "why": ""}


def off_stairs(signal: np.ndarray, sr: int, f0: float, stairs: float) -> dict:
    """{"worst", "at_s"} of a held note whose phase is held on `stairs` steps a period (the quantize warp).

    Its edges are wanted and fall on whole samples, so they wander by a sample from one period to the next, and a comb
    over whole periods reads that as a step (60 % of the peak at 54.4 stairs on C4). But every sample lies at the height
    of its stair: the largest distance from it, as a share of the peak, is what went wrong. The stair beside it counts
    only within a sample of their edge: in the middle of a stair its height is a fault like any other.
    """
    x = np.asarray(signal, dtype=np.float64)
    peak = float(np.max(np.abs(x))) if len(x) else 0.0
    if not 0.0 < peak < np.inf or len(x) < 4 * HALF * sr / f0:  # silence, what is no number, too short
        return {"worst": float("inf"), "at_s": 0.0}
    count = int(np.ceil(stairs))
    turn = np.arange(len(x)) * own_pitch(x, sr, f0) / sr

    def stair_of(phase: np.ndarray) -> np.ndarray:
        return np.minimum((phase * stairs).astype(int), count - 1)

    def heights(x: np.ndarray, stair: np.ndarray) -> np.ndarray:
        """The median of the samples of each stair: one fault does not move it."""
        ends = np.cumsum(np.bincount(stair, minlength=count))
        parts = np.split(x[np.argsort(stair, kind="stable")], ends[:-1])
        return np.array([np.median(part) if len(part) else np.inf for part in parts])

    def apart(start: float, upto: int) -> float:
        stair = stair_of((turn[:upto] + start) % 1.0)
        return float(np.mean(np.abs(x[:upto] - heights(x[:upto], stair)[stair])))

    # Where a period begins, there the samples of a stair are alike. A beginning some whole stairs off is wrong at the last,
    # shorter one alone: a quarter of a second in sixteenths of a stair tells them apart (quarters of a stair do not).
    start = min(np.arange(0.0, 1.0, 1.0 / (16 * stairs)), key=lambda s: apart(s, sr // 4))
    step = 1.0 / (32 * stairs)
    start = min(start + np.arange(-2, 3) * step, key=lambda s: apart(s, len(x)))
    while step * sr / f0 > 0.25:  # a long stair: to a part of a sample, which is what an edge is allowed
        step /= 2
        start = min(start + np.arange(-1, 2) * step, key=lambda s: apart(s, len(x)))
    phase = (turn + start) % 1.0
    stair = stair_of(phase)
    height = heights(x, stair)
    off, sample = np.abs(x - height[stair]), f0 / sr
    before, after = phase - stair / stairs <= sample, np.minimum((stair + 1) / stairs, 1.0) - phase <= sample
    off = np.where(before, np.minimum(off, np.abs(x - height[stair - 1])), off)
    off = np.where(after, np.minimum(off, np.abs(x - height[(stair + 1) % count])), off)
    at = int(np.argmax(off))
    return {"worst": float(off[at]) / peak, "at_s": at / sr}
