"""Whether every note of a held chord of saws sounds, as loud as the others, and no other note.

The notes of a chord share partials (C5 lies on every second one of C4), so
the level at a note's frequency alone says little. They are read from the
lowest up: nothing lies on the fundamental of the lowest, which gives its
level and phase; its whole series (the engine's saw, 1/m) is taken away, and
the next note is read from what is left. A note that is missing leaves
nothing to read there, whatever the others put on its partials.

A unison plays each note in several voices at known distances; they are
solved for together, and the note's level is the root of their powers' sum.

What is left at the end is searched at every other key for a note that should
not sound. There an expected partial may be off its series by PARTIAL_DB (the
engine's tables, src/dsp/mip_tables.zig): that share of the partials that lie
on a key is its floor.

Over a loop, its response is read from the partials of the lowest note that
no other note touches, against the engine's own take, and taken out.
"""

from __future__ import annotations

import numpy as np

from .unison_voices import SKIP_S, _db

KEPT_WITHIN_DB = 1.0    # a note of the chord: as loud as the others (one velocity, no key tracking)
GONE_DB = -60.0         # a note that is not of the chord: out of hearing under those that are
LEVEL_TOP_DB = 0.5      # the full score
PARTIAL_DB = 0.05       # a partial against its series
KEYS = range(24, 109)
TOP_SHARE = 0.45        # of the rate: up to where a series is taken away


def hz(key: int) -> float:
    return 440.0 * 2.0 ** ((key - 69) / 12.0)


class _Window:
    def __init__(self, size: int, sr: int):
        self.t = np.arange(size) / sr
        self.w = np.blackman(size)
        self.sum = float(self.w.sum())
        self.lobe_hz = 3.0 * sr / size   # half the width of a line

    def at(self, x: np.ndarray, freq: float) -> complex:
        return complex(2.0 * np.sum(x * self.w * np.exp(-2j * np.pi * freq * self.t)) / self.sum)

    def solve(self, x: np.ndarray, freqs: list[float]) -> np.ndarray:
        """The amplitudes of lines that stand closer than a line is wide."""
        b = np.array([self.at(x, f) for f in freqs])
        if len(freqs) == 1:
            return b
        g = np.array([[self.at(np.exp(2j * np.pi * fj * self.t), fi) / 2.0 for fj in freqs] for fi in freqs])
        return np.linalg.solve(g, b)


def _series(win: _Window, amplitude: complex, freq: float, sr: int) -> np.ndarray:
    """The engine's saw whose fundamental is `amplitude` (of a cosine): falling partials 1/m."""
    size, phase = abs(amplitude), float(np.angle(amplitude)) - np.pi / 2
    turn = 2.0 * np.pi * freq * win.t + phase
    # The engine's saw rises: -sum sin(m x) / m, x its phase.
    out = np.zeros(win.t.size)
    for m in range(1, int(TOP_SHARE * sr / freq) + 1):
        out -= np.sin(m * turn) / m
    return size * out


def _loop_gain(win: _Window, take: np.ndarray, engine: np.ndarray, keys: list[int]):
    """The loop's gain over frequency, from partials of the lowest key alone on their place."""
    low = hz(min(keys))
    free = [m for m in range(1, 40)
            if all(abs(m * low - n * hz(k)) > 2.0 * win.lobe_hz for k in keys if k != min(keys)
                   for n in range(1, int(m * low / hz(k)) + 2))]
    at = np.array([m * low for m in free])
    gain = np.array([abs(win.at(take, f)) / max(abs(win.at(engine, f)), 1e-12) for f in at])
    return lambda freq: float(np.interp(np.log(freq), np.log(at), gain))


def read(signal: np.ndarray, sr: int, keys: list[int], held_s: float, cents: tuple[float, ...] = (0.0,),
         engine: np.ndarray | None = None) -> dict:
    """`held_s`: how long the chord is held. `cents`: the voices of each note. `engine`: the engine's take of a loop's."""
    def held(x):
        x = np.asarray(x, dtype=np.float64)
        x = x.mean(axis=1) if x.ndim > 1 else x
        peak = float(np.abs(x).max()) if len(x) else 0.0
        if peak < 1e-3:
            return None
        first = int(np.argmax(np.abs(x) > 0.01 * peak))
        return x[first + int(SKIP_S * sr):min(len(x), first + int((held_s - 0.1) * sr))]

    keys = sorted(keys)
    x = held(signal)
    if x is None or len(x) < sr:
        return {"notes_ok": False, "notes_detail": "silent" if x is None else f"only {len(x) / sr:.2f} s held"}
    win = _Window(len(x), sr)
    gain = lambda freq: 1.0  # noqa: E731
    if engine is not None:
        own = held(engine)
        size = min(len(x), len(own)) if own is not None else 0
        if size < sr:
            return {"notes_ok": False, "notes_detail": "no take of the engine to compare the loop with"}
        x, win = x[:size], _Window(size, sr)
        gain = _loop_gain(win, x, own[:size], keys)

    rest, levels = x.copy(), {}
    for key in keys:
        freqs = [hz(key) * 2.0 ** (c / 1200.0) for c in cents]
        voices = win.solve(rest, freqs)
        levels[key] = float(np.sqrt(np.sum(np.abs(voices) ** 2))) / gain(hz(key))
        for amplitude, freq in zip(voices, freqs):
            rest -= _series(win, amplitude, freq, sr)
    # Against the middle of them: one note off does not put the others off.
    ref = float(np.median(list(levels.values())))
    off = {k: _db(a / ref) if ref > 0 else -240.0 for k, a in levels.items()}
    worst = max(off, key=lambda k: abs(off[k]))

    slack = 10.0 ** (PARTIAL_DB / 20.0) - 1.0
    others, loudest = [], (-240.0, None)
    for key in KEYS:
        if key in keys:
            continue
        place = hz(key)
        on_it = sum(1.0 / m for k in keys for c in cents for m in [max(1, round(place / (hz(k) * 2.0 ** (c / 1200.0))))]
                    if abs(m * hz(k) * 2.0 ** (c / 1200.0) - place) < win.lobe_hz)
        found = _db(abs(win.at(rest, place)) / gain(place) / ref) if ref > 0 else 0.0
        if found > max(GONE_DB, _db(slack * on_it)):
            others.append(key)
        loudest = max(loudest, (found, key), key=lambda a: a[0])
    ok = abs(off[worst]) <= KEPT_WITHIN_DB and not others
    return {
        "notes_ok": ok, "notes_off_db": abs(off[worst]), "note_levels_db": off, "other_notes": others,
        "notes_detail": (f"{len(keys)} notes, key {worst} off the others by {off[worst]:+.2f} dB (within {KEPT_WITHIN_DB:.0f}, "
                         f"10 within {LEVEL_TOP_DB}), " + (f"keys {others} sound too" if others else
                         f"no other note (key {loudest[1]} {loudest[0]:.0f} dB)")),
    }
