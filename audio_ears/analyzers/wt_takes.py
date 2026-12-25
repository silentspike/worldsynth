"""The wavetable takes whose sound is computed: a table of the user's, one imported from a file, the position on its way.

What comes out is held against the sine series that was set, or against the
transport between the factory's key frames (suites/wt_morph.py has the
model and the limits; they are the same requirement here).
"""
from __future__ import annotations

import numpy as np

from ..core.reading import Reading, at_most, near
from .wt_way import left_over, pitch_room

WINDOW_S = 0.06          # 6.6 periods of 110 Hz; on the slow way the position moves 3 % of the table in it
PARTIALS = 30
# What is read after the end of a way (wt_way.left_over).
AFTER_S = 0.15
# The position is sent step by step from outside: where it is at a moment is known to the 20 ms the takes
# allow (core/take_events.py) and one step of the smoothing that follows it. One lag for the whole take.
LAG_S = (-0.02, 0.05)
OSC_ZIG = "src/engine/optimal_transport.zig, src/dsp/wavetable.zig"


def partials(x: np.ndarray, sr: int, at_s: float, hz: float, seconds: float = WINDOW_S) -> np.ndarray:
    """Sizes of partials 0 (nothing) to PARTIALS around `at_s`."""
    lo = int((at_s - seconds / 2.0) * sr)
    piece = np.asarray(x[max(lo, 0):lo + int(seconds * sr)], dtype=np.float64)
    if lo < 0 or len(piece) < int(seconds * sr):
        return np.zeros(PARTIALS + 1)
    w = np.hanning(len(piece))
    t = np.arange(len(piece)) / sr
    k = np.arange(1, PARTIALS + 1)[:, None]
    return np.concatenate([[0.0], 2.0 * np.abs(np.exp(-2j * np.pi * k * hz * t) @ (w * piece)) / np.sum(w)])


def shape(sizes: np.ndarray) -> np.ndarray:
    level = float(np.sqrt(np.sum(sizes ** 2)))
    return sizes / level if level > 1e-6 else np.full(len(sizes), np.nan)


def off_percent(got: np.ndarray, want: np.ndarray) -> float:
    """The partial furthest off, in percent of the level, each brought to its own level."""
    return 100.0 * float(np.max(np.abs(shape(got) - shape(want[:PARTIALS + 1]))))


def _spectrum(what: str, off: float) -> Reading:
    return at_most(what, off, nine=5.0, ten=3.0, unit="% of the level", where=OSC_ZIG)


def _level(what: str, off_db: float, target: float = 0.0) -> Reading:
    return near(what, off_db, target, nine=0.5, ten=0.3, unit="dB", where=OSC_ZIG)


def jump_db(x: np.ndarray, sr: int, hz: float, start_s: float, seconds: float) -> tuple[float, float]:
    """The largest moment of the take that is not the wave on its way, in dB of the wave's peak (analyzers/wt_way.py), and
    how far its pitch is off, in Hz.

    The way is computed with its key frames: the wave bends there faster than
    a period, and that bend is part of what is expected. For a way of 2 s; of
    one that takes 0.5 s the model itself leaves -34 dB, of one of 0.1 s -24,
    more than a jump of 1 % there.
    """
    left, _position, peak, off_hz = left_over(x, sr, hz, start_s, seconds)
    edge = int(0.02 * sr)  # the fit has nothing on the other side of the ends
    return (20.0 * float(np.log10(np.max(np.abs(left[edge:-edge])) / peak)), off_hz) if peak > 1e-6 else (float("nan"), float("nan"))


def read_series(x: np.ndarray, sr: int, hz: float, series: list[float]) -> list[Reading]:
    """A held note against the sine series it should be, at three places of the take."""
    want = np.zeros(PARTIALS + 1)
    want[1:len(series) + 1] = np.abs(series)
    length = len(x) / sr
    return [_spectrum(f"the partials at {at:.1f} s off the series that was set", off_percent(partials(x, sr, at, hz, 0.2), want))
            for at in (0.2 * length, 0.5 * length, 0.8 * length)]


class CutShort(ValueError):
    """A take that ends before all of it that is read."""


def read_course(x: np.ndarray, sr: int, hz: float, onset_s: float, begin_s: float, seconds: float) -> list[Reading]:
    """The position from 0 to 1 in `seconds`, from `begin_s` after the onset: the ends, and the places between where there is time to read."""
    from ..suites.wt_morph import model_at
    start = onset_s + begin_s
    if len(x) / sr < start + seconds + AFTER_S:  # a take that began late as a whole may end before its way does
        raise CutShort(f"the take ends at {len(x) / sr:.3f} s, its way and what is read after it at {start + seconds + AFTER_S:.3f} s")
    first, last = partials(x, sr, start - 0.08, hz), partials(x, sr, start + seconds + 0.12, hz)
    ends = [(0.0, first), (1.0, last)]
    readings = [_spectrum(f"the partials at {'the start' if p == 0.0 else 'the end'} off the key frame", off_percent(got, model_at("travel", p)))
                for p, got in ends]
    want = [float(np.sqrt(np.sum(model_at("travel", p)[:PARTIALS + 1] ** 2))) for p, _ in ends]
    levels = [float(np.sqrt(np.sum(got ** 2))) for _, got in ends]
    ratio = 20.0 * np.log10(levels[1] / levels[0]) if min(levels) > 1e-6 else float("nan")
    readings.append(_level("the level at the end against the start", ratio, 20.0 * np.log10(want[1] / want[0])))
    if seconds < 1.0:
        return readings
    places = np.linspace(0.1, 0.9, 17)
    measured = [partials(x, sr, start + p * seconds, hz) for p in places]
    best = None
    for lag in np.arange(LAG_S[0], LAG_S[1] + 1e-9, 0.005):
        wanted = [model_at("travel", float(np.clip(p - lag / seconds, 0.0, 1.0))) for p in places]
        off = [off_percent(got, want) for got, want in zip(measured, wanted)]
        if best is None or not np.nanmax(off) >= best[0]:
            best = (float(np.max(off)), wanted, float(lag))
    worst, wanted, lag = best
    got_db = np.array([20.0 * np.log10(max(np.sqrt(np.sum(g ** 2)), 1e-12)) for g in measured])
    want_db = np.array([20.0 * np.log10(np.sqrt(np.sum(w[:PARTIALS + 1] ** 2))) for w in wanted])
    off = got_db - want_db - (20.0 * np.log10(max(levels[0], 1e-12) / want[0]))
    readings.append(_spectrum("the partials on the way off the transport, at the worst of 17 places", worst))
    readings.append(_level("the level on the way off the straight line, at the worst place", float(off[np.argmax(np.abs(off))])))
    # Calculated as the engine plays it, a value every 25 ms that comes up to 20 ms late: the even way reads -44.5 to
    # -48 dB, a jump of 1 % of the peak -39.5 to -42.9 (the fit takes a part of it for a move of the position).
    jump, off_hz = jump_db(x, sr, hz, start, seconds)
    readings.append(at_most("what is not the wave on its way, at its largest", jump, nine=-43.0, ten=-46.0, unit="dB of the peak", where=OSC_ZIG))
    # What a phase in 32 bits can round it to is taken out of the wave above, and no more.
    cents = 1200.0 / np.log(2.0) / hz
    room = cents * pitch_room(sr)
    readings.append(near("the pitch off the note", cents * off_hz, 0.0, nine=room, ten=room / 2.0, unit="cent", where=OSC_ZIG))
    return readings
