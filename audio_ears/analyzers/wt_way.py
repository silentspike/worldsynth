"""What does not belong in a wavetable whose position moves: the take less the wave it should be.

A click detector looks for steps and a comparison of neighbouring periods for
change, and a moving wave has both of its own. Here the whole wave is computed:
the key frames and the frames of the transport between them (a second time,
independently of src/engine/optimal_transport.zig), read in a straight line
from frame to frame as the oscillator does. Two things are found from the take
itself: where the position stands at each moment, a smooth curve, and what the
path does to each partial, one number for the whole take (the band limit of the
table that is read, the filter, a loop through a converter). The pitch is taken
from the take too, no further off than the rounding of a phase in 32 bits can
move it (pitch_room). What is left over is not part of the wave.
"""
from __future__ import annotations

import functools

import numpy as np

STEPS = 64            # frames of the way between two key frames, as many as the engine's table has
PHASES = 8192         # points of a period in the computed table
KNOT_S = 2.5e-3       # the position is a straight line between knots this far apart; the engine's glides in 20 ms
STIFF = 3e-3          # against a kink at a knot, as a share of what a knot is seen by
ROUNDS = 6
SOUGHT = 3             # in so many of them the way is sought anew: the first knows nothing yet of what the path does to the partials
SUB = 8               # places between two frames the way is sought at
ROUNDING = 2.0 ** -25  # of a period a sample: the most a phase kept in 32 bits is rounded by below 1
BEND = 1.0            # so many frames on each side of a key frame a knot is held against both of its sides


def _spectrum_between(a: np.ndarray, b: np.ndarray, t: float) -> np.ndarray:
    """Complex partials of the transport: x = sum of Re(c[k] e^(i k phase)). `a`, `b`: sine series, signed."""
    if t <= 0.0:
        return -1j * a
    if t >= 1.0:
        return -1j * b
    power_a, power_b = a * a, b * b
    level = (1.0 - t) * np.sqrt(power_a.sum()) + t * np.sqrt(power_b.sum())
    i, j, mass, alpha, turn = _coupling(a.tobytes(), b.tobytes())
    x = (1.0 - t) * np.log(i) + t * np.log(j)
    low, high = np.minimum(i, j), np.maximum(i, j)
    k = np.clip(np.floor(np.exp(x) + 1e-9).astype(int), low, high)
    up = np.where(k >= high, 0.0, np.clip((x - np.log(k)) / (np.log(k + 1.0) - np.log(k)), 0.0, 1.0))
    turned = np.exp(1j * (alpha + t * turn))
    size = len(a) + 1
    power = np.bincount(k, mass * (1 - up), size) + np.bincount(k + 1, mass * up, size)
    vector = np.zeros(size, complex)
    np.add.at(vector, k, mass * (1 - up) * turned)
    np.add.at(vector, k + 1, mass * up * turned)
    length = np.abs(vector)
    return (level * np.sqrt(power) * np.divide(vector, length, out=np.ones(size, complex), where=length > 0))[:len(a)]


@functools.lru_cache(maxsize=8)
def _coupling(a_bytes: bytes, b_bytes: bytes):
    """The monotone coupling of two frames: (from, to, share, phase, turn) of its pieces."""
    a, b = np.frombuffer(a_bytes), np.frombuffer(b_bytes)
    left_a, left_b = a * a / np.sum(a * a), b * b / np.sum(b * b)
    pieces, i, j, last = [], 1, 1, len(a) - 1
    while True:
        while left_a[i] <= 0.0 and i < last:
            i += 1
        while left_b[j] <= 0.0 and j < last:
            j += 1
        mass = min(left_a[i], left_b[j])
        if mass <= 0.0:
            break
        # A sine stands at -90 degrees, one turned over at +90: from one to the other by way of the cosine.
        pieces.append((i, j, mass, -np.sign(a[i]) * np.pi / 2, (np.sign(a[i]) != np.sign(b[j])) * np.sign(a[i]) * np.pi))
        left_a[i] -= mass
        left_b[j] -= mass
    i, j, mass, alpha, turn = (np.array(column) for column in zip(*pieces))
    return i.astype(int), j.astype(int), mass, alpha, turn


@functools.cache
def way_table() -> np.ndarray:
    """Partials of every frame of the factory table's way, frame by partial."""
    from ..suites.wt_morph import key_frames
    keys = key_frames()
    return np.array([_spectrum_between(keys[n], keys[n + 1], step / STEPS) for n in range(3) for step in range(STEPS)] + [-1j * keys[3]])


