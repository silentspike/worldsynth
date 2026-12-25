"""What the engine's output stage has to make of a tone, from the numbers in its code.

src/dsp/effects/output_stage.zig: a soft knee (straight up to KNEE, a tanh
towards CEILING above it) at eight times the sample rate, taken as the mean of
the curve over the line through three samples, weighted as a triangle, with
three taps before it (LIFT_BEFORE) and three behind (LIFT_BEHIND) that put
back what the line and the mean take; the half-band filters of src/dsp/utilities/halfband.zig on the way up and down, the last
one down the low-pass of band_edge.zig; a
limiter behind it that holds the highest sample for HOLD_S, lets it go with
RELEASE_S, comes back up with RISE_S and turns down over the GLIDE samples before a peak; and a line of 32 samples every sound
takes, over which the stage comes in and goes out, in step with its own
output. (Until 2026-11-26 it faded, two lowpasses of FADE_S stepped every
CONTROL_PERIOD samples, in over the signal as it came: `fade_through` and
`blend_dip_db` keep that, as what a blend out of step does to a tone.)

From these the suite knows what a sine must come out as at any drive (its
level, its partials, the peak the limiter sees), how late the stage is at any
pitch, what a blend of the stage's late output with the signal as it is does
to a tone, and how the limiter's gain comes back after a peak. Each number is
the code's, with its line; the model is the promise a measurement is held
against, not a second engine to agree with. What the partials have to be is
the curve alone (`ideal_tone`): with the taps of the code in it the target
once had an error of the code's as its own, 0.11 dB at the third partial of a
C8, and a stage without that error would have failed.
"""
from __future__ import annotations

import math

import numpy as np

from .tones import tone_window

# output_stage.zig:49-71
KNEE = 0.90
CEILING = 0.97
LIMIT = 0.985
HOLD_S = 0.020
RELEASE_S = 0.100
RISE_S = 0.010
GLIDE = 8  # samples
STAY_S = 0.5
CONTROL_PERIOD = 16
FADE_S = 0.002
LIFT_BEFORE = 0.08451
LIFT_BEHIND = 0.08451
# The master volume glides down with two lowpasses of 1 ms, up with two of
# 5 ms, stepped every 16 samples (engine.zig:777-782, MixGlide.next).
VOLUME_DOWN_S = 0.001
VOLUME_UP_S = 0.005
# halfband.zig:53-64: the branch without the extra sample and the one with it.
FIRST = ((0.0333975097963099, 0.2605829610761231, 0.5773502854960716, 0.9084031589410139),
         (0.1262929460688556, 0.4158859017902571, 0.7397073909904142))
SECOND = ((0.0424547041212117, 0.3933198650201083),
          (0.1707398317107691, 0.7457135702044262))
THIRD = ((0.1124846683806254,), (0.5408055370852168,))
# The last filter on the way down (src/dsp/utilities/band_edge.zig SECTIONS, REAL_POLE): half the sum of two
# all-passes, a row a pair of sections, (c1 of each branch), (c2 of each branch); the pole is the first branch's.
EDGE_SECTIONS = (((-0.5234776183764002, -0.6435134489120630), (0.4024553852898198, 0.2057591274492640)),
                 ((-0.3069805940514721, -0.3993006126041627), (0.7709514070178671, 0.6093105544893168)),
                 ((-0.2305240066717360, -0.2523597031835254), (0.9640300381407884, 0.8831778225075975)))
EDGE_POLE = 0.3477700852752590

LIMIT_DB = 20.0 * math.log10(LIMIT)
KNEE_DB = 20.0 * math.log10(KNEE)

# Points of one period the curve's partials are taken from: a period of a
# sine driven 30 dB over the knee still turns its corner over a few dozen.
CURVE_POINTS = 1 << 15


def knee_curve(v):
    """The soft knee (output_stage.zig: curve)."""
    v = np.asarray(v, dtype=np.float64)
    a = np.abs(v)
    width = CEILING - KNEE
    bent = KNEE + width * np.tanh(np.maximum(a - KNEE, 0.0) / width)
    return np.where(a <= KNEE, v, np.copysign(bent, v))


def curve_partials(amplitude: float, points: int = CURVE_POINTS) -> np.ndarray:
    """b[k]: the curve of amplitude * sin(theta) is the sum of b[k] sin(k theta) (b[0] is 0)."""
    theta = 2.0 * np.pi * np.arange(points) / points
    y = knee_curve(float(amplitude) * np.sin(theta))
    return -2.0 * np.fft.rfft(y).imag / points


