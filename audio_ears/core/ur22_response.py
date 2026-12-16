"""The UR22 loop's frequency response at the rate it runs at.

The interface's converters do not answer every rate alike: a
C7 saw that the engine played identically at 48 and 96 kHz (to 1e-4 dB)
came back through the loop 0.15 dB lower at 2 kHz and 0.05 dB higher at
14.6 kHz at 96 kHz than at 48 kHz. The level calibration (K2) runs at
48 kHz and 1 kHz only, so a comparison of the loop's takes between rates
measured the interface, not the synth.

This measures the loop's transfer at a rate from a take of white noise the
engine played at that rate, recorded by the engine and by the UR22 at
once (the UR22 segment is aligned to the engine's capture sample for
sample): H(f) = Pxy(f) / Pxx(f), averaged into 1/12-octave bands. The
coherence of each band says whether the band can be trusted (noise or
distortion of the loop lower it). A take's level at a frequency, minus the
loop's gain there, is the level the engine sent.

The calibration take is `cal_resp_<rate>`; see `oscillators._capture_all`.
"""

from __future__ import annotations

import numpy as np

# Bands of a twelfth of an octave from 20 Hz; each band's edges are its
# centre times 2**(+-1/24).
_BANDS_PER_OCTAVE = 12
LOW_HZ = 20.0
HIGH_HZ = 20000.0
# A band is used when the loop's output in it is this coherent with what
# the engine sent; below, the loop's own noise or distortion dominates.
MIN_COHERENCE = 0.99
# Welch segments: about 0.17 s at 48 kHz (5.9 Hz per bin; the lowest band
# at 20 Hz is 1.2 Hz wide and needs more: it is left out below MIN_BINS).
_SEGMENT_S = 8192 / 48000.0
MIN_BINS = 3


def band_centres(rate: int) -> np.ndarray:
    """Centres of the 1/12-octave bands from 20 Hz up to 20 kHz or 0.45 of the rate."""
    top = min(HIGH_HZ, 0.45 * rate)
    n = int(np.floor(_BANDS_PER_OCTAVE * np.log2(top / LOW_HZ))) + 1
    return LOW_HZ * 2.0 ** (np.arange(n) / _BANDS_PER_OCTAVE)


