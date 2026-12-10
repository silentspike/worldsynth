"""Courses over time, and how a recording follows them (#541).

The voice's envelopes and its glide are segments of one closed form,

    v(x) = from + (to - from) * S(x),   S(x) = (1 - e^(-c x)) / (1 - e^(-c)),   x = t / T,

a straight line for c = 0 (src/dsp/mod_envelope.zig). What the engine
promises is therefore a course that can be written down for every sample,
and a recording is held against it:

- a pitch, from the zero crossings of a sine: each period's frequency
  against the mean of the course over that very period (no smoothing, no
  lag; a period is 1 to 4 ms here);
- a cutoff, from what a two-pole low-pass at resonance 0 leaves of a sine
  above it: |H| = 1 / (1 + x^2), x = tan(pi f / fs) / tan(pi fc / fs), so the
  level of the sine names the cutoff, 12 dB for every octave it moves;
- a level, from a least-squares fit of the tones at their own frequencies
  (two tones of a chord are told apart exactly).
"""
from __future__ import annotations

import math

import numpy as np

CURVE_C = 5.0              # c of a segment at a curve of 1 (e^-5 at its time, but it arrives)
ATTACK_C = math.log(3.0)   # c of the analog attack: the charge of a capacitor towards 1.5
GLIDE_C = 5.0              # c of the glide at glide_curve 1
LINEAR_C = 1e-4


# ── the closed form ────────────────────────────────────────────────────

def segment(x, c: float):
    """S(x) for x clipped to [0, 1]."""
    x = np.clip(np.asarray(x, dtype=np.float64), 0.0, 1.0)
    if abs(c) < LINEAR_C:
        return x
    return (1.0 - np.exp(-c * x)) / (1.0 - math.exp(-c))


def segment_inverse(y, c: float):
    """The x in [0, 1] at which S(x) = y."""
    y = np.clip(np.asarray(y, dtype=np.float64), 0.0, 1.0)
    if abs(c) < LINEAR_C:
        return y
    return np.clip(-np.log(1.0 - y * (1.0 - math.exp(-c))) / c, 0.0, 1.0)


def envelope(t, attack: float, decay: float, sustain: float, fall_c: float = CURVE_C, attack_c: float = ATTACK_C,
             release: float | None = None, released_at: float | None = None):
    """The envelope of #541 at times `t` (s) after the strike.

    Attack 0 to 1 in `attack` along c = `attack_c` (5 times the attack
    curve; ln 3, the analog charge, by default), decay 1 to `sustain` in
    `decay` along c = `fall_c` (5 times the curve), held; let go at
    `released_at` it goes the rest of the way of a release from full, from
    where it was: x0 = S^-1(1 - v_r), so from a lower level it takes less
    than `release`.
    """
    t = np.asarray(t, dtype=np.float64)
    rising = segment(t / attack, attack_c)
    falling = 1.0 + (sustain - 1.0) * segment((t - attack) / decay, fall_c)
    value = np.where(t < attack, rising, falling)
    value = np.where(t < 0.0, 0.0, value)
    if released_at is not None:
        if release is None:
            raise ValueError("a release needs its time")
        level = float(envelope(released_at, attack, decay, sustain, fall_c, attack_c))
        x0 = float(segment_inverse(1.0 - level, fall_c))
        after = 1.0 - segment(x0 + (t - released_at) / release, fall_c)
        value = np.where(t >= released_at, after, value)
    return value


def release_rest(level: float, release: float, fall_c: float = CURVE_C) -> float:
    """How long a release from `level` lasts: R (1 - S^-1(1 - level))."""
    return release * (1.0 - float(segment_inverse(1.0 - level, fall_c)))


def glide(t, start, end, seconds: float, curve: float = 0.0):
    """A glide from `start` to `end` (semitones) in `seconds`, begun at t = 0; c = 5 curve."""
    t = np.asarray(t, dtype=np.float64)
    if seconds <= 0.0:
        return np.where(t < 0.0, start, end)
    return start + (end - start) * segment(t / seconds, GLIDE_C * curve)