def halfband_response(coefficients, hz, rate: float):
    """H at `hz` of a half-band filter at `rate`, the higher of its two rates: (A0(z^2) + z^-1 A1(z^2)) / 2.

    Each branch is a chain of allpasses (c + z^-1) / (1 + c z^-1) at the lower
    rate (halfband.zig: chain). Going up, a tone comes out at H (the zeros
    between the samples take half, the two branches give it back); coming
    down, at H as well.
    """
    even, odd = coefficients
    w = 2.0 * np.pi * np.asarray(hz, dtype=np.float64) / rate
    lower = np.exp(-2j * w)

    def branch(cs):
        out = np.ones_like(lower)
        for c in cs:
            out = out * (c + lower) / (1.0 + c * lower)
        return out

    return 0.5 * (branch(even) + np.exp(-1j * w) * branch(odd))


def band_edge_response(hz, rate: float):
    """The low-pass that closes at half the sample rate, run at `rate`, twice that."""
    z = np.exp(-2j * np.pi * np.asarray(hz, dtype=np.float64) / rate)
    branches = [(z - EDGE_POLE) / (1.0 - EDGE_POLE * z), np.ones_like(z)]
    for c1, c2 in EDGE_SECTIONS:
        for k in (0, 1):
            branches[k] = branches[k] * (c2[k] + c1[k] * z + z * z) / (1.0 + c1[k] * z + c2[k] * z * z)
    return 0.5 * (branches[0] + branches[1])


def _lift(a: float, w):
    """Three taps -a, 1 + 2a, -a: their middle one is a sample late."""
    return (1.0 + 2.0 * a - 2.0 * a * np.cos(w)) * np.exp(-1j * w)


def crest_kept(hz: float, rate8: float) -> float:
    """The part of a sine's amplitude the curve sees: the taps before it, and the line between the samples.

    A line between two points of a sine lies under it. Over all the places the samples can have on the
    wave the crest of the lines is, for a sine of w a sample, its amplitude times sinc(hz / rate8)^2 (the
    line through the samples is the sine under a triangle), and the taps lift the sine by 1 + 2a (1 - cos w).
    """
    w = 2.0 * np.pi * hz / rate8
    return float(np.sinc(hz / rate8) ** 2 * (1.0 + 2.0 * LIFT_BEFORE * (1.0 - np.cos(w))))


def _mean_and_taps(hz, rate8: float):
    """The triangle over two steps at eight times the rate and the taps behind it, for what the curve makes."""
    hz = np.asarray(hz, dtype=np.float64)
    w = 2.0 * np.pi * hz / rate8
    return np.sinc(hz / rate8) ** 2 * np.exp(-1j * w) * _lift(LIFT_BEHIND, w)


def _straight(hz, rate8: float):
    """The taps and the mean for a tone the curve leaves straight: the mean of a line weighted as a triangle is
    (x2 + 4 x1 + x) / 6."""
    hz = np.asarray(hz, dtype=np.float64)
    w = 2.0 * np.pi * hz / rate8
    return _lift(LIFT_BEFORE, w) * (4.0 + 2.0 * np.cos(w)) / 6.0 * np.exp(-1j * w) * _lift(LIFT_BEHIND, w)


def stage_response(hz, rate: float = 48000.0):
    """What the stage does to a tone the curve leaves straight: up twice, the mean and the taps, down twice."""
    hz = np.asarray(hz, dtype=np.float64)
    first = halfband_response(FIRST, hz, 2.0 * rate) * band_edge_response(hz, 2.0 * rate)
    second = halfband_response(SECOND, hz, 4.0 * rate)
    third = halfband_response(THIRD, hz, 8.0 * rate)
    return first * second ** 2 * third ** 2 * _straight(hz, 8.0 * rate)


def stage_phase(hz: float, rate: float = 48000.0) -> float:
    """The stage's phase at `hz` in radians (negative: late), followed up from the lowest frequencies."""
    grid = np.linspace(1.0, float(hz), 4096)
    return float(np.unwrap(np.angle(stage_response(grid, rate)))[-1])


def stage_delay_samples(hz: float, rate: float = 48000.0) -> float:
    """How many samples late the curve and its filters are at `hz` (output_stage.zig says 5.8; the limiter's
    look at the wave adds PEAK_AHEAD whole samples, which the line it is blended over shares)."""
    return -stage_phase(hz, rate) / (2.0 * np.pi * hz / rate)


