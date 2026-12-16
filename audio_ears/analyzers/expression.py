"""Pitch and level of two notes of a unison patch while one of them is played with MPE expression (O24, #359).

The take: two saws of three unison voices each, on member channels 2 and 3,
in 19 equal steps to the octave, with a pulse of the timbre that runs on
(`Motion`). Channel 2 bends, presses or slides twice; channel 3 does
nothing. Asked is what a player hears: the pitch and the level of each note
in the three stretches before, between and after the two changes.

Three voices 12 cents apart beat, so no peak of a spectrum is the pitch and
no level is steady. Both are fitted: the lines of all voices are known but
for one offset per note (the pitch) and their amplitudes, each of which may
drift over the stretch (a slope, for the timbre that moves). The level is
held against the same stretch of a take without expression (`plain`),
whose voices beat and whose timbre moves the same way.

On calculated takes: pitch within 0.6 ct, the level of the note played
within 0.05 dB, of the other within 0.013 dB; a bend 5 ct short reads
-4.9 to -5.2 ct. The two keys have no partial in common, bent or not
(28 steps of 19 apart, 2.78): with C4 and C6 the fourth partial of the
bent note leaves the other's fundamental, which read as 1.1 dB.
"""
from __future__ import annotations

import numpy as np
from scipy.signal import decimate

# s after the onset of the notes; the changes are at 1.0 and 2.0.
STRETCHES = ((0.10, 0.90), (1.10, 1.90), (2.10, 2.90))
CHANGES_S = (1.0, 2.0)
PARTIALS = (3, 1)        # how many partials of the lower and of the upper note are fitted
FOUND_WITHIN_CT = 32.0   # further off, the note is not where it should be, and is searched no further
# The search for the pitch narrows: (+-ct, places). The first looks everywhere a note is looked for: of three voices 12
# ct apart, 15 ct off, two lie near where others should be, and a search of +-8 ct read that as 5 ct.
SPANS_CT = ((FOUND_WITHIN_CT, 33), (2.0, 9), (0.5, 9))
# The partials that are fitted lie under 1 kHz: the pitch is sought at 6 kHz, in an eighth of the samples.
SOUGHT_AT_HZ = 6000
# Whether a note is there at all, not how loud: its fundamentals against a sine of the whole stretch's level. Two notes
# struck alike read -5 dB each (the rest is their other partials). The takes put 6 dB between the two at most (slide at
# its bottom, pressed full), so the softer one reads -9: 21 dB over this, and one that is not there reads -90 in the
# noise of a converter. What lies between is there and too soft, which the levels say: `apart_db`, and those against
# the take without expression.
THERE_DB = -30.0


def _lines(hz: tuple[float, float], offsets_ct: tuple[float, float], detune_ct: tuple[float, ...]) -> list[float]:
    return [f * k * 2.0 ** ((offset + d) / 1200.0) for f, offset, count in zip(hz, offsets_ct, PARTIALS)
            for k in range(1, count + 1) for d in detune_ct]


def _fit(x: np.ndarray, sr: float, lines: list[float]) -> tuple[float, np.ndarray]:
    """(what is left over, the amplitude of each line) with every line free in amplitude, phase and their slope."""
    n = len(x)
    t = np.arange(n) / sr
    middle = t - t[-1] / 2.0
    w = np.hanning(n)
    columns = [w]
    for f in lines:
        c, s = w * np.cos(2.0 * np.pi * f * t), w * np.sin(2.0 * np.pi * f * t)
        columns += [c, s, c * middle, s * middle]
    m = np.stack(columns, axis=1)
    y = x * w
    # The normal equations: some 50 columns against thousands of rows, and well apart.
    coef = np.linalg.solve(m.T @ m, m.T @ y)
    rest = y - m @ coef
    return float(rest @ rest), np.hypot(coef[1::4], coef[2::4])