def note_hz(note: float) -> float:
    return 440.0 * 2.0 ** ((note - 69.0) / 12.0)


def cents(hz, reference_hz):
    hz = np.asarray(hz, dtype=np.float64)
    with np.errstate(divide="ignore", invalid="ignore"):
        return 1200.0 * np.log2(hz / reference_hz)


# ── where the sound is ─────────────────────────────────────────────────

def first_sound(signal: np.ndarray, sr: int, floor: float = 1e-6, quiet_s: float = 0.01, after: int = 0) -> int | None:
    """The first sample above `floor` times the loudest that follows `quiet_s` below it.

    Meant for the engine's own capture, which is digitally silent before a
    note: the first sample of a note is found to the sample. On the UR22
    copy, which is aligned to the capture sample for sample, the capture's
    answer is used (it has the converter's noise before the note).
    """
    x = np.abs(np.asarray(signal, dtype=np.float64))
    if len(x) == 0 or after >= len(x):
        return None
    threshold = floor * float(x.max())
    if threshold <= 0.0:
        return None
    loud = np.nonzero(x[after:] > threshold)[0] + after
    if len(loud) == 0:
        return None
    quiet_before = loud - np.concatenate([[after - 1], loud[:-1]]) - 1
    ok = np.nonzero(quiet_before >= max(1, int(quiet_s * sr)))[0]
    return int(loud[ok[0]]) if len(ok) else None


def sound_starts(signal: np.ndarray, sr: int, floor: float = 1e-6, quiet_s: float = 0.01) -> list[int]:
    """Every first sample of a sound that follows `quiet_s` of silence."""
    starts = []
    at = 0
    while True:
        found = first_sound(signal, sr, floor, quiet_s, after=at)
        if found is None:
            return starts
        starts.append(found)
        x = np.abs(np.asarray(signal[found:], dtype=np.float64))
        threshold = floor * float(np.abs(signal).max())
        quiet = np.nonzero(x <= threshold)[0]
        if len(quiet) == 0:
            return starts
        at = found + int(quiet[0])


# ── pitch from the zero crossings ──────────────────────────────────────

def bandpass(signal: np.ndarray, sr: int, low_hz: float, high_hz: float, order: int = 2) -> np.ndarray:
    """Zero phase: what passes keeps its crossings where they are."""
    from scipy.signal import butter, sosfiltfilt
    sos = butter(order, [low_hz, min(high_hz, 0.45 * sr)], btype="bandpass", fs=sr, output="sos")
    return sosfiltfilt(sos, np.asarray(signal, dtype=np.float64))


def crossings(signal: np.ndarray) -> np.ndarray:
    """Upward zero crossings, each placed between its two samples."""
    x = np.asarray(signal, dtype=np.float64)
    at = np.nonzero((x[:-1] <= 0.0) & (x[1:] > 0.0))[0]
    return at + (-x[at]) / (x[at + 1] - x[at])


def periods(signal: np.ndarray, sr: int, band: tuple[float, float] | None = None) -> tuple[np.ndarray, np.ndarray]:
    """The edges of every period (sample positions) and its frequency."""
    x = bandpass(signal, sr, *band) if band else np.asarray(signal, dtype=np.float64)
    edges = crossings(x)
    if len(edges) < 2:
        return edges, np.zeros(0)
    return edges, sr / np.diff(edges)


def period_means(lo: np.ndarray, hi: np.ndarray, course, points: int = 9) -> np.ndarray:
    """The mean of `course(position)` over each span from `lo` to `hi` (Simpson's rule)."""
    u = np.linspace(0.0, 1.0, points)
    at = lo[:, None] + (hi - lo)[:, None] * u[None, :]
    values = np.asarray(course(at), dtype=np.float64)
    weights = np.ones(points)
    weights[1:-1:2] = 4.0
    weights[2:-1:2] = 2.0
    return (values * weights).sum(axis=1) / weights.sum()