def blend_notch_hz(rate: float = 48000.0, top_hz: float = 20000.0) -> float:
    """The lowest pitch at which the stage is half a period late: there an even blend of it and the signal cancels."""
    grid = np.arange(1.0, top_hz, 1.0)
    phase = np.unwrap(np.angle(stage_response(grid, rate)))
    past = np.nonzero(phase <= -np.pi)[0]
    if len(past) == 0 or past[0] == 0:
        return float("nan")
    i = int(past[0])
    return float(grid[i - 1] + (-np.pi - phase[i - 1]) / (phase[i] - phase[i - 1]) * (grid[i] - grid[i - 1]))


def stage_tone(amplitude: float, hz: float, rate: float = 48000.0) -> dict:
    """A steady sine of `amplitude` at `hz` through the stage.

    The curve's partials, each through the mean and the taps and down the two
    half-band filters, as late as the sine was coming up (harmonic k k times
    that); what lies at or above half the rate is left out (it is down by
    the filters or folds, a few dB at most of what is already small). The
    limiter turns what peaks over LIMIT down by what is over: its held peak
    is that of the wave, between the samples as well (output_stage.zig:
    PEAK_TAPS; until 2026-11-26 the highest sample, which let the wave of a
    high tone peak 0.2 dB over the limit).

    Returns `harmonics` (k), `phasors` (each as amplitude and phase of
    sin(k theta + phase), before the limiter), `partials` (their
    amplitudes), `peak` (what the limiter sees), `gain` (the limiter's), and
    in dB: `curve_db` (the fundamental against the input), `limiter_db` and
    `level_db` (both).
    """
    if amplitude <= 0.0 or hz <= 0.0 or hz >= 0.5 * rate:
        raise ValueError("a tone between 0 and half the rate, with a level")
    b = curve_partials(amplitude * crest_kept(hz, 8.0 * rate))
    k = np.arange(1, len(b))
    k = k[k * hz < 0.5 * rate]
    f = k * hz
    down = halfband_response(THIRD, f, 8.0 * rate) * halfband_response(SECOND, f, 4.0 * rate) * band_edge_response(f, 2.0 * rate)
    up = halfband_response(FIRST, hz, 2.0 * rate) * halfband_response(SECOND, hz, 4.0 * rate) * halfband_response(THIRD, hz, 8.0 * rate)
    c = b[k] * _mean_and_taps(f, 8.0 * rate) * down * np.exp(1j * k * (np.angle(up) - 2.0 * np.pi * hz / (8.0 * rate)))
    # One period of what comes out: sum of |c| sin(k theta + arg c).
    spectrum = np.zeros(CURVE_POINTS // 2 + 1, dtype=complex)
    spectrum[k] = -0.5j * c * CURVE_POINTS
    wave = np.fft.irfft(spectrum, n=CURVE_POINTS)
    peak = float(np.max(np.abs(wave)))
    gain = min(1.0, LIMIT / peak) if peak > 0.0 else 1.0
    partials = np.abs(c)
    return {
        "hz": float(hz), "amplitude": float(amplitude), "harmonics": k, "phasors": c, "partials": partials,
        "peak": peak, "gain": gain,
        "curve_db": float(20.0 * np.log10(partials[0] / amplitude)),
        "limiter_db": float(20.0 * np.log10(gain)),
        "level_db": float(20.0 * np.log10(gain * partials[0] / amplitude)),
    }


def ideal_tone(amplitude: float, hz: float, rate: float = 48000.0) -> dict:
    """The partials the curve makes of a sine, those under half the rate, with nothing of the code's filters,
    taps or means: what a stage without an error gives (`hz`, `harmonics`, `partials` as in `stage_tone`)."""
    b = curve_partials(amplitude)
    k = np.arange(1, len(b))
    k = k[k * hz < 0.5 * rate]
    return {"hz": float(hz), "amplitude": float(amplitude), "harmonics": k, "partials": np.abs(b[k])}


def model_levels_db(tone: dict, top_hz: float) -> tuple[np.ndarray, np.ndarray]:
    """The harmonics (k) up to `top_hz` and their levels against the fundamental, in dB."""
    k = tone["harmonics"]
    keep = k * tone["hz"] <= top_hz
    p = tone["partials"]
    return k[keep], 20.0 * np.log10(np.maximum(p[keep], 1e-300) / p[0])


def model_thd_db(tone: dict, top_hz: float) -> float:
    """The partials above the first up to `top_hz` against the first, in dB (-300 when there are none)."""
    k = tone["harmonics"]
    p = tone["partials"]
    keep = (k >= 2) & (k * tone["hz"] <= top_hz)
    rest = float(np.sum(p[keep] ** 2))
    return float(10.0 * np.log10(rest / p[0] ** 2)) if rest > 0.0 else -300.0


def amplitude_for_peak(peak: float, hz: float, rate: float = 48000.0) -> float:
    """The input amplitude at which the limiter sees `peak` (for a tone whose peak grows with its level)."""
    low, high = KNEE * 0.5, 64.0
    if stage_tone(high, hz, rate)["peak"] <= peak:
        return high
    for _ in range(40):
        mid = math.sqrt(low * high)
        if stage_tone(mid, hz, rate)["peak"] < peak:
            low = mid
        else:
            high = mid
    return math.sqrt(low * high)


def glide(start: float, target: float, tau_s: float, samples: int, rate: float = 48000.0,
          period: int = CONTROL_PERIOD) -> np.ndarray:
    """A value moving as the engine's glides move it: two lowpasses of `tau_s` a step, a step every
    `period` samples and a straight line between (glide.zig: TwoPole, Line; engine.zig: MixGlide)."""
    a = 1.0 - math.exp(-period / (tau_s * rate))
    first = now = line = float(start)
    step = 0.0
    out = np.empty(int(samples))
    for i in range(int(samples)):
        if i % period == 0:
            first += a * (target - first)
            now += a * (first - now)
            step = (now - line) / period
        line += step
        out[i] = line
    return out


def fade_through(samples: int, rate: float = 48000.0, entering: bool = True) -> np.ndarray:
    """How much of a stage is in the signal that fades with two lowpasses of FADE_S, from the sample it
    wakes (or starts to leave) on: the engine's fade until 2026-11-26, and the suite's counter-example."""
    return glide(0.0 if entering else 1.0, 1.0 if entering else 0.0, FADE_S, samples, rate)


def limiter_gain(levels: np.ndarray, rate: float = 48000.0, peak: float = 0.0, gain: float = 1.0,
                 held: int = 0, hold_s: float = HOLD_S) -> np.ndarray:
    """The limiter of the stage run over `levels` (the larger of |left| and |right| each sample).

    The recursion of OutputStage.process: a peak at or over the one held is
    taken and held anew; otherwise it is held for HOLD_S, then let go with
    RELEASE_S; the gain falls to LIMIT over the peak and comes back up with
    RISE_S. A sample leaves GLIDE samples later, at the mean of the gains of
    the GLIDE samples behind it, so the gain is down before a peak and a
    peak is held that much longer. (`hold_s` is there for a limiter that is
    not the code's.)
    """
    hold = int(hold_s * rate) + GLIDE
    release = math.exp(-1.0 / (RELEASE_S * rate))
    rise = 1.0 - math.exp(-1.0 / (RISE_S * rate))
    out = np.empty(len(levels))
    for i, level in enumerate(np.asarray(levels, dtype=np.float64)):
        if level >= peak:
            peak = level
            held = 0
        elif held < hold:
            held += 1
        else:
            peak *= release
        wanted = LIMIT / peak if peak > LIMIT else 1.0
        gain = wanted if wanted < gain else gain + rise * (wanted - gain)
        out[i] = gain
    if not len(out):
        return out
    behind = np.concatenate([out[1:], np.full(GLIDE, out[-1])])
    return np.lib.stride_tricks.sliding_window_view(behind, GLIDE).mean(axis=1)[:len(out)]


def drop_envelope(top_amplitude: float, low_amplitude: float, hz: float, rate: float = 48000.0,
                  before_s: float = 0.03, after_s: float = 0.4, hold_s: float = HOLD_S) -> np.ndarray:
    """The level a steady sine leaves the stage at when the master volume drops it from `top_amplitude`
    to `low_amplitude`.

    Until the drop (at `before_s`) the tone has been rising, so the limiter
    took its last peak on the sample before; then the volume glides down,
    the peak the limiter sees follows (stage_tone), and the gain is the
    limiter's. For a tone whose partials above the first are filtered away
    the stage's output is a sine of that peak, and its level is gain * peak.
    """
    n_before = int(round(before_s * rate))
    amplitudes = np.concatenate([np.full(n_before, float(top_amplitude)),
                                 glide(top_amplitude, low_amplitude, VOLUME_DOWN_S, int(round(after_s * rate)), rate)])
    low, top = sorted((float(low_amplitude), float(top_amplitude)))
    grid = np.geomspace(low, top, 64) if top > low else np.array([low, low * (1.0 + 1e-9)])
    peaks = np.array([stage_tone(a, hz, rate)["peak"] for a in grid])
    level = np.interp(amplitudes, grid, peaks)
    top_peak = float(level[0])
    gain = limiter_gain(level, rate, peak=top_peak, gain=min(1.0, LIMIT / top_peak), hold_s=hold_s)
    return gain * level


def first_at_least(values: np.ndarray, level: float, start: int = 0) -> float:
    """The first place (between samples) from `start` on where `values` reach `level` from below; nan if never."""
    v = np.asarray(values, dtype=np.float64)
    start = max(0, int(start))
    hits = np.nonzero(v[start:] >= level)[0]
    if len(hits) == 0:
        return float("nan")
    i = start + int(hits[0])
    if i == 0 or v[i] == v[i - 1]:
        return float(i)
    return float(i - 1 + (level - v[i - 1]) / (v[i] - v[i - 1]))


def first_at_most(values: np.ndarray, level: float, start: int = 0) -> float:
    """The first place (between samples) from `start` on where `values` fall to `level`; nan if never."""
    return first_at_least(-np.asarray(values, dtype=np.float64), -level, start)


def recovery_marks(level_db: np.ndarray, rate: float, search: tuple[int, int] | None = None) -> dict:
    """Where a level that drops and is held comes back, in samples.

    The drop is the steepest fall over 2 ms (within `search`, from and to
    sample). Before it the level is read over the 13 ms that end 2 ms before
    it, held 7 to 12 ms after it (the volume has arrived, the hold of 20 ms
    has not run out), and in the end 200 to 350 ms after it. Returns the
    middle of the fall (`fall`, the moment everything else is counted from),
    `depth` (dB the level is held under its end), and the places at which
    it has come back 10 % and 50 % of the way in dB (`tenth`, `half`) and to
    within 0.1 dB (`close`).
    """
    x = np.asarray(level_db, dtype=np.float64)
    ms = rate / 1000.0
    span = int(round(2.0 * ms))
    lo, hi = search if search is not None else (0, len(x))
    lo = max(lo, int(15 * ms))
    hi = min(hi, len(x) - int(350 * ms)) - span
    if hi <= lo:
        raise ValueError("the recording is too short for a drop and what comes after it")
    fall_at = lo + int(np.argmin(x[lo + span:hi + span] - x[lo:hi]))
    before = float(np.median(x[fall_at - int(15 * ms):fall_at - int(2 * ms)]))
    held = float(np.median(x[fall_at + int(7 * ms):fall_at + int(12 * ms)]))
    end = float(np.median(x[fall_at + int(200 * ms):fall_at + int(350 * ms)]))
    depth = end - held
    fall = first_at_most(x, 0.5 * (before + held), fall_at - int(2 * ms))
    back = x - end
    after = fall_at + int(7 * ms)
    return {
        "fall": fall, "depth": depth, "before": before, "held": held, "end": end,
        "tenth": first_at_least(back, -0.9 * depth, after),
        "half": first_at_least(back, -0.5 * depth, after),
        "close": first_at_least(back, -0.1, after) if depth > 0.2 else float("nan"),
    }


def blend_dip_db(hz: float, rate: float = 48000.0, entering: bool = True, periods: float = 4.0,
                 wet_against_dry: float = 1.0) -> float:
    """How deep a tone at `hz` dips while a stage fades in (or out) over the signal as it came.

    The output is direct + through * (stage - direct) (output_stage.zig:
    process): with the stage's output late by its delay and `direct` not,
    an even blend is a comb. The engine takes `direct` from a line as late
    as the stage, so this is what it must not show. The dip is read as the suite reads it, through a Hann `periods`
    periods long (partials.tone_envelope). `wet_against_dry` is the level
    the curve leaves the tone at (1 under the knee).
    """
    g = complex(stage_response(hz, rate)) * wet_against_dry
    window = tone_window(hz, rate, periods)
    # Before and after the fade as much as the window reaches, and some.
    lead = len(window) + int(round(0.005 * rate))
    moving = fade_through(len(window) + int(round(0.04 * rate)), rate, entering)
    through = np.concatenate([np.full(lead, 0.0 if entering else 1.0), moving])
    blend = (1.0 - through) + through * g
    smoothed = np.abs(np.convolve(blend, window, mode="same"))
    half = len(window) // 2 + 1
    e = np.maximum(smoothed[half:len(smoothed) - half], 1e-30)
    return float(np.max(20.0 * np.log10(np.maximum.accumulate(e) / e)))
