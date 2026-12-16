"""How a room rings: the decay of each octave, the lines that stand out of its tail, how far apart its two sides are, and what is left when it has died away.

A decay is read the way rooms are measured (ISO 3382): the octave band
integrated backwards from its end (Schroeder), a straight line through the
part from 5 to 35 dB down, taken on to 60 dB. What the band holds of the
floor of the path is taken off first, and the part of the tail that sinks
into that floor is added from the slope of what came before (after
Lundeby), so that a noisier path does not read as a longer decay.

The lines of a tail are judged against what a colourless tail does by
chance: an exponentially decaying noise has peaks in its spectrum too, and
how high they reach follows from how often the spectrum was averaged.

`jot_t60_hz` and `model_band_t60` are the other side: what a feedback
delay network with Jot's losses should ring for, and what the measurement
reads from such a tail in an octave band.
"""
from __future__ import annotations

import math
from typing import Callable, Sequence

import numpy as np
from scipy.signal import butter, get_window, sosfilt, sosfreqz, welch
from scipy.stats import chi2, f as f_dist

OCTAVES_HZ = (125.0, 250.0, 500.0, 1000.0, 2000.0, 4000.0, 8000.0)
# 60 dB of power as a rate of e: a power that falls 60 dB in T60 falls as exp(-LN_MILLION t / T60).
LN_MILLION = math.log(1e6)
_TINY = 1e-300


def octave_sos(centre_hz: float, sr: int, order: int = 3) -> np.ndarray:
    """An octave band-pass: Butterworth of `order` at each edge, the edges half an octave either way of the centre."""
    low = centre_hz / math.sqrt(2.0)
    high = min(centre_hz * math.sqrt(2.0), 0.45 * sr)
    return butter(order, [low, high], btype="bandpass", fs=sr, output="sos")


def octave_band(signal: np.ndarray, sr: int, centre_hz: float) -> np.ndarray:
    """`signal` through the octave band at `centre_hz`, forwards only: a decay is not smeared back in time."""
    return sosfilt(octave_sos(centre_hz, sr), np.asarray(signal, dtype=np.float64))


def _no_decay(reason: str, range_db: float = math.nan) -> dict:
    return {"t60_s": math.nan, "t20_s": math.nan, "curvature_pct": math.nan, "range_db": range_db,
            "r": math.nan, "reason": reason}


def _one_decay(p: np.ndarray, sr: int, start: int, stop: int, floor: float, block: int,
               peak_within: int) -> tuple[np.ndarray | None, float, str]:
    """The backward integral of one decay from its peak, the part beyond the cut added; its range above the floor; why there is none."""
    blocks = (stop - start) // block
    if blocks < 8:
        return None, math.nan, "the recording ends before the decay does"
    env = p[start:start + blocks * block].reshape(blocks, block).mean(axis=1)
    peak_b = int(np.argmax(env[:max(1, min(blocks, peak_within))]))
    peak = float(env[peak_b])
    if peak <= 0.0:
        return None, math.nan, "the band is silent"
    range_db = 300.0 if floor <= 0.0 else 10.0 * math.log10(peak / floor)
    # Where the tail sinks into the floor: 10 dB above it (Lundeby), over five blocks.
    end_b = blocks
    if floor > 0.0:
        smooth = np.convolve(env, np.ones(5) / 5.0, mode="same")
        below = np.nonzero(smooth[peak_b:] < 10.0 * floor)[0]
        if len(below):
            end_b = peak_b + int(below[0])
    if end_b - peak_b < 8:
        return None, range_db, f"the band falls into its floor at once ({range_db:.1f} dB above it)"
    # The slope of the last part above the cut: what lies beyond the cut decays so on.
    first_b = max(peak_b + 1, end_b - max(5, int(0.4 * (end_b - peak_b))))
    tail = np.maximum(env[first_b:end_b] - floor, _TINY)
    t_b = (np.arange(first_b, end_b) + 0.5) * block / sr
    slope, offset = np.polyfit(t_b, 10.0 * np.log10(tail), 1)
    if not slope < 0.0:
        return None, range_db, "the band does not decay"
    cut_t = end_b * block / sr
    cut_power = 10.0 ** ((slope * cut_t + offset) / 10.0)
    beyond = cut_power * (-10.0 / (slope * math.log(10.0))) * sr
    s0, s1 = start + peak_b * block, start + end_b * block
    edc = np.cumsum((p[s0:s1] - floor)[::-1])[::-1] + beyond
    return np.maximum(edc, _TINY), range_db, ""