NOTHING = {"count": 0, "worst_ct": math.nan, "mean_ct": math.nan, "at_s": math.nan}


def pitch_against(edges: np.ndarray, hz: np.ndarray, sr: int, onset: int, hz_of_t, from_s: float, to_s: float) -> dict:
    """The periods that lie between `from_s` and `to_s` after `onset`, held
    against the course `hz_of_t(seconds after onset)`: cents off, worst and mean.

    Each period is held against the mean of the course over that period, so
    a course that moves fast is compared without a lag. Returns {"count",
    "worst_ct", "mean_ct", "at_s"}; a stretch without a whole period in it
    gives NaN, which scores 0.
    """
    if len(hz) == 0:
        return dict(NOTHING)
    start, stop = (edges[:-1] - onset) / sr, (edges[1:] - onset) / sr
    picked = np.nonzero((start >= from_s) & (stop <= to_s))[0]
    if len(picked) == 0:
        return dict(NOTHING)
    lo, hi = edges[picked], edges[picked + 1]
    expected = period_means(lo, hi, lambda position: hz_of_t((position - onset) / sr))
    off = cents(hz[picked], expected)
    worst = int(np.argmax(np.abs(off)))
    return {"count": int(len(picked)), "worst_ct": float(off[worst]), "mean_ct": float(np.mean(off)),
            "at_s": float((lo[worst] - onset) / sr)}


def crossing_time(edges: np.ndarray, values: np.ndarray, sr: int, level: float, onset: int = 0,
                  after_s: float = 0.0, rising: bool = True) -> float:
    """When a course measured per period (`values` at the middle of each) first passes `level`, in s after `onset`."""
    if len(values) < 2:
        return math.nan
    middle = ((edges[:-1] + edges[1:]) / 2.0 - onset) / sr
    ok = middle >= after_s
    t, v = middle[ok], values[ok]
    for i in range(1, len(v)):
        a, b = v[i - 1], v[i]
        if (rising and a < level <= b) or (not rising and a > level >= b):
            return float(t[i - 1] + (level - a) / (b - a) * (t[i] - t[i - 1]))
    return math.nan


def steady_notes(edges: np.ndarray, hz: np.ndarray, sr: int, min_s: float = 0.06, tol_ct: float = 30.0) -> list[dict]:
    """The notes that sound one after the other, each for `min_s` at least, in order.

    A period belongs to the equal-tempered note nearest to it when it lies
    within `tol_ct`; a run of such periods of one note is a note heard. Two
    notes at once have no run: their sum crosses zero at no steady period.
    The same note twice in a row is one.
    """
    if len(hz) == 0:
        return []
    with np.errstate(divide="ignore", invalid="ignore"):
        midi = 69.0 + 12.0 * np.log2(hz / 440.0)
    nearest = np.round(np.nan_to_num(midi, nan=-1000.0))
    off = (midi - nearest) * 100.0
    ok = np.abs(off) <= tol_ct
    heard: list[dict] = []
    i = 0
    while i < len(hz):
        if not ok[i]:
            i += 1
            continue
        j = i
        while j + 1 < len(hz) and ok[j + 1] and nearest[j + 1] == nearest[i]:
            j += 1
        seconds = (edges[j + 1] - edges[i]) / sr
        if seconds >= min_s:
            run = {"note": int(nearest[i]), "cents": float(np.median(off[i:j + 1])),
                   "from_s": float(edges[i] / sr), "to_s": float(edges[j + 1] / sr)}
            if heard and heard[-1]["note"] == run["note"]:
                heard[-1]["to_s"] = run["to_s"]
            else:
                heard.append(run)
        i = j + 1
    return heard


# ── the level of a tone ────────────────────────────────────────────────