def delay_of(sent: np.ndarray, received: np.ndarray, rate: int) -> float:
    """How many samples `received` lags `sent`, to a fraction of a sample.

    The whole samples from the peak of their cross-correlation; the
    fraction from the slope of the cross spectrum's phase after those are
    cut off, a least-squares line through zero over the bins up to 0.4 of
    the rate whose coherence is at least 0.9, each weighted by it. (A
    parabola through the correlation's peak is biased for broadband
    signals: 0.26 for 0.37 samples, measured.)"""
    from scipy.signal import csd, welch

    n = min(len(sent), len(received))
    x = np.asarray(sent[:n], dtype=np.float64)
    y = np.asarray(received[:n], dtype=np.float64)
    size = 1 << int(np.ceil(np.log2(2 * n)))
    c = np.fft.irfft(np.fft.rfft(y, size) * np.conj(np.fft.rfft(x, size)), size)
    k = int(np.argmax(np.abs(c)))
    # A loop that turns the sign adds half a turn to every bin's phase, which
    # is no delay: turned back before the phase is read.
    if c[k] < 0:
        y = -y
    whole = k if k <= size // 2 else k - size
    if whole > 0:
        x, y = x[:n - whole], y[whole:]
    elif whole < 0:
        x, y = x[-whole:], y[:n + whole]
    nperseg = min(4096, 1 << int(np.log2(max(len(x) // 4, 256))))
    f, pxy = csd(x, y, fs=rate, window="hann", nperseg=nperseg)
    _, pxx = welch(x, fs=rate, window="hann", nperseg=nperseg)
    _, pyy = welch(y, fs=rate, window="hann", nperseg=nperseg)
    coherence = np.abs(pxy) ** 2 / np.maximum(pxx * pyy, 1e-300)
    use = (f > 0) & (f <= 0.4 * rate) & (coherence >= 0.9)
    if not use.any():
        return float(whole)
    omega = 2 * np.pi * f[use] / rate
    w = coherence[use]
    # conj(X) Y of a delay d carries exp(-j omega d).
    frac = -np.sum(w * omega * np.angle(pxy[use])) / np.sum(w * omega * omega)
    return float(whole + frac)


def measure(sent: np.ndarray, received: np.ndarray, rate: int, align: bool = True) -> dict:
    """The transfer from `sent` (the engine's capture) to `received` (the loop's take).

    Both mono at `rate`. A delay left between them (the UR22 segment is
    aligned to whole samples, the converters add their own) turns the phase
    within a band and lowers the band's |H|: 23 samples at 96 kHz take
    0.6 dB off at 14.6 kHz. So the delay is found first (delay_of), the
    whole samples cut off and the fraction turned back in the cross
    spectrum; `align` False leaves it (for the test that
    shows what it costs). Returns the bands' centres, the gain in dB, the
    coherence of each band and the delay found; bands with fewer than
    MIN_BINS bins are left out.
    """
    from scipy.signal import csd, welch

    n = min(len(sent), len(received))
    x = np.asarray(sent[:n], dtype=np.float64)
    y = np.asarray(received[:n], dtype=np.float64)
    delay = delay_of(x, y, rate) if align else 0.0
    whole = int(np.round(delay))
    frac = delay - whole
    if whole > 0:
        x, y = x[:n - whole], y[whole:]
    elif whole < 0:
        x, y = x[-whole:], y[:n + whole]
    n = len(x)
    nperseg = int(2 ** round(np.log2(_SEGMENT_S * rate)))
    if n < 4 * nperseg:
        raise ValueError(f"{n} samples are too few for a response at {rate} Hz (at least {4 * nperseg})")
    f, pxx = welch(x, fs=rate, window="hann", nperseg=nperseg)
    _, pyy = welch(y, fs=rate, window="hann", nperseg=nperseg)
    _, pxy = csd(x, y, fs=rate, window="hann", nperseg=nperseg)
    # The fraction of a sample: conj(X) Y carries exp(-j 2 pi f frac / rate).
    pxy = pxy * np.exp(2j * np.pi * f * frac / rate)
    centres, gains, coherences = [], [], []
    for c in band_centres(rate):
        lo, hi = c * 2.0 ** (-1.0 / 24.0), c * 2.0 ** (1.0 / 24.0)
        sel = (f >= lo) & (f < hi)
        if int(sel.sum()) < MIN_BINS:
            continue
        sxx, syy, sxy = pxx[sel].sum(), pyy[sel].sum(), pxy[sel].sum()
        if sxx <= 0 or syy <= 0:
            continue
        centres.append(float(c))
        gains.append(float(20.0 * np.log10(abs(sxy) / sxx)))
        coherences.append(float(abs(sxy) ** 2 / (sxx * syy)))
    return {"rate": int(rate), "freq_hz": centres, "gain_db": gains, "coherence": coherences,
            "delay_samples": delay}


def gain_at(response: dict, freqs_hz) -> np.ndarray:
    """The loop's gain in dB at each frequency, interpolated over log frequency.

    NaN where the response has no trusted band on both sides (beyond its
    range, or coherence below MIN_COHERENCE): such a frequency cannot be
    corrected, and a comparison must not pretend it was.
    """
    f = np.asarray(response.get("freq_hz", []), dtype=np.float64)
    g = np.asarray(response.get("gain_db", []), dtype=np.float64)
    coh = np.asarray(response.get("coherence", []), dtype=np.float64)
    good = coh >= MIN_COHERENCE
    q = np.atleast_1d(np.asarray(freqs_hz, dtype=np.float64))
    out = np.full(q.shape, np.nan)
    if good.sum() < 2:
        return out
    lf, lg = np.log2(f[good]), g[good]
    lq = np.log2(np.maximum(q, 1e-9))
    inside = (lq >= lf[0]) & (lq <= lf[-1])
    out[inside] = np.interp(lq[inside], lf, lg)
    # A frequency between two trusted bands that has an untrusted one in
    # between is not trusted either, nor one where `measure` left a band out
    # for its few bins: its neighbours lie further apart than one band.
    one_band = 2.0 ** (1.5 / _BANDS_PER_OCTAVE)
    for i in np.nonzero(inside)[0]:
        k = int(np.searchsorted(f, q[i]))
        lo, hi = max(0, k - 1), min(len(f) - 1, k)
        if not (good[lo] and good[hi]) or f[hi] > f[lo] * one_band:
            out[i] = np.nan
    return out


def summary(response: dict) -> str:
    """One line for the log: the range, the gain's span and the weakest coherence."""
    g = np.asarray(response.get("gain_db", []))
    coh = np.asarray(response.get("coherence", []))
    f = response.get("freq_hz", [])
    if len(g) == 0:
        return f"{response.get('rate')} Hz: no bands"
    return (f"{response.get('rate')} Hz: {len(g)} bands {f[0]:.0f} Hz to {f[-1]:.0f} Hz, "
            f"gain {g.min():+.3f} to {g.max():+.3f} dB, coherence at least {coh.min():.4f}, "
            f"delay {response.get('delay_samples', 0.0):+.2f} samples")
