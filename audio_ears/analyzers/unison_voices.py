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


def _lines(x: np.ndarray, sr: int, freqs: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """Lines near `freqs`: their frequencies and their amplitudes per channel.

    A line off its place by d is its place's line times (1 + i d t): the
    second term is solved for beside the first, and the place moved by it."""
    t = np.arange(len(x)) / sr - len(x) / (2.0 * sr)
    w = np.blackman(len(x))
    freqs = freqs.copy()
    for _ in range(4):
        waves = np.exp(2j * np.pi * freqs[:, None] * t[None, :])
        basis = np.concatenate([waves, waves * t[None, :]])
        weighted = basis.conj() * w
        # The lines at the negative frequencies lie hundreds of widths away.
        found = np.linalg.solve(weighted @ basis.T, weighted @ x * 2.0)
        n = len(freqs)
        amplitude, slope = found[:n], found[n:]
        power = np.sum(np.abs(amplitude) ** 2, axis=1)
        turn = np.sum((slope * amplitude.conj()).imag, axis=1) / np.maximum(power, 1e-20)
        freqs = freqs + np.clip(turn / (2.0 * np.pi), -1.0 / t[-1], 1.0 / t[-1])
    return freqs, np.abs(amplitude)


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
    power, pitch = np.zeros((len(wanted), 2)), np.zeros(len(wanted))
    for m in partials:
        freqs, levels = _lines(x, sr, hz * m * 2.0 ** (cents / 1200.0))
        power += (levels * m / size) ** 2 / len(partials)
        pitch += 1200.0 * np.log2(np.maximum(freqs, 1.0) / (hz * m)) / len(partials)
    should = np.array([[v["left"], v["right"]] for v in wanted])
    have = np.sqrt(power)
    if relative:
        have *= np.sqrt(np.sum(should ** 2) / max(np.sum(power), 1e-20))

    size_have, size_should = np.hypot(*have.T), np.hypot(*should.T)
    level = np.array([_db(a / b) for a, b in zip(size_have, size_should)])
    # Where it stands: what is left of it when it is put on its place, against itself.
    aside = np.hypot(*(have / np.maximum(size_have, 1e-12)[:, None] - should / size_should[:, None]).T)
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
        return bool(np.all(np.abs(level) <= db) and np.all(aside <= db * SIDE_PER_DB) and np.all(astray <= pitch_limit))
    a, b, c = int(np.argmax(np.abs(level))), int(np.argmax(astray)), int(np.argmax(aside))
    return {
        "voices_ok": all_within(WITHIN_DB, within), "voices_top": all_within(TOP_DB, top),
        "voices_off_db": float(max(np.max(np.abs(level)), np.max(aside) / SIDE_PER_DB)),
        "voices_off_step": float(np.max(astray)) * (WITHIN_STEP / within),
        "voice_levels_db": level.tolist(), "voice_cents": pitch.tolist(), "voices_aside": aside.tolist(),
        "voices_detail": f"{len(cents)} voices, partials {partials[0]} to {partials[-1]}: level off by {level[a]:+.2f} dB "
                         f"(voice {a}), pitch by {pitch[b] - cents[b]:+.3f} ct ("
                         + (f"{astray[b]:.3f} of the step, voice {b}" if len(cents) > 1 else "alone")
                         + f"), side by {100.0 * aside[c]:.1f} % (voice {c})",
    }
