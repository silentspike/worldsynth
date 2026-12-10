"""Noise in bands a third of an octave wide, against the colour it should have.

A coloured noise is white noise through a filter: pink falls by 3.01 dB an
octave (power as 1/f), brown by 6.02 (1/f^2). Measured against a white noise,
what is left is the filter: band by band, the coloured power over what the
ideal filter would have made of that very white noise.

Two noises of different random sequences scatter against each other: the
power of a band of B Hz over T seconds is off by about 4.34 dB / sqrt(B T),
and a ratio of two such powers by sqrt(2) as much: 0.64 dB in the
third-octave at 20 Hz in ten seconds, more than a deviation that is heard.
Against white noise of the same sequence the randomness cancels: the engine
starts the noise of a note from a seed that depends on the note alone while
the phase mode is "fixed" (voice_manager.zig, fixed_phase_for), so a white
and a pink take of the same note share their sequence. Whether they did is
measured: the take is cut in parts, and the parts of the same filter agree
only when the sequence was the same (`scatter_db`).
"""
from __future__ import annotations

import numpy as np

# An octave of 1/f: 10 log10(2) dB.
OCTAVE_OF_PINK_DB = 10.0 * np.log10(2.0)
DB = 10.0 / np.log(10.0)  # 4.343: dB per unit of relative power, for small deviations


def third_octave_centres(lo_hz: float, hi_hz: float) -> np.ndarray:
    """The base-2 third-octave centres 1000 * 2^(n/3) from the one nearest `lo_hz` to the one nearest `hi_hz`."""
    first = int(np.round(3.0 * np.log2(lo_hz / 1000.0)))
    last = int(np.round(3.0 * np.log2(hi_hz / 1000.0)))
    return 1000.0 * 2.0 ** (np.arange(first, last + 1) / 3.0)


def band_edges(centres: np.ndarray, per_octave: int = 3) -> tuple[np.ndarray, np.ndarray]:
    """Lower and upper edges of bands 1/`per_octave` of an octave wide around `centres`."""
    centres = np.asarray(centres, dtype=np.float64)
    half = 2.0 ** (0.5 / per_octave)
    return centres / half, centres * half


def svf_highpass_power(freqs_hz, corner_hz: float, sr: int) -> np.ndarray:
    """|H|^2 of a second-order Butterworth high-pass made as a state-variable filter.

    The filter is the bilinear transform with its corner prewarped
    (g = tan(pi fc / sr), as InfrasonicHp in osc_sine_noise.zig has it):
    W^4 / (1 + W^4), W = tan(pi f / sr) / g.
    """
    f = np.minimum(np.asarray(freqs_hz, dtype=np.float64), 0.4999 * sr)
    w4 = (np.tan(np.pi * f / sr) / np.tan(np.pi * corner_hz / sr)) ** 4
    return w4 / (1.0 + w4)


def colour_power(freqs_hz, exponent: float, sr: int, highpass_hz: float | None = None) -> np.ndarray:
    """The power of an ideal noise colour, (f / 1 kHz)^-exponent, behind the high-pass if there is one; 0 at 0 Hz."""
    f = np.asarray(freqs_hz, dtype=np.float64)
    out = np.zeros_like(f)
    positive = f > 0.0
    out[positive] = (f[positive] / 1000.0) ** (-float(exponent))
    if highpass_hz:
        out *= svf_highpass_power(f, highpass_hz, sr)
    return out


def _hann_power(x: np.ndarray) -> np.ndarray:
    x = np.asarray(x, dtype=np.float64)
    return np.abs(np.fft.rfft(x * np.hanning(len(x)))) ** 2


def _db(ratio) -> np.ndarray:
    return 10.0 * np.log10(np.maximum(np.asarray(ratio, dtype=np.float64), 1e-300))


