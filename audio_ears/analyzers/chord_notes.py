"""Whether every note of a held chord of saws sounds, at the level it has to have, and nothing else.

The notes of a chord share partials (C5 lies on every second one of C4), so
the level at a note's frequency alone says little. They are read from the
lowest up: nothing lies on the fundamental of the lowest, which gives its
level and phase; its whole series (the engine's saw, 1/m) is taken away, and
the next note is read from what is left. A note that is missing leaves
nothing to read there, whatever the others put on its partials.

A unison plays each note in several voices at known distances; they are
solved for together, and the note's level is the root of their powers' sum.

The level of a note is known: one voice at the velocity and the master of the
take. Held against that, a chord that is too soft as a whole or has lost a
channel fails; and the loudest note is held against the softest, so that two
groups of notes do not hide behind the middle between them.

What is left at the end is searched for a line that should not be there, on
the keys and between them. An expected partial may be off its series by
PARTIAL_DB (the engine's tables, src/dsp/mip_tables.zig): that share of the
partials that lie at a place is its floor.

Over a loop, its response, in level and in phase, is read from the partials
of the chord against the engine's own take, and taken out before anything is
read. The phase matters more than the level: converters turn it by a few
degrees between 100 Hz and 4 kHz, and a series taken away 2 degrees off leaves
a thirtieth of each partial behind, which the search then hears as a key. A
converter's response is smooth, so a smooth curve is laid through the partials
and those that stand off it are left out: what only the loop has stays in the
take. A curve that is not nearly flat is no converter's, and fails: taken out
like the rest, a loop that lost 3 dB an octave got the full score. The loop's gain and its hum are not the synth's: there the notes are
held against each other alone, and the search is on the keys. The engine's own
take answers the rest.
"""

from __future__ import annotations

import numpy as np

from .unison_voices import SKIP_S, _db

KEPT_WITHIN_DB = 1.0    # a note of the chord: against its level, and the loudest against the softest (one velocity, no key tracking)
GONE_DB = -60.0         # a note that is not of the chord: out of hearing under those that are
LEVEL_TOP_DB = 0.5      # the full score
PARTIAL_DB = 0.05       # a partial against its series
LOOP_TURN_DEG = 10.0    # of a loop's phase off a plain delay: what the converters' coupling does, 5 measured. Its level is held
                        # to KEPT_WITHIN_DB off its middle and LEVEL_TOP_DB for the full score, as the notes are; 0.1 dB measured
KEYS = range(24, 109)
TOP_SHARE = 0.45        # of the rate: up to where a series is taken away
LOOP_TOP = 1.3          # over the highest key: up to where a loop's response is read
LOOP_BENDS = 1.3        # an octave: how far the curve through it may bend. 6 terms over 4.4 octaves and 7 over 5.4 leave less than
                        # 0.006 dB of the loop on three chords, one less leaves 0.03; more of them follow a note that is wrong
LOOP_STRAY = 1e-3       # a partial further off the curve than this (0.01 dB, 0.06 degrees) counts less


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
    # The engine's saw rises: -sum sin(m x) / m, x its phase. Summed from the highest partial down.
    turn, out = np.exp(1j * (2.0 * np.pi * freq * win.t + phase)), np.zeros(win.t.size, dtype=complex)
    for m in range(int(TOP_SHARE * sr / freq), 0, -1):
        out = (out + 1.0 / m) * turn
    return -size * out.imag


def _without_loop(win: _Window, take: np.ndarray, engine: np.ndarray, sr: int, keys: list[int]) -> tuple[np.ndarray, float, float]:
    """`take` as it went into the loop: the response is a smooth curve through the partials' ratios to the engine's take.
    And how far that curve is from a cable's: dB off its middle, degrees off a delay (of either polarity)."""
    top = LOOP_TOP * hz(KEYS[-1])
    at = np.array(sorted({m * hz(k) for k in keys for m in range(1, int(top / hz(k)) + 1)}))
    both = np.stack([engine, take]) * win.w
    sent, heard = np.array([both @ np.exp(-2j * np.pi * f * win.t) for f in at]).T
    there = np.abs(sent) > 1e-3 * np.abs(sent).max()
    at, sent, heard = at[there], sent[there], heard[there]
    ratio = np.where(np.abs(heard) > 1e-6 * np.abs(sent), heard / sent, 1e-6)
    order = int(np.ceil(LOOP_BENDS * np.log2(at[-1] / at[0])))
    # From the lowest up: the phase goes on from one partial to the next.
    value = np.log(np.abs(ratio)) + 1j * np.unwrap(np.angle(ratio))

    def basis(freq):
        x = np.clip(np.log(freq / at[0]) / np.log(at[-1] / at[0]), 0.0, 1.0) * 2.0 - 1.0
        # A delay is a line over the frequency, what the filters do a curve over its logarithm.
        return np.column_stack([np.polynomial.chebyshev.chebvander(x, order), np.clip(freq, at[0], at[-1]) / at[-1]])

    # Least distances first, then without those that stand far off the rest.
    rows, weight = basis(at), np.ones(at.size)
    for turn in range(60):
        fit = np.linalg.lstsq(rows * weight[:, None], value * weight, rcond=None)[0]
        off = np.abs(value - rows @ fit)
        if turn < 40:
            weight = 1.0 / np.sqrt(np.maximum(off, 1e-6))
        else:
            weight = np.clip(1.0 - (off / max(6.0 * float(np.median(off)), LOOP_STRAY)) ** 2, 0.0, 1.0)
    level, phase = (rows @ fit).real, (rows @ fit).imag
    phase = phase - np.pi * np.round(np.polyfit(at, phase, 1)[1] / np.pi)
    turned = float(np.degrees(np.abs(phase - at * (at @ phase) / (at @ at)).max()))
    f = np.fft.rfftfreq(take.size, 1.0 / sr)
    clean = np.fft.irfft(np.fft.rfft(take) * np.exp(-(basis(np.maximum(f, 1e-3)) @ fit)), take.size)
    return clean, float(np.abs(level - np.median(level)).max()) * 20.0 / np.log(10.0), turned