def tone_amplitudes(signal: np.ndarray, sr: int, freqs) -> list[float]:
    """The amplitude of each tone at its frequency, all fitted at once (with an offset)."""
    x = np.asarray(signal, dtype=np.float64)
    t = np.arange(len(x)) / sr
    columns = [np.ones_like(t)]
    for f in freqs:
        columns += [np.cos(2.0 * np.pi * f * t), np.sin(2.0 * np.pi * f * t)]
    coef, *_ = np.linalg.lstsq(np.stack(columns, axis=1), x, rcond=None)
    return [float(math.hypot(coef[1 + 2 * i], coef[2 + 2 * i])) for i in range(len(freqs))]


def refined_hz(signal: np.ndarray, sr: int, near_hz: float, band: tuple[float, float]) -> float:
    """The frequency of the tone near `near_hz` in `band`, to a fraction of a cent (0: none there)."""
    from .pitch import fundamental_hz
    x = bandpass(signal, sr, *band)
    window = np.hanning(len(x))
    spectrum = np.abs(np.fft.rfft(x * window))
    freqs = np.fft.rfftfreq(len(x), 1.0 / sr)
    inside = (freqs >= band[0]) & (freqs <= band[1])
    if not inside.any() or spectrum[inside].max() <= 0.0:
        return 0.0
    coarse = float(freqs[np.argmax(np.where(inside, spectrum, 0.0))])
    found = fundamental_hz(x, sr, coarse, min_share_db=-40.0)
    return float(found["hz"])


def tone_envelope(signal: np.ndarray, sr: int, hz: float) -> tuple[np.ndarray, np.ndarray]:
    """The amplitude of the tone at `hz` over time: mixed down, three moving
    averages of two periods each (zeros on every multiple of half the
    frequency, so the image at twice it is gone). Returns the sample position
    each value stands for and the amplitude; the time resolution is about
    three periods.
    """
    x = np.asarray(signal, dtype=np.float64)
    t = np.arange(len(x)) / sr
    z = x * np.exp(-2j * np.pi * hz * t)
    length = max(2, int(round(2.0 * sr / hz)))
    kernel = np.ones(length) / length
    for _ in range(3):
        z = np.convolve(z, kernel, mode="valid")
    centre = np.arange(len(z)) + 1.5 * (length - 1)
    return centre, 2.0 * np.abs(z)


def period_amplitudes(signal: np.ndarray, edges: np.ndarray) -> np.ndarray:
    """The amplitude of a sine in each period between two upward crossings.

    Each period is fitted as one turn of a sine (sine and cosine at its own
    length, least squares over the samples in it): exact for a sine whose
    level and pitch hold over the period, and the period in which the pitch
    changes is still within a few hundredths of a dB. The magnitude of the
    analytic signal, tried first, rippled by half a dB around a change of
    pitch with an unchanged level.
    """
    x = np.asarray(signal, dtype=np.float64)
    out = np.full(max(len(edges) - 1, 0), np.nan)
    for i in range(len(edges) - 1):
        a, b = edges[i], edges[i + 1]
        n = np.arange(int(math.ceil(a)), int(math.floor(b)) + 1)
        if len(n) < 4:
            continue
        phase = 2.0 * np.pi * (n - a) / (b - a)
        basis = np.stack([np.sin(phase), np.cos(phase)], axis=1)
        coef, *_ = np.linalg.lstsq(basis, x[n], rcond=None)
        out[i] = math.hypot(coef[0], coef[1])
    return out


# ── a cutoff from what a low-pass leaves of a sine ─────────────────────

def svf_lowpass_gain(tone_hz, cutoff_hz, sr: int):
    """|H| of the engine's SVF low-pass at resonance 0 (k = 2: two real poles, no peak)."""
    x = np.tan(np.pi * np.asarray(tone_hz, dtype=np.float64) / sr) / np.tan(
        np.pi * np.minimum(np.asarray(cutoff_hz, dtype=np.float64), 0.499 * sr) / sr)
    return 1.0 / (1.0 + x * x)