def _line_through(edc_db: np.ndarray, sr: int, lead_db: float, span_db: float, step: int) -> tuple[float, float] | None:
    """Slope (dB/s) and correlation of the straight line through the curve from `lead_db` to `lead_db + span_db` down."""
    picked = np.nonzero((edc_db <= -lead_db) & (edc_db >= -(lead_db + span_db)))[0]
    if len(picked) == 0 or edc_db[picked[-1]] > -(lead_db + span_db) + 0.5 or edc_db.min() > -(lead_db + span_db):
        return None
    picked = picked[::step]
    if len(picked) < 3:
        return None
    t = picked / sr
    slope = float(np.polyfit(t, edc_db[picked], 1)[0])
    r = float(abs(np.corrcoef(t, edc_db[picked])[0, 1]))
    return slope, r


def decay_time(power: np.ndarray, sr: int, starts: int | Sequence[int], *, floor_power: float = 0.0,
               lead_db: float = 5.0, span_db: float = 30.0, block_s: float = 0.01,
               peak_within_s: float = 0.25) -> dict:
    """The decay time of one band from the power of its samples (the square of the band, or its sum over the channels).

    Each of `starts` begins a decay, which runs to the next one or to the
    end; it is taken from where the power, in blocks of `block_s`, is
    highest within `peak_within_s` of its start. `floor_power` is the mean
    power the band holds with nothing playing (from before the sound): it
    is taken off. The backward integrals of the decays are summed (ISO
    3382-2 averages decays so) and a straight line is laid through the sum
    from `lead_db` to `lead_db + span_db` down (T30 for 5 and 30), another
    from 5 to 25 dB (T20) for the curvature, `100 (T30 / T20 - 1)` per cent:
    0 for one exponential, above 10 for a decay that is not straight (ISO
    3382-2). Returns `t60_s`, `t20_s`, `curvature_pct`, `range_db` (how far
    the band stands above its floor at its peak, the least over the decays),
    `r` (correlation of the line) and `reason` (empty, or why there is no value).
    """
    p = np.asarray(power, dtype=np.float64)
    starts = [int(starts)] if np.ndim(starts) == 0 else [int(s) for s in starts]
    block = max(1, int(round(block_s * sr)))
    floor = max(float(floor_power), 0.0)
    curves, ranges = [], []
    needed = lead_db + span_db + 10.0
    for i, start in enumerate(starts):
        stop = starts[i + 1] if i + 1 < len(starts) else len(p)
        curve, range_db, reason = _one_decay(p, sr, start, stop, floor, block, int(round(peak_within_s / block_s)))
        if curve is None:
            if math.isfinite(range_db) and range_db < needed:
                reason = f"the band stands {range_db:.1f} dB above its floor, T{span_db:g} needs {needed:g}"
            return _no_decay(reason, range_db)
        curves.append(curve)
        ranges.append(range_db)
    range_db = float(min(ranges))
    if range_db < needed:
        return _no_decay(f"the band stands {range_db:.1f} dB above its floor, T{span_db:g} needs {needed:g}", range_db)
    length = min(len(c) for c in curves)
    edc = np.sum([c[:length] for c in curves], axis=0)
    edc_db = 10.0 * np.log10(edc / edc[0])
    # A point every eighth of a block: the line has points enough for a decay of 30 dB in 30 ms.
    step = max(1, block // 8)
    t30 = _line_through(edc_db, sr, lead_db, span_db, step)
    t20 = _line_through(edc_db, sr, 5.0, 20.0, step)
    if t30 is None:
        return _no_decay(f"the decay does not reach {lead_db + span_db:g} dB down before the recording or the floor ends it",
                         range_db)
    t60 = -60.0 / t30[0]
    t20_s = -60.0 / t20[0] if t20 is not None else math.nan
    return {"t60_s": t60, "t20_s": t20_s, "curvature_pct": 100.0 * (t60 / t20_s - 1.0),
            "range_db": range_db, "r": t30[1], "reason": ""}


SHELF_FLOOR = 1.0e-6     # reverb_fdn.zig: MIN_SHELF_GAIN


def jot_t60_hz(freq_hz, lengths: Sequence[float], decay_s: float, hf_ratio: float, corner_hz: float, sr: int,
               *, gain_cap: float | None = None) -> np.ndarray:
    """The decay time at each frequency of a feedback delay network whose lines lose as Jot has them.

    A line of d samples has the gain g = 10^(-3 d / (T sr)) (at most
    `gain_cap`) and a second-order shelf (reverb_fdn.zig: shelf_for,
    aim_absorption): gain 1 at DC and G = 10^(-3 d (1 / hf_ratio - 1) / (T sr))
    at Nyquist, a Butterworth pair of poles at w r and one of zeros at w / r,
    r = G^(1/4), bilinear. The middle w is the same for every line, and such
    that the line of mean length has its poles at `corner_hz`. So DC decays in
    T and Nyquist in hf_ratio T in every line, and between the two a line's
    loss is nearly in proportion to its length. A mixing matrix that spreads
    every line over all (Hadamard) has the sound pass every line alike often:
    a frequency loses, a sample, the sum of the lines' losses in one pass over
    the sum of their lengths.

    Until 2026-11-26 the shelf was of first order with its pole at
    `corner_hz` in every line, (G s + w) / (s + w): deep, it lost a quarter
    of a dB a pass two octaves below its corner whatever the line's length.
    """
    f = np.atleast_1d(np.asarray(freq_hz, dtype=np.float64))
    d = np.asarray(lengths, dtype=np.float64)
    total = float(decay_s) * sr
    gain_db = 60.0 * d / total
    if gain_cap is not None:
        gain_db = np.maximum(gain_db, -20.0 * math.log10(gain_cap))
    extra = (1.0 / float(hf_ratio) - 1.0) / total
    r = np.maximum(10.0 ** (-3.0 * d * extra), SHELF_FLOOR) ** 0.25
    mean_r = max(10.0 ** (-3.0 * float(d.mean()) * extra), SHELF_FLOOR) ** 0.25
    mid_k = math.tan(math.pi * corner_hz / sr) / mean_r
    # At half the rate the tangent has no end; there the shelf is at its depth.
    omega = np.minimum(np.tan(math.pi * np.clip(f, 0.0, 0.5 * sr) / sr), 1.0e6)[:, None]
    shelf_db = 10.0 * np.log10((1.0 + (omega / (mid_k * r[None, :])) ** 4) / (1.0 + (omega * r[None, :] / mid_k) ** 4))
    loss_per_sample = (gain_db[None, :] + shelf_db).sum(axis=1) / d.sum()
    return 60.0 / (loss_per_sample * sr)


def model_band_fall_db(t60_before: Callable[[np.ndarray], np.ndarray], t60_after: Callable[[np.ndarray], np.ndarray],
                       turn_s: float, first_s: tuple[float, float], second_s: tuple[float, float], centre_hz: float,
                       sr: int, *, tilt_db_per_octave: float = -3.0) -> float:
    """By how many dB the octave band at `centre_hz` stands lower in `second_s` than in `first_s` (mean power, seconds from
    the start of the tail), in a tail whose frequencies decay in `t60_before(f)` until `turn_s` and in `t60_after(f)` from
    then on. Weighted as in `model_band_t60`; negative is a fall."""
    f = np.geomspace(centre_hz / 16.0, min(centre_hz * 16.0, 0.4999 * sr), 1500)
    _, h = sosfreqz(octave_sos(centre_hz, sr), worN=f, fs=sr)
    weight = np.abs(h) ** 2 * (f / centre_hz) ** (tilt_db_per_octave / (10.0 * math.log10(2.0)) + 1.0)
    before, after = (LN_MILLION / np.asarray(t60(f), dtype=np.float64) for t60 in (t60_before, t60_after))

    def mean_power(window: tuple[float, float]) -> float:
        t = np.linspace(*window, 50)
        return float(np.mean(weight @ np.exp(-np.outer(before, np.minimum(t, turn_s))
                                             - np.outer(after, np.maximum(t - turn_s, 0.0)))))

    return 10.0 * math.log10(max(mean_power(second_s), _TINY) / mean_power(first_s))


def model_band_t60(t60_hz: Callable[[np.ndarray], np.ndarray], centre_hz: float, sr: int, *,
                   tilt_db_per_octave: float = -3.0, lead_db: float = 5.0, span_db: float = 30.0) -> float:
    """What `decay_time` reads in the octave band at `centre_hz` from a tail in which each frequency f decays in `t60_hz(f)`.

    Every frequency is its own exponential, weighted by the band filter and
    by the spectrum of what excited the tail (`tilt_db_per_octave`: -3 for
    pink noise, 0 for white); their sum is integrated backwards and read
    between the same points as the measurement. Where the decay time
    changes across the band (the damping), the band reads neither its
    centre nor its mean: the slower frequencies hold the end of the curve.
    """
    f = np.geomspace(centre_hz / 16.0, min(centre_hz * 16.0, 0.4999 * sr), 1500)
    _, h = sosfreqz(octave_sos(centre_hz, sr), worN=f, fs=sr)
    # On a logarithmic axis a step holds the density times f.
    weight = np.abs(h) ** 2 * (f / centre_hz) ** (tilt_db_per_octave / (10.0 * math.log10(2.0)) + 1.0)
    keep = weight > 1e-9 * weight.max()
    f, weight = f[keep], weight[keep]
    t60 = np.asarray(t60_hz(f), dtype=np.float64)
    rate = LN_MILLION / t60
    longest = float(t60.max())
    t = np.linspace(0.0, 1.5 * longest * (lead_db + span_db + 10.0) / 60.0, 1500)
    edc = (weight / rate) @ np.exp(-np.outer(rate, t))
    edc_db = 10.0 * np.log10(np.maximum(edc, _TINY) / edc[0])
    picked = (edc_db <= -lead_db) & (edc_db >= -(lead_db + span_db))
    return float(-60.0 / np.polyfit(t[picked], edc_db[picked], 1)[0])


def welch_dof(nperseg: int, hop: int, segments: int) -> float:
    """Degrees of freedom of a Welch average of `segments` Hann-windowed periodograms `hop` apart (Welch 1967).

    One periodogram bin of a noise is exponential (relative variance 1, two
    degrees of freedom); the average of overlapping ones has the relative
    variance (1 + 2 sum_j (1 - j/K) c_j^2) / K, c_j the overlap of the
    window with itself j hops on. The degrees of freedom are two over it.
    """
    window = get_window("hann", nperseg)
    energy = float(np.dot(window, window))
    variance = 1.0
    j = 1
    while j < segments and j * hop < nperseg:
        overlap = float(np.dot(window[:nperseg - j * hop], window[j * hop:])) / energy
        variance += 2.0 * (1.0 - j / segments) * overlap * overlap
        j += 1
    return 2.0 * segments / variance


def flatten_decay(signal: np.ndarray, sr: int, block_s: float = 0.05) -> np.ndarray:
    """`signal` with its decay taken out: divided by a smooth curve through its level (a parabola in dB over time).

    So that every part of a tail weighs alike in an average. The curve is
    smooth on purpose: one that followed the level from block to block
    would take out the beats of the modes as well, which are what a
    spectrum of the tail is to show.
    """
    x = np.asarray(signal, dtype=np.float64)
    block = max(1, int(block_s * sr))
    blocks = len(x) // block
    if blocks < 4:
        raise ValueError("a tail of fewer than four blocks has no level to follow")
    level = 10.0 * np.log10(np.mean(x[:blocks * block].reshape(blocks, block) ** 2, axis=1) + _TINY)
    centres = (np.arange(blocks) + 0.5) * block / sr
    curve = np.polyval(np.polyfit(centres, level, 2), np.arange(len(x)) / sr)
    return x * 10.0 ** (-curve / 20.0)


def lines_over_envelope(signal: np.ndarray, sr: int, *, f_lo: float = 300.0, f_hi: float = 10000.0,
                        nperseg: int = 4096, smooth_octaves: float = 1.0 / 3.0, min_bins: int = 15,
                        false_alarm: float = 0.01) -> dict:
    """The narrow lines of a tail: each bin of its Welch spectrum against the median of its neighbours.

    The tail is flattened in time first (`flatten_decay`), so the segments
    of the average weigh alike and the degrees of freedom are theirs
    (`welch_dof`). The neighbours of a bin are those within
    `smooth_octaves` around it, at least `min_bins`. A colourless tail
    (noise with a smooth spectrum) has each bin over its neighbours' median
    distributed as F(dof, m), m the degrees of freedom of the median
    (2/pi of an average over its independent bins, one in 1.5 for Hann);
    `chance_db` is the height the strongest of the independent bins in the
    range passes in `false_alarm` of all tails by chance. Returns
    `strongest_db` (the highest bin over its neighbours), `at_hz`, `dof`,
    `segments`, `bins` (independent bins in the range), `chance_db`.
    """
    flat = flatten_decay(signal, sr)
    hop = nperseg // 2
    segments = 1 + (len(flat) - nperseg) // hop
    if segments < 8:
        raise ValueError(f"a tail of {len(flat) / sr:.2f} s gives {segments} segments of {nperseg}: too few to average")
    freqs, psd = welch(flat, fs=sr, window="hann", nperseg=nperseg, noverlap=nperseg - hop,
                       detrend=False, scaling="density")
    level = 10.0 * np.log10(psd + _TINY)
    df = sr / nperseg
    dof = welch_dof(nperseg, hop, segments)
    inside = np.nonzero((freqs >= f_lo) & (freqs <= f_hi))[0]
    widen = 2.0 ** (smooth_octaves / 2.0) - 1.0
    excess = np.empty(len(inside))
    narrowest = len(freqs)
    for n, i in enumerate(inside):
        half = max(min_bins // 2, int(round(freqs[i] * widen / df)))
        lo, hi = max(0, i - half), min(len(freqs), i + half + 1)
        narrowest = min(narrowest, hi - lo)
        excess[n] = level[i] - float(np.median(level[lo:hi]))
    # The median of chi^2/dof sits below 1: the envelope is lifted by as much.
    excess += 10.0 * math.log10(chi2.median(dof) / dof)
    median_dof = dof * (2.0 / math.pi) * narrowest / 1.5
    bins = (f_hi - f_lo) / (1.5 * df)
    chance = 10.0 * math.log10(f_dist.ppf(1.0 - false_alarm / bins, dof, median_dof))
    best = int(np.argmax(excess))
    return {"strongest_db": float(excess[best]), "at_hz": float(freqs[inside[best]]), "dof": float(dof),
            "segments": int(segments), "bins": float(bins), "chance_db": float(chance),
            "excess_db": excess, "freqs_hz": freqs[inside]}


def response_from(dry: np.ndarray, wet: np.ndarray, sr: int, *, floor: float = 1.0e-3,
                  smooth_octaves: float = 1.0 / 3.0) -> np.ndarray:
    """What a system answers a single sample with, from a short sound and what the system made of it.

    `wet` is `dry` through the system, and holds nothing else. Its spectrum
    over the spectrum of `dry` is the system's; where `dry` has next to
    nothing against the frequencies around it (`floor` of their mean over
    `smooth_octaves`), there is nothing to divide by and the response is
    left smaller instead of made of noise. The response is as long as `wet`
    and starts where `dry` starts in `wet`'s time (sample 0 of both).

    A tail has to be read from this and not from the tail of noise itself:
    a room rings at its modes, each as loud as the noise happened to be at
    its frequency, and the strongest of a few modes in a band stands 5 to 7
    dB over its neighbours by chance alone, whatever the room (six runs of
    noise through the engine's hall, 2026-11-26).
    """
    dry = np.asarray(dry, dtype=np.float64)
    wet = np.asarray(wet, dtype=np.float64)
    n = 1 << int(math.ceil(math.log2(len(dry) + len(wet))))
    d = np.fft.rfft(dry, n)
    w = np.fft.rfft(wet, n)
    power = np.abs(d) ** 2
    if not np.any(power > 0.0):
        raise ValueError("no response from silence: the dry sound is empty")
    total = np.concatenate(([0.0], np.cumsum(power)))
    bins = np.arange(len(power))
    reach = 2.0 ** (smooth_octaves / 2.0)
    low = np.clip(np.minimum(np.floor(bins / reach), bins - 8), 0, len(power) - 1).astype(int)
    high = np.clip(np.maximum(np.ceil(bins * reach), bins + 8), 0, len(power) - 1).astype(int)
    around = (total[high + 1] - total[low]) / (high + 1 - low)
    return np.fft.irfft(w * np.conj(d) / (power + floor * around + _TINY), n)[:len(wet)]


def channel_correlation(left: np.ndarray, right: np.ndarray, sr: int, max_lag_s: float = 0.001) -> dict:
    """How alike the two sides are: their normalised cross-correlation.

    `at_zero` is signed: below zero the sides cancel each other in the mono
    sum, at -1 completely. `iacc` is its largest magnitude within
    `max_lag_s` either way (the IACC of room acoustics): sides that are one
    sound a little later on one side are alike, whatever they read at zero.
    A positive `lag_ms` has the right later than the left.
    """
    l = np.asarray(left, dtype=np.float64)
    r = np.asarray(right, dtype=np.float64)
    n = min(len(l), len(r))
    l, r = l[:n] - l[:n].mean(), r[:n] - r[:n].mean()
    norm = math.sqrt(float(np.dot(l, l)) * float(np.dot(r, r)))
    if norm == 0.0:
        return {"at_zero": math.nan, "iacc": math.nan, "lag_ms": math.nan}
    reach = int(round(max_lag_s * sr))
    lags = np.arange(-reach, reach + 1)
    values = np.array([np.dot(l[:n - k], r[k:]) if k >= 0 else np.dot(l[-k:], r[:n + k]) for k in lags]) / norm
    best = int(np.argmax(np.abs(values)))
    return {"at_zero": float(values[reach]), "iacc": float(abs(values[best])), "lag_ms": float(lags[best] / sr * 1000.0)}


def mono_loss_db(left: np.ndarray, right: np.ndarray) -> float:
    """By how much the mono sum is weaker than the two sides: 10 log10((L^2 + R^2) / (L + R)^2), summed over the samples.

    0 dB for sides that do not correlate, 3 dB at a correlation of -0.5,
    300 when they cancel; below 0 the sum is louder (correlated sides).
    """
    l = np.asarray(left, dtype=np.float64)
    r = np.asarray(right, dtype=np.float64)
    sides = float(np.dot(l, l) + np.dot(r, r))
    if sides == 0.0:
        return math.nan
    mono = float(np.dot(l + r, l + r))
    return 300.0 if mono <= sides * 1e-30 else 10.0 * math.log10(sides / mono)


def band_level_db(signal: np.ndarray, sr: int, low_hz: float = 20.0, high_hz: float = 20000.0) -> float:
    """The level of the part of `signal` between `low_hz` and `high_hz`: RMS in dB re full scale (a full-scale sine is -3.01).

    The energy of those bins of its spectrum (Parseval), a level and not a
    density per hertz: white noise of RMS s reads 20 log10 s less the share
    of the band outside. -300 for silence.
    """
    x = np.asarray(signal, dtype=np.float64)
    n = len(x)
    if n == 0:
        return -300.0
    spectrum = np.fft.rfft(x)
    freqs = np.fft.rfftfreq(n, 1.0 / sr)
    # One-sided: every bin stands for two, but DC and (for an even length) Nyquist.
    weight = np.full(len(freqs), 2.0)
    weight[0] = 1.0
    if n % 2 == 0:
        weight[-1] = 1.0
    inside = (freqs >= low_hz) & (freqs <= high_hz)
    mean_square = float(np.sum(weight[inside] * np.abs(spectrum[inside]) ** 2)) / (n * n)
    return 10.0 * math.log10(mean_square) if mean_square > 1e-30 else -300.0