def read_stretch(x: np.ndarray, sr: int, hz: tuple[float, float], detune_ct: tuple[float, ...]) -> dict:
    """Cents off `hz` and amplitude of each of the two notes in this stretch."""
    x = np.asarray(x, dtype=np.float64)
    slower = max(1, sr // SOUGHT_AT_HZ)
    sought = decimate(x, slower, ftype="fir", zero_phase=True) if slower > 1 else x
    offsets = [0.0, 0.0]
    for span, points in SPANS_CT:
        for note in (0, 1):
            grid = offsets[note] + np.linspace(-span, span, points)
            left = []
            for at in grid:
                trial = (at, offsets[1]) if note == 0 else (offsets[0], at)
                left.append(_fit(sought, sr / slower, _lines(hz, trial, detune_ct))[0])
            i = int(np.argmin(left))
            if 0 < i < points - 1:
                bend = left[i - 1] - 2.0 * left[i] + left[i + 1]
                step = 0.5 * (left[i - 1] - left[i + 1]) / bend if bend > 0.0 else 0.0
            else:
                step = 0.0  # at the edge: the next, narrower search goes on from there
            offsets[note] = float(grid[i] + step * (grid[1] - grid[0]))
    _left, amplitudes = _fit(x, sr, _lines(hz, tuple(offsets), detune_ct))
    v = len(detune_ct)
    first_of_upper = PARTIALS[0] * v
    return {"cents": tuple(offsets),
            "level": (float(np.sqrt(np.sum(amplitudes[:v] ** 2))),
                      float(np.sqrt(np.sum(amplitudes[first_of_upper:first_of_upper + v] ** 2))))}


def onset_of(x: np.ndarray, floor_share: float = 0.01) -> int | None:
    """The first sample above a hundredth of the peak; None for silence."""
    peak = float(np.max(np.abs(x))) if len(x) else 0.0
    return int(np.argmax(np.abs(x) > floor_share * peak)) if peak > 1e-3 else None


def read(x: np.ndarray, plain: np.ndarray, sr: int, hz: tuple[float, float], detune_ct: tuple[float, ...],
         wanted: list[tuple[float, float]], onset: int | None = None, plain_onset: int | None = None) -> dict:
    """What each note did against `wanted`, for each stretch (cents of the bend, dB of the level) of the note played.

    `onset`: where the notes begin, when it was read from a cleaner copy (the
    loop's take holds the converter's noise before them).
    """
    onset = onset_of(x) if onset is None else onset
    plain_onset = onset_of(plain) if plain_onset is None else plain_onset
    if onset is None or plain_onset is None:
        return {"ok": False, "why": "silent" if onset is None else "the take without expression is silent"}
    rows = []
    for (lo, hi), (cents, db) in zip(STRETCHES, wanted):
        pieces = []
        for signal, start in ((x, onset), (plain, plain_onset)):
            piece = signal[start + int(lo * sr):start + int(hi * sr)]
            if len(piece) < int((hi - lo) * sr) - 1:
                return {"ok": False, "why": f"the take ends {len(signal) / sr - start / sr:.2f} s after its onset, {hi:g} s are read"}
            pieces.append(piece)
        bent = (hz[0] * 2.0 ** (cents / 1200.0), hz[1])
        played, rest = read_stretch(pieces[0], sr, bent, detune_ct), read_stretch(pieces[1], sr, hz, detune_ct)
        for at, signal, found in (("", pieces[0], played), (" without expression", pieces[1], rest)):
            whole = np.sqrt(2.0 * np.mean(np.square(signal)))
            for note, level in zip(("lower", "upper"), found["level"]):
                if level <= 10.0 ** (THERE_DB / 20.0) * whole:
                    return {"ok": False, "why": f"the {note} note is not in the take{at} from {lo:g} to {hi:g} s, "
                                                 f"looked for within {FOUND_WITHIN_CT:g} ct of where it should be"}
        against = [20.0 * np.log10(max(a, 1e-12) / max(b, 1e-12)) for a, b in zip(played["level"], rest["level"])]
        rows.append({"cents": played["cents"], "db": (float(against[0] - db), float(against[1])),
                     # The two are struck alike: what both takes have too soft is 0 dB off in either.
                     "apart_db": float(20.0 * np.log10(rest["level"][1] / rest["level"][0]))})
    return {"ok": True, "stretches": rows}


def one_note(x: np.ndarray, sr: int, hz: float, frame_s: float = 0.02) -> tuple[float, np.ndarray]:
    """Cents off `hz` of a sine, and its amplitude every 20 ms (by projection, in pieces of three periods or more)."""
    x = np.asarray(x, dtype=np.float64)
    t = np.arange(len(x)) / sr
    turned = x * np.exp(-2j * np.pi * hz * t)
    n = max(int(frame_s * sr), int(3.0 * sr / hz))
    w = np.hanning(n)
    starts = np.arange(0, len(x) - n + 1, n // 2)
    frames = np.array([2.0 * np.sum(w * turned[i:i + n]) / np.sum(w) for i in starts])
    if len(frames) < 2 or not np.all(np.abs(frames) > 0.0):
        return float("nan"), np.abs(frames)
    slope = np.polyfit(starts / sr, np.unwrap(np.angle(frames)), 1)[0] / (2.0 * np.pi)
    if abs(slope) > sr / (4.0 * (n // 2)):
        return float("nan"), np.abs(frames)  # too far off for the phase between frames to say by how much
    return float(1200.0 * np.log2((hz + slope) / hz)), np.abs(frames)