def waves(partials: np.ndarray) -> np.ndarray:
    """One period of each frame, its first point once more at the end."""
    spectrum = np.zeros((len(partials), PHASES // 2 + 1), complex)
    spectrum[:, :partials.shape[1]] = partials
    table = np.fft.irfft(spectrum, PHASES, axis=1) * PHASES / 2.0
    return np.hstack([table, table[:, :1]])


def _read(table: np.ndarray, position: np.ndarray, phase: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """(the wave, how fast it changes with the position)."""
    frame = np.clip(position, 0.0, 1.0) * (len(table) - 1)
    f = np.minimum(frame.astype(int), len(table) - 2)
    at = (phase % 1.0) * PHASES
    n = np.minimum(at.astype(int), PHASES - 1)
    r = at - n
    low = table[f, n] * (1 - r) + table[f, n + 1] * r
    high = table[f + 1, n] * (1 - r) + table[f + 1, n + 1] * r
    return low + (high - low) * (frame - f), (high - low) * (len(table) - 1)


def _rising(x: np.ndarray, table: np.ndarray, phase: np.ndarray, window: np.ndarray) -> np.ndarray:
    """Where the position stands in each window, as it can only rise: of all ways through the table the one that fits best.

    Every place is held against every window, so it needs no guess of how the
    position moves. A fit that began at a straight line did not find a way of
    0.1 s: the steps of its control and their glide are too far from the line.
    Between two frames the wave is a straight line and its error a parabola:
    three sums give it at any place. Whole frames alone were too coarse near a
    key frame, where the way bends: the fit began on the wrong side of it and
    stayed there, for half of the moments a take can begin at.
    """
    count = int(window[-1]) + 1
    places = (len(table) - 1) * SUB + 1
    cost = np.empty((count, places))
    at = (phase % 1.0) * PHASES
    n = np.minimum(at.astype(int), PHASES - 1)
    r = at - n
    between = np.arange(SUB) / SUB
    low = table[0, n] * (1 - r) + table[0, n + 1] * r
    for f in range(len(table) - 1):
        high = table[f + 1, n] * (1 - r) + table[f + 1, n + 1] * r
        off, way = x - low, high - low
        a, b, c = (np.bincount(window, product, count) for product in (off * off, off * way, way * way))
        cost[:, f * SUB:(f + 1) * SUB] = a[:, None] - 2 * b[:, None] * between + c[:, None] * between ** 2
        low = high
    cost[:, -1] = np.bincount(window, (x - low) ** 2, count)
    came = np.zeros(cost.shape, np.int32)  # the place of the window before, on the best way that ends here
    all_places = np.arange(places)
    best = cost[0]
    for w in range(1, count):
        least = np.minimum.accumulate(best)
        came[w] = np.maximum.accumulate(np.where(best == least, all_places, 0))
        best = least + cost[w]
    way = np.empty(count, int)
    way[-1] = int(np.argmin(best))
    for w in range(count - 1, 0, -1):
        way[w - 1] = came[w, way[w]]
    return way / (places - 1)


def _over_the_bend(x: np.ndarray, table: np.ndarray, phase: np.ndarray, values: np.ndarray, step: float) -> np.ndarray:
    """`values` with each knot near a key frame on the side of it that fits better, its neighbours held.

    The way bends at a key frame, and a knot that stands a tenth of a frame on
    the wrong side has a smallest error there too: the fit, which goes downhill,
    does not cross. One such knot left more behind than all the rest of a way.
    """
    frames = len(table) - 1
    values = values.copy()
    places = np.linspace(-BEND, BEND, 8 * SUB + 1)
    for _ in range(2):
        frame = values * frames
        key = np.round(frame / STEPS) * STEPS
        for k in np.flatnonzero((np.abs(frame - key) < BEND) & (key > 0) & (key < frames)):
            lo, hi = max(0, int(np.ceil((k - 1) * step))), min(len(x), int(np.ceil((k + 1) * step)))
            if hi <= lo:
                continue
            away = np.arange(lo, hi) / step - k
            beside = np.where(away < 0, values[max(k - 1, 0)], values[min(k + 1, len(values) - 1)])
            tried = np.append((key[k] + places) / frames, values[k])
            position = tried[:, None] * (1 - np.abs(away)) + beside * np.abs(away)
            wave, _ = _read(table, position, np.broadcast_to(phase[lo:hi], position.shape))
            values[k] = tried[int(np.argmin(np.sum((x[lo:hi] - wave) ** 2, axis=1)))]
    return values


def pitch_room(sr: int) -> float:
    """How far in Hz an oscillator with a phase in 32 bits can be off its pitch: at 110 Hz and 48 kHz 0.0225 cent."""
    return ROUNDING * sr


def _off_pitch(x: np.ndarray, sr: int, hz: float) -> float:
    """How far the take lies from `hz`, from its fundamental before the way and after it. Both ends are sine series.

    The turn between the two ends is known but for whole periods: over a take of 2.2 s that is 0.22 Hz to each side. One
    further off fails all the same, by what is left, but the figure named for it may be wrong."""
    size = int(round(round(0.04 * hz) / hz * sr))
    turned = [np.sum(x[lo:lo + size] * np.exp(-2j * np.pi * hz * np.arange(lo, lo + size) / sr)) for lo in (0, len(x) - size)]
    return float(np.angle(turned[1] * np.conj(turned[0]))) / (2 * np.pi) / ((len(x) - size) / sr)


def _finer_pitch(off: np.ndarray, table: np.ndarray, position: np.ndarray, phase: np.ndarray, t: np.ndarray) -> float:
    """What is left of the take, `off`, as a phase that runs away from the middle of it: in Hz."""
    by = 1e-5
    pushed = (_read(table, position, phase + by)[0] - _read(table, position, phase - by)[0]) / (2 * by)
    ways = np.stack([pushed, pushed * (t - t[len(t) // 2])])
    return float(np.linalg.solve(ways @ ways.T, ways @ off)[1])


def left_over(x: np.ndarray, sr: int, hz: float, start_s: float, seconds: float) -> tuple[np.ndarray, np.ndarray, float, float]:
    """(what is left of the take, the position found, largest size of the wave) from 0.1 s before the way to 0.15 s after it, and
    how far its pitch is off `hz`. Of that no more than pitch_room is taken out: a pitch further off stays in what is left."""
    from scipy.linalg import solveh_banded
    lo, hi = int((start_s - 0.1) * sr), int((start_s + seconds + 0.15) * sr)
    x = np.asarray(x[lo:hi], dtype=np.float64)
    t = np.arange(len(x)) / sr
    count = min(int(sr / 2 / hz), way_table().shape[1] - 1)
    partials = way_table()[:, :count + 1]
    # At the 100th partial a thousandth of a period over the take is 36 degrees: taken for a jump, and no ear hears it.
    asked, room, off_hz = hz, pitch_room(sr), _off_pitch(x, sr, hz)
    fits = abs(off_hz) <= room
    hz = asked + float(np.clip(off_hz, -room, room))
    turn = np.exp(-2j * np.pi * hz * t)
    before = slice(0, int(round(0.09 * hz) / hz * sr))
    phase0 = np.angle(np.sum(x[before] * turn[before])) / (2 * np.pi) + 0.25  # the first key frame is a sine
    phase = hz * t + phase0
    size = 2.0 * np.abs(np.mean(x[before] * turn[before]))
    table = waves(partials * size)

    # The way through the table first, then each knot of it by itself.
    step = KNOT_S * sr
    knots = int(np.ceil(len(x) / step)) + 1
    seat = np.arange(len(x)) / step
    left = np.minimum(seat.astype(int), knots - 2)
    share = seat - left
    for turn_of in range(ROUNDS):
        if turn_of < SOUGHT:
            way = _rising(x, table, phase, left)
            values = np.interp(np.arange(knots), np.arange(len(way)) + 0.5, way)
        else:
            values = _over_the_bend(x, table, phase, values, step)
        position = values[left] * (1 - share) + values[left + 1] * share
        for _ in range(3):
            wave, slope = _read(table, position, phase)
            off = x - wave
            near, far = slope * (1 - share), slope * share
            own = np.bincount(left, near * near, knots) + np.bincount(left + 1, far * far, knots)
            beside = np.bincount(left, near * far, knots)
            pull = np.bincount(left, near * off, knots) + np.bincount(left + 1, far * off, knots)
            k = STIFF * float(np.max(own))
            bend = np.zeros((3, knots))  # upper bands of the second difference squared
            bend[2] = 6.0
            bend[2, [0, -1]], bend[2, [1, -2]] = 1.0, 5.0
            bend[1, 1:] = -4.0
            bend[1, [1, -1]] = -2.0
            bend[0, 2:] = 1.0
            matrix = k * bend
            matrix[2] += own + 1e-9 * k
            matrix[1, 1:] += beside[:-1]
            second = values[:-2] - 2 * values[1:-1] + values[2:]
            against = np.zeros(knots)
            against[:-2] += second
            against[1:-1] -= 2 * second
            against[2:] += second
            values = np.clip(values + solveh_banded(matrix, pull - k * against), 0.0, 1.0)
            position = values[left] * (1 - share) + values[left + 1] * share
        if fits and turn_of > 0:  # the partials are known by then
            off_hz = float(np.clip(hz - asked + _finer_pitch(x - _read(table, position, phase)[0], table, position, phase, t), -room, room))
            phase, hz = phase + (asked + off_hz - hz) * (t - t[len(t) // 2]), asked + off_hz
        # What the path does to each partial: one number for the take.
        frame = position * (len(partials) - 1)
        f = np.minimum(frame.astype(int), len(partials) - 2)
        r = frame - f
        gains = np.zeros(count + 1, complex)
        base = np.exp(2j * np.pi * phase)
        turned = np.ones(len(x), complex)
        for h in range(1, count + 1):
            turned *= base
            part = (partials[f, h] * (1 - r) + partials[f + 1, h] * r) * turned
            weight = float(np.sum(np.abs(part) ** 2))
            gains[h] = 2.0 * np.sum(x * np.conj(part)) / weight if weight > 0.0 else 0.0
        table = waves(partials * gains)
    wave, _ = _read(table, position, phase)
    return x - wave, position, float(np.max(np.abs(wave))), off_hz
