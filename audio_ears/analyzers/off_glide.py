"""A step in a held note whose pitch glides, or that begins or is let go within the take.

`off_course` reads the middle between the partials of a pitch that stands. A
glide fills it, and so does the end of a note. Here a gliding note is first
brought to a standing pitch, read where its own phase is equally far on, and
the end of a note is held against its own wave, carried on from the periods
before and times the curve of the release; its beginning against the wave
carried back, times the line it rises on.

The phase of a wave with edges stands in its edges, so each is a point of the
way back. A sample left out or doubled would be bent straight with it: the
distance between the edges before and after tells it, and it counts as the step
it leaves in a saw, two peaks a period.

The first and the last 4 periods of a glide are not judged: what leads from
one edge to the next needs edges on both sides.
"""
from __future__ import annotations

import numpy as np

from .off_course import off_course, own_pitch

FINER = 8  # read between the samples this finely


def _finer(x: np.ndarray) -> tuple[np.ndarray, int]:
    """`x` FINER times as dense, its spectrum extended, and the samples put before it. Turned over at its ends: no step."""
    pad = 2048
    y = np.concatenate([2 * x[0] - x[pad:0:-1], x, 2 * x[-1] - x[-2:-pad - 2:-1]])
    s = np.fft.rfft(y)
    return np.fft.irfft(np.concatenate([s, np.zeros(len(y) * FINER // 2 + 1 - len(s))]), len(y) * FINER) * FINER, pad


def _read(fine: np.ndarray, pad: int, at: np.ndarray) -> np.ndarray:
    """The value at samples in between: Lagrange over six of the fine points."""
    p = (np.asarray(at, dtype=np.float64) + pad) * FINER
    i = np.floor(p).astype(int)
    f = p - i
    out = np.zeros(len(p))
    for k in range(-2, 4):
        w = np.ones(len(p))
        for j in range(-2, 4):
            if j != k:
                w *= (f - j) / (k - j)
        out += w * fine[np.clip(i + k, 0, len(fine) - 1)]
    return out


def _turns(x: np.ndarray, sr: int, f0: float) -> tuple[np.ndarray, np.ndarray]:
    """Where each period begins, from the phase of the fundamental: (number, sample)."""
    from scipy.signal import fftconvolve

    n = np.arange(len(x))
    size = int(round(4 * sr / f0)) | 1
    low = np.hanning(size + 2)[1:-1]
    turned = np.pad(x, size, mode="reflect") * np.exp(-2j * np.pi * f0 / sr * (np.arange(len(x) + 2 * size) - size))
    base = fftconvolve(turned, low / low.sum(), "same")[size:-size]
    phase = f0 / sr * n + np.unwrap(np.angle(base)) / (2 * np.pi)
    count = np.arange(int(np.ceil(phase[size])), int(np.floor(phase[-size])) + 1)
    return count, np.interp(count, phase, n)


def _edges_of(shape: np.ndarray) -> np.ndarray:
    """The steepest places of one period, at least a tenth of it apart."""
    per = len(shape)
    steep = (np.roll(shape, -1) - np.roll(shape, 1)) ** 2
    edges: list[int] = []
    for k in np.argsort(-steep):
        if steep[k] < 0.25 * steep.max():
            break
        if all(min((k - e) % per, (e - k) % per) > per // 10 for e in edges):
            edges.append(int(k))
    return np.sort(np.array(edges))


def _jump(where: np.ndarray, edges: int) -> tuple[float, float]:
    """(samples, where) of the largest jump of the phase.

    For each kind of edge a line through the three periods before a gap and one through the three after it: where the
    pitch changes they bend, but meet. Where a sample is missing or doubled they do not.
    """
    worst = (0.0, 0.0)
    for e in range(edges):
        at = where[e::edges][1:-1]
        k = np.arange(2, len(at) - 3)
        off = np.abs(at[k] + (at[k] - at[k - 2]) / 4.0 - at[k + 1] + (at[k + 3] - at[k + 1]) / 4.0)
        if len(off) and off.max() > worst[0]:
            worst = float(off.max()), float(0.5 * (at[k] + at[k + 1])[np.argmax(off)])
    return worst


def straightened(signal: np.ndarray, sr: int, f0: float) -> tuple[np.ndarray, tuple[float, float]]:
    """The wave at the standing pitch `f0`, and the largest jump of its phase (samples, where)."""
    x = np.asarray(signal, dtype=np.float64)
    fine, pad = _finer(x)
    count, at = _turns(x, sr, f0)
    per = int(round(sr / f0)) * 4
    along = np.arange(per) / per
    waves = _read(fine, pad, np.interp((count[:-1, None] + along).ravel(), count, at)).reshape(-1, per)
    edges = _edges_of(np.median(waves, axis=0))
    half = per // 20  # so far to each side an edge is fitted
    knots = (count[:-1, None] + edges / per).ravel()
    where = np.interp(knots, count, at)
    near = np.arange(-half, half + 1) / per
    for _ in range(12):
        spots = np.interp((knots[:, None] + near).ravel(), knots, where)
        cut = _read(fine, pad, spots).reshape(len(knots), -1)
        step = np.zeros(len(knots))
        for e in range(len(edges)):
            part = cut[e::len(edges)]
            total = np.cumsum(np.vstack([np.zeros(part.shape[1]), part]), axis=0)
            k = np.arange(len(part))
            lo, hi = np.maximum(k - 8, 0), np.minimum(k + 9, len(part))
            # The neighbours give the shape: on a glide a partial at the top comes or goes.
            mean = (total[hi] - total[lo]) / (hi - lo)[:, None]
            slope = np.gradient(mean, axis=1) * per
            step[e::len(edges)] = np.sum((part - mean) * slope, 1) / np.sum(slope * slope, 1)
        step[[0, -1]] = 0.0
        step *= np.gradient(where, knots)
        where = where - step
        if np.max(np.abs(step)) < 1e-4:
            break
    length = int((knots[-2] - knots[1]) * sr / f0) - 1
    return _read(fine, pad, np.interp(knots[1] + np.arange(length) * f0 / sr, knots, where)), _jump(where, len(edges))


NOTHING = {"worst": float("inf"), "at_s": 0.0}


def off_glide(signal: np.ndarray, sr: int, f0: float) -> dict:
    """{"worst": the largest step, wrong sample or jump of the phase as a share of the peak, "at_s", "jump": in samples}
    of a held saw or square whose pitch moves by up to a semitone from `f0`. Up to 20 kHz, as off_course."""
    x = np.asarray(signal, dtype=np.float64)
    peak = float(np.max(np.abs(x))) if len(x) else 0.0
    if not 0.0 < peak < np.inf or len(x) < 50 * sr / f0:  # silence, what is no number, too short
        return {**NOTHING, "jump": float("inf")}
    still, (jump, jump_at) = straightened(x, sr, f0)
    clear = int(4 * sr / f0)  # an edge at the end of the take has neighbours on one side only: it lies less exactly
    found = off_course(still[clear:-clear], sr, f0)
    begins = clear + sr / f0  # about: the pitch glides
    worst, at_s = max((found["worst"], found["at_s"] + begins / sr), (found["spike"], found["spike_at_s"] + begins / sr),
                      (2.0 * jump * f0 / sr, jump_at / sr))
    return {"worst": worst, "at_s": at_s, "jump": jump}


def off_ending(signal: np.ndarray, sr: int, f0: float) -> dict:
    """{"worst", "at_s"} of a held note that is let go in the take and silent within some milliseconds.

    Up to 30 ms before the silence it is a held note. The last 50 ms are held against the wave of the eight periods
    before, carried on, times the curve of the release: one up to some sample, from there falling by a fixed factor. Both
    are read in the take. What is left over belongs to neither the note nor its release, and what follows is silence.
    """
    x = np.asarray(signal, dtype=np.float64)
    peak = float(np.max(np.abs(x))) if len(x) else 0.0
    if not 0.0 < peak < np.inf:
        return dict(NOTHING)
    end = int(np.flatnonzero(np.abs(x) > 1e-4 * peak)[-1]) + 1
    tail = end - int(0.05 * sr)
    if tail < int(0.15 * sr):
        return dict(NOTHING)
    period = sr / own_pitch(x[:tail], sr, f0)
    n = np.arange(tail, end)
    back = 1 + np.ceil((n - tail) / period).astype(int)
    found = off_course(x[:tail + int(0.03 * sr)], sr, f0)
    fine, pad = _finer(x)
    wave = np.mean([_read(fine, pad, n - (back + k) * period) for k in range(8)], axis=0)
    cut = x[tail:end]
    ratio = np.divide(cut, wave, out=np.full(len(n), np.nan), where=np.abs(wave) > 0.2 * peak)
    falls = len(n) - 1
    while falls > 0 and not ratio[falls] > 0.97:  # back to the last sample at full height
        falls -= 1
    use = np.flatnonzero((np.arange(len(n)) > falls) & (ratio > 0.03) & (ratio < 0.97))
    if len(use) < 6:  # no release that can be read: cut off, or something sounds after it
        return {**NOTHING, "at_s": end / sr}
    for _ in range(3):
        slope, start = np.polyfit(use, np.log(ratio[use]), 1)
        miss = np.abs(np.log(ratio[use]) - slope * use - start)
        use = use[miss <= max(3 * np.median(miss), 1e-4)]
    off = np.abs(cut - wave * np.exp(np.minimum(slope * np.arange(len(n)) + start, 0.0)))
    at = int(np.argmax(off))
    worst, at_s = max((found["worst"], found["at_s"]), (found["spike"], found["spike_at_s"]), (float(off[at]) / peak, (tail + at) / sr),
                      (float(np.max(np.abs(x[end:]), initial=0.0)) / peak, end / sr))
    return {"worst": worst, "at_s": at_s}


def off_beginning(signal: np.ndarray, sr: int, f0: float, attack_s: float) -> dict:
    """{"worst", "at_s", "start_s"} of a held note that begins in the take, out of silence and from its first sample on.

    The first 0.4 s are held against the wave of the eight periods after them, carried back, times the attack: nothing,
    then a straight line over `attack_s`, then one. Only where the line begins is read in the take, its slope is the one
    that was set and the silence before it is held to it as well: a note that jumps up at its first sample moves the line
    ahead of itself, and the jump stands in what is left. From 0.3 s on it is a held note, whose measure needs the 0.1 s
    before what it judges.
    """
    x = np.asarray(signal, dtype=np.float64)
    peak = float(np.max(np.abs(x))) if len(x) else 0.0
    if not 0.0 < peak < np.inf:
        return {**NOTHING, "start_s": 0.0}
    start = int(np.flatnonzero(np.abs(x) > 1e-4 * peak)[0])
    nothing = {**NOTHING, "at_s": start / sr, "start_s": start / sr}
    held = start + int(0.4 * sr)
    rise = attack_s * sr
    before = start - int(rise) - 1
    if before < 0 or len(x) - held < int(0.3 * sr):
        return nothing
    period = sr / own_pitch(x[held:], sr, f0)
    n = np.arange(before, held)
    on = 1 + np.floor((held - n) / period).astype(int)
    fine, pad = _finer(x)
    wave = np.mean([_read(fine, pad, n + (on + k) * period) for k in range(8)], axis=0)
    cut = x[before:held]
    ratio = np.divide(cut, wave, out=np.full(len(n), np.nan), where=np.abs(wave) > 0.2 * peak)
    use = np.flatnonzero((n >= start) & (n < start + 2 * rise) & (ratio > 0.03) & (ratio < 0.97))
    if len(use) < 6:  # no attack that can be read
        return nothing
    zero = float(np.median(use - ratio[use] * rise))
    off = np.abs(cut - wave * np.clip((np.arange(len(n)) - zero) / rise, 0.0, 1.0))
    at = int(np.argmax(off))
    after = held - int(0.1 * sr)
    found = off_course(x[after:], sr, f0)
    worst, at_s = max((float(off[at]) / peak, (before + at) / sr), (found["worst"], after / sr + found["at_s"]),
                      (found["spike"], after / sr + found["spike_at_s"]))
    return {"worst": worst, "at_s": at_s, "start_s": start / sr}