def colour_against_white(coloured: np.ndarray, white: np.ndarray, sr: int, exponent: float, *,
                         highpass_hz: float | None = None, band_hz: tuple[float, float] = (20.0, 20000.0),
                         infra_from_hz: float = 1.0, parts: int = 4) -> dict:
    """How far a coloured noise is from the ideal colour, third-octave by third-octave, measured against `white`.

    Each band is the coloured power over the power the ideal colour
    (`colour_power`) would have made of the white take, bin by bin: with the
    same random sequence in both takes the randomness of the noise is gone
    from it. The level of the colour is no part of the promise: the mean over
    the bands is taken out (`offset_db`).

    Returns `centres`, `deviation_db` (per band, the mean taken out),
    `worst` (index of the band furthest off), `slope_db_per_octave` (the
    colour as measured, a line through the bands) and `ideal_slope`,
    `scatter_db` (per band, the standard error from `parts` pieces of the
    take: small when the sequences were the same), and
    `infrasonic_excess_db`: what lies from `infra_from_hz` to the lowest band
    against the bands, over what the ideal colour leaves there (0 when it is
    as designed, above 0 when there is more).
    """
    n = min(len(coloured), len(white))
    if n < 4 * sr:
        raise ValueError(f"too short for third-octaves down to {band_hz[0]:g} Hz: {n / sr:.2f} s (4 s at least)")
    centres = third_octave_centres(*band_hz)
    lo, hi = band_edges(centres)

    def measure(c: np.ndarray, w: np.ndarray) -> tuple[np.ndarray, float]:
        freqs = np.fft.rfftfreq(len(c), 1.0 / sr)
        measured = _hann_power(c)
        expected = colour_power(freqs, exponent, sr, highpass_hz) * _hann_power(w)
        ratio = np.empty(len(centres))
        for i, (a, b) in enumerate(zip(lo, hi)):
            inside = (freqs >= a) & (freqs < b)
            ratio[i] = _db(measured[inside].sum() / max(expected[inside].sum(), 1e-300))
        infra = (freqs >= infra_from_hz) & (freqs < lo[0])
        audio = (freqs >= lo[0]) & (freqs < hi[-1])
        share = measured[infra].sum() / max(measured[audio].sum(), 1e-300)
        designed = expected[infra].sum() / max(expected[audio].sum(), 1e-300)
        return ratio, float(_db(share / max(designed, 1e-300)))

    coloured = np.asarray(coloured, dtype=np.float64)[:n]
    white = np.asarray(white, dtype=np.float64)[:n]
    ratio, infra_excess = measure(coloured, white)
    offset = float(np.mean(ratio))
    deviation = ratio - offset
    octaves = np.log2(centres / 1000.0)
    ideal_slope = -float(exponent) * OCTAVE_OF_PINK_DB
    slope = ideal_slope + float(np.polyfit(octaves, deviation, 1)[0])

    piece = n // parts
    pieces = np.array([measure(coloured[k * piece:(k + 1) * piece], white[k * piece:(k + 1) * piece])[0]
                       for k in range(parts)])
    scatter = pieces.std(axis=0, ddof=1) / np.sqrt(parts)
    worst = int(np.argmax(np.abs(deviation)))
    return {
        "centres": centres,
        "deviation_db": deviation,
        "offset_db": offset,
        "worst": worst,
        "slope_db_per_octave": slope,
        "ideal_slope": ideal_slope,
        "scatter_db": scatter,
        "infrasonic_excess_db": infra_excess,
    }


def band_ratio_db(a: np.ndarray, b: np.ndarray, sr: int, edges_hz) -> list[dict]:
    """The power of `a` over that of `b` in each band between successive `edges_hz`, with its scatter.

    For two noises of different random sequences (the left and right of a
    stereo noise). Each band's ratio comes with `sigma_db`, what two
    independent noises of these spectra and this length scatter by: 4.34 dB
    times sqrt(1/K_a + 1/K_b), K the number of independent bins the band's
    power rests on (fewer than its bins where the spectrum is not flat).
    """
    n = min(len(a), len(b))
    a = np.asarray(a, dtype=np.float64)[:n]
    b = np.asarray(b, dtype=np.float64)[:n]
    # Without a window every bin is independent of the next.
    pa = np.abs(np.fft.rfft(a)) ** 2
    pb = np.abs(np.fft.rfft(b)) ** 2
    freqs = np.fft.rfftfreq(n, 1.0 / sr)
    smooth = np.ones(65) / 65.0
    out = []
    for lo, hi in zip(edges_hz[:-1], edges_hz[1:]):
        inside = (freqs >= lo) & (freqs < hi)
        if inside.sum() < 2:
            raise ValueError(f"no bins between {lo:g} and {hi:g} Hz in {n / sr:.2f} s")
        sa = np.convolve(pa[inside], smooth, mode="same")
        sb = np.convolve(pb[inside], smooth, mode="same")
        ka = sa.sum() ** 2 / max(float(np.sum(sa ** 2)), 1e-300)
        kb = sb.sum() ** 2 / max(float(np.sum(sb ** 2)), 1e-300)
        out.append({"lo_hz": float(lo), "hi_hz": float(hi),
                    "ratio_db": float(_db(pa[inside].sum() / max(pb[inside].sum(), 1e-300))),
                    "sigma_db": float(DB * np.sqrt(1.0 / ka + 1.0 / kb))})
    return out


def correlation(a: np.ndarray, b: np.ndarray) -> dict:
    """The correlation coefficient of two signals, and what it scatters by if they are independent.

    `sigma`: sqrt(sum Sa Sb / 2) / sqrt(sum Sa * sum Sb) over the bins of
    their spectra; 1/sqrt(N) for two white noises of N samples, more for
    noises whose power lies in a narrow band.
    """
    n = min(len(a), len(b))
    a = np.asarray(a, dtype=np.float64)[:n]
    b = np.asarray(b, dtype=np.float64)[:n]
    a = a - a.mean()
    b = b - b.mean()
    denominator = float(np.sqrt(np.sum(a * a) * np.sum(b * b)))
    if denominator <= 0.0:
        raise ValueError("a correlation of silence")
    sa = np.abs(np.fft.rfft(a))[1:] ** 2
    sb = np.abs(np.fft.rfft(b))[1:] ** 2
    sigma = float(np.sqrt(np.sum(sa * sb) / 2.0) / np.sqrt(np.sum(sa) * np.sum(sb)))
    return {"r": float(np.sum(a * b) / denominator), "sigma": sigma}