def svf_lowpass_cutoff(gain, tone_hz: float, sr: int):
    """The cutoff at which that low-pass passes a sine at `tone_hz` with `gain` (0 < gain < 1)."""
    g = np.clip(np.asarray(gain, dtype=np.float64), 1e-12, 1.0 - 1e-12)
    x = np.sqrt(1.0 / g - 1.0)
    return sr / np.pi * np.arctan(np.tan(np.pi * tone_hz / sr) / x)


def cutoff_against(filtered: np.ndarray, reference_amplitude: float, sr: int, tone_hz: float, onset: int,
                   fc_of_t, from_s: float, to_s: float, usable=(1.5, 13.0)) -> dict:
    """The cutoff a sine at `tone_hz` names through the low-pass at each moment, against the course `fc_of_t`.

    Only where the course puts the sine `usable` times above the cutoff
    (between 3.5 and 45 dB down): there the level moves 9 to 12 dB for each
    octave of the cutoff. Returns the deviation in octaves (worst, mean) and
    how many moments were held against the course.
    """
    centre, amp = tone_envelope(filtered, sr, tone_hz)
    t = (centre - onset) / sr
    pick = (t >= from_s) & (t <= to_s)
    t, amp = t[pick], amp[pick]
    if len(t) == 0 or reference_amplitude <= 0.0:
        return {"count": 0, "worst_oct": math.nan, "mean_oct": math.nan, "at_s": math.nan}
    expected = np.asarray(fc_of_t(t), dtype=np.float64)
    ratio = tone_hz / expected
    use = (ratio >= usable[0]) & (ratio <= usable[1])
    # Decimated to every 0.25 ms: the envelope does not change faster.
    step = max(1, int(0.00025 * sr))
    use[np.arange(len(use)) % step != 0] = False
    if not use.any():
        return {"count": 0, "worst_oct": math.nan, "mean_oct": math.nan, "at_s": math.nan}
    gain = amp[use] / reference_amplitude
    measured = svf_lowpass_cutoff(gain, tone_hz, sr)
    # Where the sine came through whole, the cutoff is far above where it should be.
    measured = np.where(gain >= 1.0 - 1e-9, 0.499 * sr, measured)
    off = np.log2(measured / expected[use])
    worst = int(np.argmax(np.abs(off)))
    return {"count": int(use.sum()), "worst_oct": float(off[worst]), "mean_oct": float(np.mean(off)),
            "at_s": float(t[use][worst])}


# ── clicks ─────────────────────────────────────────────────────────────

def hf_peak_db(signal: np.ndarray, sr: int, start: int, stop: int, hp_hz: float = 6000.0, win_ms: float = 1.0) -> float:
    """The loudest millisecond above `hp_hz` between `start` and `stop`, against the level of the sound there.

    A sine below `hp_hz` puts nothing there; a jump of the wave (a level that
    restarts from zero, a phase that jumps) spreads over all of the
    spectrum. 60 dB under the sound is about the threshold of hearing at the
    level the suites play (transient.BURST_UNDER_SIGNAL_DB).
    """
    from scipy.signal import butter, sosfiltfilt
    x = np.asarray(signal, dtype=np.float64)
    sos = butter(6, hp_hz, btype="high", fs=sr, output="sos")
    high = sosfiltfilt(sos, x)[start:stop]
    body = x[start:stop]
    win = max(1, int(round(sr * win_ms / 1000.0)))
    n = len(high) // win
    if n < 1:
        return math.nan
    rms = np.sqrt(np.mean(high[: n * win].reshape(n, win) ** 2, axis=1))
    level = math.sqrt(float(np.mean(body ** 2)))
    if level <= 0.0:
        return math.nan
    return float(20.0 * math.log10(max(float(rms.max()), 1e-30) / level))
