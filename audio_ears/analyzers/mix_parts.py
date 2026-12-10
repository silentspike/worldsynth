"""Whether every oscillator of a mix sounds at the level the mixer gives it.

What a part has to be is computed, not recorded: the level of one voice, the
velocity, the master, the mixer's law (engine.zig, mixer_gain) and the Fourier
series of its wave (src/dsp/mip_tables.zig, amplitude).

Parts of one pitch share their partials. In the phase mode "fixed" each
oscillator leaves at a phase of its own, the same at every strike of a key
(voice_manager.zig, fixed_phase_for): how far apart the parts stand is known,
and one time is common to all of them. That time is searched, the levels
follow from least squares. A square and a triangle have odd partials only, 1/m
and 1/m^2, a saw has all.

Parts that leave at the SAME phase would leave one thing open in a held note.
A saw and a square of the same level and phase ARE a saw half a period later,
sample for sample:

    a saw(p) + b square(p) + c triangle(p)
  = a saw(q) + (a - b) square(q) - c triangle(q),   q = p + 1/2

Then the start of the note settles it; a take that does not hold it gets the
worse reading.

Over a loop, its response is taken from the lone saw recorded over it against
the engine's own, partial by partial.
"""

from __future__ import annotations

import numpy as np

from .chord_notes import _Window
from .unison_voices import SKIP_S, VOICE_PEAK, _db

WITHIN_DB = 1.0         # a part against what it has to be, as a note of a chord
TOP_DB = 0.5            # the full score
PARTIALS = 16
BANDS = ((50.0, 300.0), (300.0, 3000.0), (3000.0, 15000.0))


