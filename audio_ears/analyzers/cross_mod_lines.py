"""Cross modulation of one sine by another: every line it makes, at its level.

Both oscillators play a sine, so the spectrum is known in closed form from
src/dsp/cross_mod.zig, with m the modulator (-1 to 1) and a the amount:

    phase        sin(wc t + pi a m)            lines at c + n m, amplitude J_n(pi a)
    ring         (1 - a + a m) sin(wc t)       c at 1 - a, c +- m at a / 2 each
    amplitude    (1 - a + a (m + 1) / 2) ...   c at 1 - a / 2, c +- m at a / 4 each

A line below zero shows at its mirror above it. The two pitches must be no
simple ratio of each other, so that no two lines fall together and a
modulator that leaks into the mix stands on a line of its own.
"""
from __future__ import annotations

import numpy as np

from .objective.harmonics import MAIN_LOBE_BINS, _spectrum
from .unison_voices import VOICE_PEAK

MODES = {0: "off", 1: "phase", 2: "ring", 3: "amplitude"}
# A line is read for its level down to this much above what foreign lines are
# held to: something foreign just within that limit moves a line read by less
# than half a dB (20 log (1 + 10^(-25/20)) = 0.48 dB). Of a weaker line the
# difference from its level counts as foreign itself.
READ_ABOVE_DB = 25.0
# Where a line may stand without counting as foreign: far under what the
# foreign ones are held to.
KNOWN_DB = 140.0
# From the start of the take: the suite records a note 0.8 s after it is
# struck, so this is only the edge of the recording.
SKIP_S = 0.2


def bessel(order: int, x: float, points: int = 512) -> float:
    """J_n(x), the Fourier coefficient of a sine's phase modulation (exact to rounding at these depths)."""
    turn = 2.0 * np.pi * np.arange(points) / points
    return float(np.mean(np.cos(order * turn - x * np.sin(turn))))


def lines(mode: int, amount: float, carrier_hz: float, modulator_hz: float, top_hz: float = 20000.0) -> dict[float, float]:
    """Frequency and amplitude of each line, the carrier alone being 1."""
    if mode == 0 or amount == 0.0:
        pairs = [(0, 1.0)]
    elif mode == 1:
        pairs = [(n, abs(bessel(abs(n), np.pi * amount))) for n in range(-40, 41)]
    elif mode == 2:
        pairs = [(0, 1.0 - amount), (-1, amount / 2.0), (1, amount / 2.0)]
    elif mode == 3:
        pairs = [(0, 1.0 - amount / 2.0), (-1, amount / 4.0), (1, amount / 4.0)]
    else:
        raise ValueError(f"no such cross modulation: {mode}")
    floor = 10.0 ** (-KNOWN_DB / 20.0)
    return {hz: amplitude for hz, amplitude in ((abs(carrier_hz + n * modulator_hz), a) for n, a in pairs)
            if amplitude > floor and hz < top_hz}


def _top_db(magnitude: np.ndarray, top: int) -> float:
    """The top of a lobe between two bins: a parabola through the logarithms, which a Kaiser lobe nearly is."""
    if not 0 < top < len(magnitude) - 1:
        return float(20.0 * np.log10(magnitude[top] + 1e-15))
    left, mid, right = 20.0 * np.log10(magnitude[top - 1:top + 2] + 1e-15)
    curve = left - 2.0 * mid + right
    # On a flank there is no top between the bins.
    return float(mid if curve >= 0.0 or mid < max(left, right) else mid - (left - right) ** 2 / (8.0 * curve))


def measure(signal: np.ndarray, sr: int, mode: int, amount: float, carrier_hz: float, modulator_hz: float,
            gain: float, foreign_limit_db: float = 90.0, band_hz: tuple[float, float] = (20.0, 20000.0),
            relative: bool = False) -> dict:
    """Each line against what it should be, and the largest that should not be there.

    `gain`: what velocity and master leave of a voice; `foreign_limit_db`: how
    far under the strongest line a foreign one has to be. `relative`: the
    lines against each other only, for a path with a level of its own (a loop
    through an interface is calibrated to a few tenths of a dB, and that lies
    in every line alike). Returns `lines` (hz, dB expected, dB off), `worst`
    (the one furthest off), `foreign_db` (the largest other line, under the
    strongest expected one), `foreign_hz` and `level_db` (the level all lines
    have in common against the one computed: taken off them if `relative`).
    """
    expected = lines(mode, amount, carrier_hz, modulator_hz)
    freqs, magnitude = _spectrum(np.asarray(signal, dtype=np.float64)[int(SKIP_S * sr):], sr)
    bin_hz = freqs[1] - freqs[0]
    strongest = max(expected.values())
    known = np.zeros(len(freqs), dtype=bool)
    read = []
    weak = []               # amplitude found, amplitude due and frequency of the lines too weak to be held to a level
    for hz, amplitude in sorted(expected.items()):
        centre = hz / bin_hz
        lo, hi = max(0, int(np.floor(centre - MAIN_LOBE_BINS))), int(np.ceil(centre + MAIN_LOBE_BINS)) + 1
        known[lo:hi] = True
        if not band_hz[0] <= hz <= band_hz[1]:
            continue
        due = 20.0 * np.log10(amplitude * VOICE_PEAK * gain)
        # Anywhere under the lobe, not only at its middle: something louder may stand beside the line.
        found = _top_db(magnitude, lo + int(np.argmax(magnitude[lo:hi])))
        if amplitude < strongest * 10.0 ** ((READ_ABOVE_DB - foreign_limit_db) / 20.0):
            weak.append((10.0 ** (found / 20.0), 10.0 ** (due / 20.0), hz))
            continue
        read.append(dict(hz=hz, due_db=float(due), off_db=float(found - due)))
    if not read:
        raise ValueError("cross modulation: no line of it lies in the band")
    # By the power of all lines read: one that is off moves it by no more than its share.
    have, should = (sum(10.0 ** (level / 10.0) for level in levels)
                    for levels in ([line["due_db"] + line["off_db"] for line in read], [line["due_db"] for line in read]))
    level_db = float(10.0 * np.log10(max(have, 1e-30) / should))
    path = 10.0 ** (level_db / 20.0) if relative else 1.0
    if relative:
        for line in read:
            line["off_db"] -= level_db
    # What a weak line has too much or too little counts as foreign.
    beside = [(abs(found - path * due), hz) for found, due, hz in weak]
    foreign = (~known) & (freqs >= band_hz[0]) & (freqs <= band_hz[1])
    at = int(np.argmax(np.where(foreign, magnitude, 0.0)))
    largest, largest_hz = max([(float(magnitude[at]), float(freqs[at])), *beside])
    return {
        "lines": read,
        "worst": max(read, key=lambda line: abs(line["off_db"])),
        "foreign_db": float(20.0 * np.log10(path * strongest * VOICE_PEAK * gain / max(largest, 1e-15))),
        "foreign_hz": float(largest_hz),
        "level_db": level_db,
    }
