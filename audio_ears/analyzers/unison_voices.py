"""Whether every voice of a unison sounds, at its place in pitch and between the sides.

What a voice has to be is computed from the law of the unison, not taken from
a recording: voice i of n lies at the curve of its place in the detune, has
the level of the blend brought back to the power of one voice, and stands by
equal power where its place puts it (src/dsp/unison.zig).

A voice is a saw a few cents beside the others. Its partial m stands m times
as far from theirs, so the voices are read where they stand apart: at the
highest partials at which the whole detune is still narrower than the step to
the next partial. Their lines are solved for together, each in level and in
frequency, left and right.

Nothing of this depends on the phases the voices start at. The width and the
loss in mono do, at a few voices by more than the steps of the score (WP-470).

What is read there says what the rest of the take has to be. All voices are the
same wave, so beside the middle one a voice's partial m is turned by m times
one angle. The partials read give that angle, and with it the sum of the voices
at every partial below, where they beat and cannot be told apart. And beside
the voices there is nothing: what is left without them is held to the limit of
a voice's level, for it would move the voice by that much.
"""

from __future__ import annotations

import numpy as np

SKIP_S = 0.2            # after the first sound: attack and filter are settled
VOICE_PEAK = 0.25       # one oscillator, full level and velocity, in the middle (engine.zig, VOICE_GAIN)
WITHIN_DB, TOP_DB = 1.0, 0.5            # a voice's level: the limit and the full score
# The side by the difference in level between left and right: in the middle 1 dB of it turns a voice
# by this much (equal power: the difference is 20 log tan of the angle).
SIDE_PER_DB = np.log(10.0) / 40.0
# The pitch against the step to the next voice: two voices that swap places are 1 off.
WITHIN_STEP, TOP_STEP = 0.1, 0.05
# One voice has no neighbour: as the pitch test of the suite (O1), in cents.
ALONE_CENTS, ALONE_TOP_CENTS = 2.0, 0.5
PARTIALS = 6
# How far a line may turn inside a block on each side of its middle (radians), and the terms that follow it there:
# what the series leaves out is 0.5^12 / 12!, 5e-13.
FOLD_TURN, FOLD_TERMS = 0.5, 12
CURVES = {0: lambda p: p, 1: lambda p: np.sign(p) * abs(p) ** 1.5, 2: lambda p: p * abs(p)}


def _db(x: float) -> float:
    return 20.0 * float(np.log10(max(x, 1e-12)))


def width_of(spread: float) -> float:
    """How far apart the outermost voices stand at this setting of the spread knob (engine.zig, `stereo_spread`)."""
    return min(1.15 * float(np.sqrt(max(spread, 0.0))), 1.0)