def series(wave: str, m: int) -> float:
    """The sine of partial m of a wave of peak 1."""
    odd = m % 2 == 1
    if wave == "saw":
        return -2.0 / (np.pi * m)
    if wave == "square":
        return 4.0 / (np.pi * m) if odd else 0.0
    if wave == "triangle":
        return (1.0 if (m // 2) % 2 == 0 else -1.0) * 8.0 / (np.pi * m) ** 2 if odd else 0.0
    return 1.0 if m == 1 else 0.0


def start_phase(note: int, oscillator: int) -> float:
    """Where oscillator 1, 2 or 3 leaves at each strike of this key in the phase mode "fixed", in periods."""
    x = (note * 0x9E3779B9 + {1: 0x12345678, 2: 0x87654321, 3: 0xA5A5A5A5}[oscillator]) & 0xFFFFFFFF
    x = ((x ^ (x >> 16)) * 0x85EBCA6B) & 0xFFFFFFFF
    return ((x ^ (x >> 13)) >> 8) / 0xFFFFFF


def mixer_gain(levels: list[float]) -> float:
    """The mixer's law, from its description and not read from the engine: the levels are plain gains up to
    the power of one oscillator at full level; beyond that the mix is held at that power."""
    power = sum(min(max(level, 0.0), 1.0) ** 2 for level in levels)
    return 1.0 / np.sqrt(power) if power > 1.0 else 1.0


class _Take:
    """The held part of a take; its time runs from the start of the note if the take holds it."""

    def __init__(self, signal: np.ndarray, sr: int):
        x = np.asarray(signal, dtype=np.float64)
        x = x.mean(axis=1) if x.ndim > 1 else x
        peak = float(np.abs(x).max()) if len(x) else 0.0
        self.silent = peak < 1e-3
        first = 0 if self.silent else int(np.argmax(np.abs(x) > 0.01 * peak))
        # A take that starts in the middle of the note has sound in its first millisecond.
        self.has_start = first > int(0.01 * sr)
        self.x = x[first + int(SKIP_S * sr):]
        self.sr, self.from_s = sr, (int(SKIP_S * sr)) / sr

    def partials(self, freqs: list[float]) -> np.ndarray:
        """The lines at `freqs` (amplitude and phase of a cosine at the start of the note), solved for together."""
        win = _Window(len(self.x), self.sr)
        found = np.array([win.at(self.x, f) for f in freqs])
        between = {}
        g = np.zeros((len(freqs), len(freqs)), dtype=complex)
        for i, a in enumerate(freqs):
            for j, b in enumerate(freqs):
                apart = round(b - a, 9)
                if apart not in between:
                    between[apart] = complex(np.sum(win.w * np.exp(2j * np.pi * apart * win.t)) / win.sum)
                g[i, j] = between[apart]
        return np.linalg.solve(g, found) * np.exp(-2j * np.pi * np.array(freqs) * self.from_s)


def _fit(lines: np.ndarray, parts: list[dict], phase: float) -> tuple[float, np.ndarray]:
    """(what is left of the lines' power, the level of each part) with the mix `phase` periods on from its start."""
    m = np.arange(1, len(lines) + 1)
    turned = lines * 1j * np.exp(-2j * np.pi * m * phase)
    s = np.array([[series(p["wave"], k) * np.exp(2j * np.pi * k * p["start"]) for p in parts] for k in m])
    s, turned = np.vstack([s.real, s.imag]), np.concatenate([turned.real, turned.imag])
    levels, *_ = np.linalg.lstsq(s, turned, rcond=None)
    return float(np.sum((turned - s @ levels) ** 2)), levels


def _readings(lines: np.ndarray, parts: list[dict]) -> list[tuple[float, np.ndarray]]:
    """The phases (with their levels) that explain the lines: one, or two half a period apart."""
    def best(around: float, width: float) -> float:
        for _ in range(4):
            at = around + np.linspace(-width, width, 257)
            around = float(at[np.argmin([_fit(lines, parts, p)[0] for p in at])])
            width /= 64.0
        return around
    first = best(0.5, 0.5)
    power = float(np.sum(np.abs(lines) ** 2))
    found = [(p, *_fit(lines, parts, p)) for p in (first, best(first + 0.5, 1.0 / 256.0))]
    least = found[0][1]
    return [(p % 1.0, levels) for p, left, levels in found if left <= max(4.0 * least, 1e-4 * power)]


def read(signal: np.ndarray, sr: int, hz: float, parts: list[dict], gain: float,
         loop: tuple[np.ndarray, np.ndarray] | None = None) -> dict:
    """`parts`: name, wave, ratio (to `hz`), level (0 to 1), start (the phase it leaves at, in periods). `gain`: of velocity and master together.
    `loop`: the lone saw at `hz` as the loop returns it, and as the engine made it."""
    take = _Take(signal, sr)
    if take.silent or len(take.x) < sr // 2:
        return {"parts_ok": False, "parts_detail": "silent" if take.silent else f"only {len(take.x) / sr:.2f} s held"}
    wanted = VOICE_PEAK * gain * mixer_gain([p["level"] for p in parts])
    pitches: dict[float, list[dict]] = {}
    for part in parts:
        pitches.setdefault(part["ratio"], []).append(part)
    places = [(ratio, m) for ratio, group in pitches.items()
              for m in range(1, 2 if all(p["wave"] == "sine" for p in group) else PARTIALS + 1)]
    lines = take.partials([hz * ratio * m for ratio, m in places])

    if loop is not None:
        over, own = _Take(loop[0], sr), _Take(loop[1], sr)
        if over.silent or own.silent:
            return {"parts_ok": False, "parts_detail": "no lone saw to read the loop's response from"}
        at = [hz * m for m in range(1, PARTIALS + 1)]
        response = over.partials(at) / own.partials(at)
        # A part an octave down has no line in the lone saw: it takes the size of the first one.
        lines = np.array([c / (response[m - 1] if round(ratio, 2) == 1.0 else abs(response[0]))
                          for c, (ratio, m) in zip(lines, places)])

    readings = [[]]     # each a list of (part, phase, level against what it has to be)
    open_question = False
    for ratio, group in pitches.items():
        mine = np.array([c for c, (r, _) in zip(lines, places) if r == ratio])
        if [p["wave"] for p in group] == ["sine"]:
            at = np.angle(mine[0]) / (2 * np.pi) + 0.25 - group[0]["start"]
            ways = [(float(at % 1.0), np.array([abs(mine[0])]))]
        else:
            ways = _readings(mine, group)
            if take.has_start:
                # The take begins with the note: the reading nearest to its start.
                ways = sorted(ways, key=lambda w: min(w[0], 1.0 - w[0]))[:1]
            else:
                upright = [w for w in ways if all(a > -0.5 * wanted * p["level"] for a, p in zip(w[1], group))]
                ways = upright or ways[:1]
            open_question |= len(ways) > 1
        readings = [known + [(part, phase, float(level)) for part, level in zip(group, levels)]
                    for known in readings for phase, levels in ways]

    def off(entry):
        part, _, level = entry
        return _db(level / (wanted * part["level"])) if level > 0.0 else -240.0
    reading = max(readings, key=lambda r: max(abs(off(e)) for e in r))
    levels = {part["name"]: off((part, phase, level)) for part, phase, level in reading}
    worst = max(levels, key=lambda name: abs(levels[name]))

    # The mix as computed, at the phases found: its bands are what the take's have to be.
    t = take.from_s + np.arange(len(take.x)) / sr
    computed = np.zeros(len(t))
    for part, phase, _ in reading:
        f = hz * part["ratio"]
        for m in range(1, int(0.42 * sr / f) + 1):
            if s := series(part["wave"], m):
                computed += wanted * part["level"] * s * np.sin(2 * np.pi * m * (f * t + phase + part["start"]))
    f = np.fft.rfftfreq(len(t), 1.0 / sr)
    w = np.blackman(len(t))
    have, want = np.abs(np.fft.rfft(take.x * w)) ** 2, np.abs(np.fft.rfft(computed * w)) ** 2
    bands = {}
    for low, high in BANDS if loop is None else ():
        inside = (f >= low) & (f < high)
        # A band the computed mix leaves empty is not compared (the lone sub).
        if want[inside].sum() > 1e-8 * want.sum():
            bands[f"{low:.0f}-{high:.0f} Hz"] = 10.0 * float(np.log10(max(have[inside].sum(), 1e-30) / want[inside].sum()))
    band = max(bands, key=lambda b: abs(bands[b])) if bands else None
    furthest = max([abs(levels[worst])] + ([abs(bands[band])] if band else []))
    return {
        "parts_ok": furthest <= WITHIN_DB, "parts_off_db": furthest, "part_levels_db": levels, "bands_off_db": bands,
        "two_readings": open_question,
        "parts_detail": ", ".join(f"{name} {db:+.2f} dB" for name, db in levels.items())
        + f" against the mixer's law (within {WITHIN_DB:.0f}, 10 within {TOP_DB})"
        + (f", band {band} {bands[band]:+.2f} dB" if band else "")
        + ("; the take does not hold the start of the note: a saw and a square alone are two readings" if open_question else ""),
    }