def _line_between(win: _Window, rest: np.ndarray, sr: int, keys: list[int], cents: tuple[float, ...],
                  ref: float, slack: float) -> tuple[float, float] | None:
    """The line of what is left that stands furthest above its floor, with its level against a note: (Hz, dB) or None."""
    f = np.fft.rfftfreq(rest.size, 1.0 / sr)
    found = 2.0 * np.abs(np.fft.rfft(rest * win.w)) / win.sum / ref
    floor = np.full(f.size, 10.0 ** (GONE_DB / 20.0))
    share = np.zeros(f.size)
    low, high = hz(KEYS[0]), hz(KEYS[-1])
    for key in keys:
        for c in cents:
            base = hz(key) * 2.0 ** (c / 1200.0)
            m = np.arange(1, int(high / base) + 2)
            for k in m:
                share[(f > k * base - win.lobe_hz) & (f < k * base + win.lobe_hz)] += 1.0 / k
    over = found / np.maximum(floor, slack * share)
    over[(f < low) | (f > high)] = 0.0
    at = int(np.argmax(over))
    return (float(f[at]), _db(found[at])) if over[at] > 1.0 else None


def read(signal: np.ndarray, sr: int, keys: list[int], held_s: float, cents: tuple[float, ...] = (0.0,),
         engine: np.ndarray | None = None, level: float | None = None) -> dict:
    """`held_s`: how long the chord is held. `cents`: the voices of each note. `engine`: the engine's take of a loop's.
    `level`: the fundamental each note has to have (the root of its voices' powers), without a loop."""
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
    bent, turned = 0.0, 0.0
    if engine is not None:
        own = held(engine)
        size = min(len(x), len(own)) if own is not None else 0
        if size < sr:
            return {"notes_ok": False, "notes_detail": "no take of the engine to compare the loop with"}
        win = _Window(size, sr)
        x, bent, turned = _without_loop(win, x[:size], own[:size], sr, keys)

    rest, levels = x.copy(), {}
    for key in keys:
        freqs = [hz(key) * 2.0 ** (c / 1200.0) for c in cents]
        voices = win.solve(rest, freqs)
        levels[key] = float(np.sqrt(np.sum(np.abs(voices) ** 2)))
        for amplitude, freq in zip(voices, freqs):
            rest -= _series(win, amplitude, freq, sr)
    # Against the middle of them: one note off does not put the others off.
    ref = float(np.median(list(levels.values())))
    off = {k: _db(a / ref) if ref > 0 else -240.0 for k, a in levels.items()}
    worst = max(off, key=lambda k: abs(off[k]))
    apart = max(off.values()) - min(off.values())
    whole = _db(ref / level) if level and engine is None else None
    # The furthest of three: the loudest from the softest, and either of the two from where a note has to be.
    furthest = max([apart] + ([abs(whole + o) for o in off.values()] if whole is not None else []))

    slack = 10.0 ** (PARTIAL_DB / 20.0) - 1.0
    others, loudest = [], (-240.0, None)
    for key in KEYS:
        if key in keys:
            continue
        place = hz(key)
        on_it = sum(1.0 / m for k in keys for c in cents for m in [max(1, round(place / (hz(k) * 2.0 ** (c / 1200.0))))]
                    if abs(m * hz(k) * 2.0 ** (c / 1200.0) - place) < win.lobe_hz)
        found = _db(abs(win.at(rest, place)) / ref) if ref > 0 else 0.0
        if found > max(GONE_DB, _db(slack * on_it)):
            others.append(key)
        loudest = max(loudest, (found, key), key=lambda a: a[0])
    between = _line_between(win, rest, sr, keys, cents, ref, slack) if engine is None and ref > 0 else None
    flat = bent <= KEPT_WITHIN_DB and turned <= LOOP_TURN_DEG
    ok = furthest <= KEPT_WITHIN_DB and not others and between is None and flat
    return {
        "notes_ok": ok, "notes_off_db": furthest, "notes_apart_db": apart, "note_levels_db": off, "chord_level_db": whole, "other_notes": others,
        "line_between_hz": between[0] if between else None, "loop_bent_db": bent, "loop_turned_deg": turned,
        "notes_detail": (f"{len(keys)} notes {apart:.2f} dB apart, key {worst} off their middle by {off[worst]:+.2f} dB"
                         + (f", the chord {whole:+.2f} dB from its level" if whole is not None else "")
                         + f" (within {KEPT_WITHIN_DB:.0f}, 10 within {LEVEL_TOP_DB}), "
                         + (f"keys {others} sound too" if others else
                            f"a line at {between[0]:.1f} Hz that belongs to no note ({between[1]:.0f} dB)" if between else
                            f"no other note (key {loudest[1]} {loudest[0]:.0f} dB)")
                         + ("" if engine is None else
                            f"; the loop is {bent:.2f} dB and {turned:.1f} degrees off a straight cable (within {KEPT_WITHIN_DB:.0f} and {LOOP_TURN_DEG:.0f}, 10 within {LEVEL_TOP_DB} dB)"
                            + ("" if flat else ": THE LOOP IS BROKEN"))),
    }