def voices(count: int, detune: float, spread: float, curve: int, blend: float = 1.0) -> list[dict]:
    """Each voice: cents from the note, its amplitude left and right (one oscillator in the middle: 1 and 1)."""
    width = width_of(spread)
    place = [0.0] + [(1.0 if i % 2 else -1.0) * ((i + 1) // 2) / (count // 2) for i in range(1, count)]

    def side(i):
        # The upper voice of pair 1 right, of pair 2 left, and so on; the lower one opposite.
        return 1.0 if (i % 2 == 1) == (((i + 1) // 2) % 2 == 1) else -1.0

    out = []
    for i in range(count):
        pan = side(i) * np.sqrt(abs(place[i])) * width if i else 0.0
        if i == 0 and count > 1 and count % 2 == 0:
            # The last voice of an even number has no partner: the middle one goes out against it.
            pan = -side(count - 1) * np.sqrt(abs(place[-1])) * blend ** 2 * width
        gain = (1.0 if i == 0 else blend) / np.sqrt(1.0 + (count - 1) * blend ** 2)
        angle = (pan + 1.0) * np.pi / 4.0
        out.append(dict(cents=detune * CURVES[curve](place[i]), left=gain * np.sqrt(2.0) * np.cos(angle),
                        right=gain * np.sqrt(2.0) * np.sin(angle)))
    return out


def _partials(hz: float, sr: int, wanted: list[dict]) -> range:
    """The highest partials whose voices stay clear of the next partial's."""
    ratios = [2.0 ** (v["cents"] / 1200.0) for v in wanted]
    top = int(0.42 * sr / (hz * max(ratios)))
    if max(ratios) > min(ratios):
        # A seventh of the step is left free between the highest voice of one
        # partial and the lowest of the next.
        top = min(top, int((min(ratios) - 0.15) / (max(ratios) - min(ratios))))
    return range(max(1, top - PARTIALS + 1), top + 1)


def needed_s(hz: float, sr: int, wanted: list[dict]) -> float:
    """How long a take has to be: at the lowest partial read, the nearest two voices stand a line's width apart."""
    cents = sorted(v["cents"] for v in wanted)
    steps = [b - a for a, b in zip(cents, cents[1:])]
    if not steps or min(steps) <= 0.0:
        return 0.5
    return 3.0 / (hz * _partials(hz, sr, wanted)[0] * (2.0 ** (min(steps) / 1200.0) - 1.0))


def _share(db: float) -> float:
    """What has to be added to a line, in phase, to raise it by `db`: its share of the line."""
    return 10.0 ** (db / 20.0) - 1.0


class _Spectrum:
    """The take under a Blackman window, with the spectrum a line has in it."""

    def __init__(self, x: np.ndarray, sr: int):
        self.n = len(x)
        size = 2 ** int(np.ceil(np.log2(self.n)))
        self.step = sr / size
        self.sr = sr
        freqs = np.arange(size // 2 + 1) * self.step
        # Phases as they are in the middle of the take.
        turn = np.exp(2j * np.pi * freqs * (self.n - 1) / (2.0 * sr))
        window = np.blackman(self.n)
        self.have = np.fft.rfft(x * window[:, None], size, axis=0) * turn[:, None]
        # A line of amplitude 1 has half of its energy at the negative frequencies.
        self.unit = size * float(np.sum(window ** 2)) / 4.0

    def band(self, low: float, high: float) -> slice:
        return slice(max(1, int(np.ceil(low / self.step))), min(len(self.have) - 1, int(high / self.step)) + 1)

    def lines(self, where: slice, freqs: np.ndarray) -> np.ndarray:
        """The spectra of lines of amplitude 1 at `freqs`, one column each."""
        off = (np.arange(where.start, where.stop)[:, None] * self.step - freqs[None, :]) / self.sr

        def comb(v):
            near = np.abs(v) < 1e-12
            v = np.where(near, 0.25, v)
            return np.where(near, float(self.n), np.sin(np.pi * v * self.n) / np.sin(np.pi * v))
        s = 1.0 / (self.n - 1)
        return 0.5 * (0.42 * comb(off) + 0.25 * (comb(off - s) + comb(off + s)) + 0.04 * (comb(off - 2 * s) + comb(off + 2 * s)))

    def amplitude(self, rest: np.ndarray) -> float:
        """The amplitude of one line with the energy of `rest`, both channels together."""
        return float(np.sqrt(np.sum(np.abs(rest) ** 2) / self.unit))


def _lines(x: np.ndarray, sr: int, freqs: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """Lines near `freqs`: their frequencies and their amplitudes per channel, with their phases.

    A line off its place by d is its place's line times (1 + i d t): the
    second term is solved for beside the first, and the place moved by it.

    The lines lie close together, so the take is turned down by the frequency
    in their middle and folded into blocks in which they hardly turn. What is
    left of their turn inside a block is the first FOLD_TERMS terms of its
    series, so a sum over all samples is one over the blocks, to the twelfth
    digit and at a hundredth of the work."""
    n, freqs = len(x), freqs.copy()
    middle = (freqs.min() + freqs.max()) / 2.0
    # How far from there a line may stand: the search below moves each by less than 50 widths.
    reach = (freqs.max() - freqs.min()) / 2.0 + 50.0 * sr / n
    size = max(int(FOLD_TURN * sr / (np.pi * reach)), 1) // 2 * 2 + 1
    blocks = -(-n // size)
    t = np.arange(n) / sr - n / (2.0 * sr)
    w = np.blackman(n)
    turned = (x * w[:, None]) * np.exp(-2j * np.pi * middle * t)[:, None]
    turned = np.concatenate([turned, np.zeros((blocks * size - n, x.shape[1]))]).reshape(blocks, size, -1)
    inside = (np.arange(size) - size // 2) / sr
    terms = np.arange(FOLD_TERMS)
    # Each block's sums with inside^k / k!, the terms of the series.
    series = np.cumprod(np.concatenate([np.ones((1, size)), inside[None, :] / terms[1:, None]]), axis=0)
    folded = np.einsum("bsc,ks->bkc", turned, series, optimize=True).reshape(blocks, -1)
    at = np.arange(blocks) * size + size // 2
    mid = at / sr - n / (2.0 * sr)
    window = size * np.where(at < n, w[np.minimum(at, n - 1)], 0.0)
    for _ in range(4):
        off = freqs - middle
        waves = np.exp(2j * np.pi * off[:, None] * mid[None, :])
        basis = np.concatenate([waves, waves * mid[None, :]])
        weighted = basis.conj() * window
        sums = (basis.conj() @ folded).reshape(2, len(freqs), FOLD_TERMS, -1)
        powers = (-2j * np.pi * off[:, None]) ** terms
        straight = np.einsum("fk,fkc->fc", powers, sums[0])
        # Times t, which is the block's middle and the place inside it: a term further in the series.
        timed = np.einsum("fk,fkc->fc", powers, sums[1]) + np.einsum("fk,fkc->fc", powers[:, :-1] * terms[1:], sums[0][:, 1:])
        # The lines at the negative frequencies lie hundreds of widths away.
        found = np.linalg.solve(weighted @ basis.T, np.concatenate([straight, timed]) * 2.0)
        count = len(freqs)
        amplitude, slope = found[:count], found[count:]
        power = np.sum(np.abs(amplitude) ** 2, axis=1)
        turn = np.sum((slope * amplitude.conj()).imag, axis=1) / np.maximum(power, 1e-20)
        freqs = freqs + np.clip(turn / (2.0 * np.pi), -1.0 / t[-1], 1.0 / t[-1])
    return freqs, amplitude


def _besides(spectrum: _Spectrum, hz: float, partials: range, cents: np.ndarray, have: np.ndarray, softer: np.ndarray,
             together: np.ndarray, size: float, should: np.ndarray, relative: bool) -> tuple[float, tuple[float, int]]:
    """What the voices do not explain: at the partials read, against the softest voice, and below them.

    Below, the voices as read are put together at every partial and held against
    the take, the difference against the power of all voices; the worst partial
    counts. A turn all voices have in common is free, and so is the level of a
    partial over a loop (`relative`)."""
    ratios = 2.0 ** (cents / 1200.0)
    count = len(ratios)

    def around(m):
        # Half way to the voices of the next partial, on both sides.
        return spectrum.band(hz * ((m - 1) * ratios.max() + m * ratios.min()) / 2.0,
                             hz * (m * ratios.max() + (m + 1) * ratios.min()) / 2.0)

    loud = 1 - softer
    rest, turns = 0.0, []
    for m in partials:
        where = around(m)
        shapes = spectrum.lines(where, hz * m * ratios)
        lines = np.linalg.lstsq(shapes, spectrum.have[where], rcond=None)[0]
        rest += (spectrum.amplitude(spectrum.have[where] - shapes @ lines) * m / size) ** 2 / len(partials)
        line = lines[np.arange(count), loud]
        turns.append(line * line[0].conj())
    turns = np.array(turns) / np.maximum(np.abs(turns), 1e-20)
    level = float(np.sqrt(np.sum(have ** 2) / np.sum(should ** 2))) if relative else 1.0
    beside = float(np.sqrt(rest)) / max(level * float(np.min(np.hypot(*should.T))), 1e-12)

    # The angle of each voice: first from one partial to the next, then from all of them, as a multiple of it.
    angle = np.angle(np.sum(turns[1:] * turns[:-1].conj(), axis=0)) if len(turns) > 1 else np.angle(turns[0])
    number = np.array(partials, dtype=np.float64)[:, None]
    for _ in range(3):
        angle = angle + np.sum(np.angle(turns * np.exp(-1j * number * angle)) * number, axis=0) / np.sum(number ** 2)

    sides = have.copy()
    sides[np.arange(count), softer] *= together
    total = float(np.sqrt(np.sum(should ** 2)))
    worst = (0.0, 0)
    for m in range(1, partials[0]):
        where = around(m)
        there = spectrum.have[where]
        put = spectrum.lines(where, hz * m * ratios) @ (sides * np.exp(1j * m * angle)[:, None]) * size / m
        match = np.sum(put.conj() * there)
        factor = match / max(float(np.sum(np.abs(put) ** 2)), 1e-30)
        if not relative:
            factor /= max(abs(factor), 1e-12)
        against = level * (max(abs(factor), 1e-12) if relative else 1.0) * total * size / m
        off = spectrum.amplitude(there - factor * put) / against
        if off > worst[0]:
            worst = (off, m)
    return beside, worst


def read(signal: np.ndarray, sr: int, hz: float, wanted: list[dict], gain: float, relative: bool = False) -> dict:
    """`signal`: left and right. `gain`: of velocity and master together.
    `relative`: the voices against each other only (a loop has a level and a response of its own)."""
    x = np.asarray(signal, dtype=np.float64)
    peak = float(np.abs(x).max()) if len(x) else 0.0
    if x.ndim != 2 or peak < 1e-3:
        return {"voices_ok": False, "voices_detail": "silent" if peak < 1e-3 else "the take has one channel"}
    first = int(np.argmax(np.abs(x).max(axis=1) > 0.01 * peak))
    x = x[first + int(SKIP_S * sr):]
    if len(x) / sr < needed_s(hz, sr, wanted):
        return {"voices_ok": False, "voices_detail": f"{len(x) / sr:.2f} s held, {needed_s(hz, sr, wanted):.2f} s tell the voices apart"}

    cents = np.array([v["cents"] for v in wanted])
    partials = _partials(hz, sr, wanted)
    size = VOICE_PEAK * gain * 2.0 / np.pi
    should = np.array([[v["left"], v["right"]] for v in wanted])
    power, pitch, across = np.zeros((len(wanted), 2)), np.zeros(len(wanted)), np.zeros(len(wanted))
    for m in partials:
        freqs, lines = _lines(x, sr, hz * m * 2.0 ** (cents / 1200.0))
        power += (np.abs(lines) * m / size) ** 2 / len(partials)
        across += (lines[:, 0] * lines[:, 1].conj()).real * (m / size) ** 2 / len(partials)
        pitch += 1200.0 * np.log2(np.maximum(freqs, 1.0) / (hz * m)) / len(partials)
    have = np.sqrt(power)
    scale = np.sqrt(np.sum(should ** 2) / max(np.sum(power), 1e-20)) if relative else 1.0
    # Both sides of a voice swing together: the softer one counts by how far it does, less than nothing when it is turned over.
    together = np.clip(across / np.maximum(have[:, 0] * have[:, 1], 1e-12), -1.0, 1.0)
    softer = np.argmin(have, axis=1)
    beside, below = _besides(_Spectrum(x, sr), hz, partials, pitch, have, softer, together, size, should, relative)
    have = have * scale
    size_have, size_should = np.hypot(*have.T), np.hypot(*should.T)
    level = np.array([_db(a / b) for a, b in zip(size_have, size_should)])
    # Where it stands: what is left of it when it is put on its place, against itself.
    sides = have.copy()
    sides[np.arange(len(sides)), softer] *= together
    aside = np.hypot(*(sides / np.maximum(size_have, 1e-12)[:, None] - should / size_should[:, None]).T)
    order = np.argsort(cents)
    step = np.full(len(cents), np.inf)
    gaps = np.diff(cents[order])
    for k, i in enumerate(order):
        step[i] = min([gaps[j] for j in (k - 1, k) if 0 <= j < len(gaps)], default=np.inf)
    if len(cents) > 1:
        astray, (within, top) = np.abs(pitch - cents) / step, (WITHIN_STEP, TOP_STEP)
    else:
        astray, (within, top) = np.abs(pitch - cents), (ALONE_CENTS, ALONE_TOP_CENTS)

    def all_within(db: float, pitch_limit: float) -> bool:
        return bool(np.all(np.abs(level) <= db) and np.all(aside <= db * SIDE_PER_DB) and np.all(astray <= pitch_limit)
                    and beside <= _share(db) and below[0] <= _share(db))
    a, b, c = int(np.argmax(np.abs(level))), int(np.argmax(astray)), int(np.argmax(aside))
    return {
        "voices_ok": all_within(WITHIN_DB, within), "voices_top": all_within(TOP_DB, top),
        "voices_off_db": float(max(np.max(np.abs(level)), np.max(aside) / SIDE_PER_DB)),
        "voices_off_step": float(np.max(astray)) * (WITHIN_STEP / within),
        "voice_levels_db": level.tolist(), "voice_cents": pitch.tolist(), "voices_aside": aside.tolist(),
        "voices_beside": beside, "voices_below": below[0],
        "voices_detail": f"{len(cents)} voices, partials {partials[0]} to {partials[-1]}: level off by {level[a]:+.2f} dB "
                         f"(voice {a}), pitch by {pitch[b] - cents[b]:+.3f} ct ("
                         + (f"{astray[b]:.3f} of the step, voice {b}" if len(cents) > 1 else "alone")
                         + f"), side by {100.0 * aside[c]:.1f} % (voice {c}), beside them {100.0 * beside:.1f} % of a voice"
                         + (f", partials 1 to {partials[0] - 1} off by {100.0 * below[0]:.1f} % (partial {below[1]})" if below[1] else ""),
    }
