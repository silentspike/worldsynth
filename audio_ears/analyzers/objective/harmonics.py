"""What lies between the harmonics of a periodic sound.

A sound that repeats with the period of a note has all its energy on the
harmonics of that note. A line anywhere else is something that does not
repeat with the note: an alias folded back from above half the sample rate
(it lands on k times the note only by chance), a second oscillator that
runs free, hum. The distance from the strongest harmonic down to the
largest such line is how clean the sound is, and where the line lies says
which partial folded.
"""
from __future__ import annotations

from functools import lru_cache

import numpy as np

# A Kaiser window with side lobes about 150 dB down: a harmonic does not
# show up between the harmonics. Its main lobe is 7 bins to either side.
KAISER_BETA = 21.0
MAIN_LOBE_BINS = 8


@lru_cache(maxsize=4)
def _window(size: int) -> np.ndarray:
    window = np.kaiser(size, KAISER_BETA)
    window.setflags(write=False)  # shared by all who ask for it
    return window


def _spectrum(signal: np.ndarray, sr: int, max_size: int = 1 << 17) -> tuple[np.ndarray, np.ndarray]:
    signal = np.asarray(signal, dtype=np.float64)
    size = min(1 << (len(signal).bit_length() - 1), max_size)
    if size < 4096:
        raise ValueError(f"too short for a spectrum of lines: {len(signal)} samples")
    start = (len(signal) - size) // 2
    window = _window(size)
    # Scaled so that a sine of amplitude A reads A at its line.
    magnitude = np.abs(np.fft.rfft(signal[start:start + size] * window)) * 2.0 / window.sum()
    return np.fft.rfftfreq(size, 1.0 / sr), magnitude


def _refined_peak_hz(freqs: np.ndarray, magnitude: np.ndarray, near_hz: float, reach_hz: float) -> float:
    lo, hi = np.searchsorted(freqs, [near_hz - reach_hz, near_hz + reach_hz])
    lo, hi = max(lo, 1), min(hi, len(magnitude) - 1)
    peak = lo + int(np.argmax(magnitude[lo:hi]))
    left, mid, right = np.log(magnitude[peak - 1:peak + 2] + 1e-300)
    curve = left - 2.0 * mid + right
    shift = 0.0 if curve == 0.0 else 0.5 * (left - right) / curve
    return float(freqs[peak] + shift * (freqs[1] - freqs[0]))


def between_harmonics(signal: np.ndarray, sr: int, f0_hz: float, band_hz: tuple[float, float] = (20.0, 20000.0),
                      f0_reach: float = 0.03, max_size: int = 1 << 17) -> dict:
    """The largest line that lies on no harmonic of the note at `f0_hz`, and the sum of all of them.

    The note is looked for within `f0_reach` (as a share) of `f0_hz` and
    its harmonics are taken from where it is found. Returns
    `distance_db` (strongest harmonic over the largest line between, in
    `band_hz`), `at_hz` (where that line lies), `sum_db` (all that lies
    between, under the sum of the harmonics), `f0_hz` (as found) and
    `strongest_db` (the strongest harmonic, dB re full scale),
    `harmonics_db` (all of them together) and `seen` (the share of the band
    that lies between the harmonics: the lower the note, the longer the
    piece it needs, up to `max_size` samples of it, and what folds onto the
    rest is not found).
    """
    freqs, magnitude = _spectrum(signal, sr, max_size)
    bin_hz = freqs[1] - freqs[0]
    # The strongest of the first harmonics places the note best.
    order = 1
    f0 = _refined_peak_hz(freqs, magnitude, f0_hz, f0_hz * f0_reach)
    for k in (2, 3, 4):
        if k * f0 < sr / 2 - 100:
            lo, hi = np.searchsorted(freqs, [k * f0 * (1 - f0_reach), k * f0 * (1 + f0_reach)])
            lo1, hi1 = np.searchsorted(freqs, [order * f0 * (1 - f0_reach), order * f0 * (1 + f0_reach)])
            if magnitude[lo:hi].max() > magnitude[lo1:hi1].max():
                f0 = _refined_peak_hz(freqs, magnitude, k * f0, k * f0 * f0_reach) / k
                order = k

    on_harmonic = np.zeros(len(freqs), dtype=bool)
    harmonic_power = 0.0
    strongest = 0.0
    k = 1
    while k * f0 < sr / 2:
        centre = k * f0 / bin_hz
        # The lobe of the window, and what the estimate of the note may be off by up there.
        half = MAIN_LOBE_BINS + 0.02 * k
        lo, hi = int(max(0, np.floor(centre - half))), int(min(len(freqs), np.ceil(centre + half) + 1))
        on_harmonic[lo:hi] = True
        if lo < hi:
            top = float(magnitude[lo:hi].max())
            harmonic_power += top * top
            if band_hz[0] <= k * f0 <= band_hz[1]:
                strongest = max(strongest, top)
        k += 1
    if strongest <= 0.0:
        raise ValueError("no harmonic found: the recording is silent in the band")

    in_band = (freqs >= band_hz[0]) & (freqs <= band_hz[1])
    between = (~on_harmonic) & in_band
    if not between.any():
        raise ValueError("nothing lies between the harmonics: the note is too low for this spectrum")
    worst = int(np.argmax(np.where(between, magnitude, 0.0)))
    largest = float(magnitude[worst])
    # A line spreads over the window's lobe: its power is the sum of the
    # bins over the window's equivalent noise bandwidth.
    window = _window(1024)
    enbw_bins = float(len(window) * np.sum(window ** 2) / np.sum(window) ** 2)
    between_power = float(np.sum(magnitude[between] ** 2)) / enbw_bins
    return {
        "distance_db": float(20.0 * np.log10(strongest / max(largest, 1e-300))),
        "at_hz": float(freqs[worst]),
        "sum_db": float(10.0 * np.log10(max(between_power, 1e-300) / harmonic_power)),
        "f0_hz": float(f0),
        "strongest_db": float(20.0 * np.log10(strongest)),
        "harmonics_db": float(10.0 * np.log10(harmonic_power)),
        "seen": float(np.count_nonzero(between) / np.count_nonzero(in_band)),
    }


def folded_partial(at_hz: float, f0_hz: float, sr: int, max_order: int = 400) -> int | None:
    """Which partial of the note folds to `at_hz` (the lowest order that does, within 2 Hz), or None."""
    for k in range(1, max_order + 1):
        true_hz = k * f0_hz
        if true_hz < sr / 2:
            continue
        folded = abs(((true_hz + sr / 2) % sr) - sr / 2)
        if abs(folded - at_hz) < 2.0:
            return k
    return None
