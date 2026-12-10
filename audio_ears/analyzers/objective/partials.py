"""The partials of a steady tone, read where they are: level and phase of each.

Each partial is read at its very frequency (the transform of the take at
k times the note, not the nearest bin), through a Kaiser window whose side
lobes lie about 150 dB down: no scalloping, and a line a few hertz away does
not reach into it. That needs the note to a small fraction of a hertz
(pitch.fundamental_hz gives it).

Two oscillators on the left and on the right are compared partial by
partial against a reference take of the same notes: what moved between them
in time (a fraction of a sample shows in the phases of the high partials)
and in level.
"""
from __future__ import annotations

import numpy as np

# As in harmonics.py: side lobes about 150 dB down, the main lobe 7 bins to either side.
KAISER_BETA = 21.0


def line_phasors(signal: np.ndarray, sr: int, freqs_hz) -> np.ndarray:
    """The complex amplitude of the line at each of `freqs_hz`: a cos(2 pi f t + p) reads a e^(i p), t from the first sample."""
    x = np.asarray(signal, dtype=np.float64)
    if len(x) < 1024:
        raise ValueError(f"too short to read lines: {len(x)} samples")
    window = np.kaiser(len(x), KAISER_BETA)
    weighted = x * window
    scale = 2.0 / window.sum()
    t = np.arange(len(x)) / float(sr)
    return np.array([scale * np.dot(weighted, np.exp(-2j * np.pi * f * t)) for f in np.atleast_1d(freqs_hz)])


def partial_numbers(f0_hz: float, sr: int, top_hz: float) -> np.ndarray:
    """1, 2, ... up to the last partial at or below `top_hz` and below half the rate."""
    top = min(top_hz, 0.499 * sr)
    return np.arange(1, int(np.floor(top / f0_hz)) + 1)


def harmonic_levels_db(signal: np.ndarray, sr: int, f0_hz: float, top_hz: float) -> np.ndarray:
    """The level of each partial of the note `f0_hz` up to `top_hz`, dB re full scale (a sine of amplitude 1 reads 0)."""
    k = partial_numbers(f0_hz, sr, top_hz)
    amplitude = np.abs(line_phasors(signal, sr, k * f0_hz))
    return 20.0 * np.log10(np.maximum(amplitude, 1e-30))


def left_right_change(reference: tuple[np.ndarray, np.ndarray], other: tuple[np.ndarray, np.ndarray], sr: int,
                      f0_hz: float, *, delay_top_hz: float = 18000.0, level_top_hz: float = 10000.0,
                      floor_db: float = 60.0) -> dict:
    """How the right channel moved against the left from the take `reference` to the take `other`.

    Both takes hold the same note on the left and on the right (two
    oscillators of the same pitch); how they lie against each other at the
    start of a note cancels, only what changed between the takes is left.

    Returns `delay_samples` (how much later the right comes against the left
    in `other` than in `reference`, from the phases of the partials up to
    `delay_top_hz`: a delay of d is a phase of 2 pi k f0 d / sr at partial k),
    `level_db` (the change of the right's level against the left's at the
    partial where it changed most, up to `level_top_hz`), `at_partial` (that
    partial), `reference_level_db` (left over right at the fundamental of the
    reference) and `partials` (how many the delay rests on). Partials more
    than `floor_db` under the strongest are left out.
    """
    k = partial_numbers(f0_hz, sr, delay_top_hz)
    freqs = k * f0_hz
    rl, rr = (line_phasors(channel, sr, freqs) for channel in reference)
    ol, orr = (line_phasors(channel, sr, freqs) for channel in other)
    amplitudes = np.abs(np.vstack([rl, rr, ol, orr]))
    heard = np.all(amplitudes >= amplitudes.max(axis=1, keepdims=True) * 10 ** (-floor_db / 20.0), axis=0)
    # The partials from the first on without a gap: the phases are unwrapped from one to the next.
    keep = int(np.argmin(heard)) if not heard.all() else len(heard)
    if keep < 2:
        raise ValueError("fewer than two partials on both sides: no tone to compare")
    k, rl, rr, ol, orr = k[:keep], rl[:keep], rr[:keep], ol[:keep], orr[:keep]
    turned = (orr / ol) / (rr / rl)
    phase = np.unwrap(np.angle(turned))
    weight = np.abs(ol) * np.abs(orr)
    slope = float(np.sum(weight * k * phase) / np.sum(weight * k * k))
    delay = -slope / (2.0 * np.pi * f0_hz / sr)
    in_level = k * f0_hz <= level_top_hz
    level = 20.0 * np.log10(np.abs(turned[in_level]))
    worst = int(np.argmax(np.abs(level)))
    return {
        "delay_samples": float(delay),
        "level_db": float(level[worst]),
        "at_partial": int(k[in_level][worst]),
        "reference_level_db": float(20.0 * np.log10(np.abs(rl[0]) / np.abs(rr[0]))),
        "partials": int(keep),
    }
