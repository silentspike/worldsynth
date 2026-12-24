"""What a copy over the analog loop holds that its capture does not explain.

A held note on stairs has its edges on whole samples. The converters round them: a copy without a fault lies up to 47 %
of the peak off its stairs. What they do is linear and the same for every sample, so the capture is sent through the same
path, and the largest difference in time to the copy is what went wrong on the way. An average of the power
(path_scoring.channel_residual) does not see one wrong sample.

The path is a set of numbers in `loop_path.json`, for each side, learnt once from a take of noise (`learn`). It was
learnt from every take for itself before: a tone tells as many of the 513 values as it has partials, and with the rest the
path bent itself to what happens once, so that a step of 1 % where a note ends read 0.1 %. Learnt from noise the path is
the same from take to take, to a ten-thousandth of a sample and 0.0004 dB, and what is left of any take through it is its
own fault. Only the level and the whole samples the copy is late are free. The loop is coupled by capacitors as well,
which ring on far beyond the reach of the path; they are two numbers, not learnt from the take either.

Another loop needs its own path: `python -m audio_ears.analyzers.off_copy TAKE COMMIT`, with `TAKE.f32raw` the engine's
noise at that commit and `TAKE.ur22copy.npz` its copy. With the path of another loop a copy differs from beginning to end,
at least 70 % of its largest difference everywhere with couplings 20 % off; one fault leaves 2 % of it elsewhere. `fits` tells
the two apart, so that the verdict asks for the loop to be learnt and does not speak of a click. Both are red.

Not seen: whole periods of a steady tone missing from the copy, which goes on as if nothing had been.
"""
from __future__ import annotations

import json
from functools import lru_cache
from pathlib import Path

import numpy as np

PATH_FILE = Path(__file__).with_name("loop_path.json")
SIDES = ("left", "right")
# The rate the loop runs at and its path was learnt at.
RATE = 48_000
# Samples the path reaches to each side.
REACH = 256
# The copy is looked for this many samples to each side of where it was cut out: a steady tone may have been located some
# periods off.
LOOK = 1500
# A difference is told from the median of this long before it: a lasting step counts whole, and not half before and half
# after it.
BEFORE_S = 0.002
# The couplings of the loop, and a high pass over both sides for what another temperature makes of them. What lies wholly
# below it, a hum or a drift, is no click and not seen here.
COUPLED_HZ = (0.98, 7.4)
ABOVE_HZ = 200.0
# The noise of the loop peaks at -83.5 dBFS: under this peak it passes half a hundredth of the take by itself.
QUIET = 0.015


@lru_cache(maxsize=1)
def loop_path() -> np.ndarray:
    """The path of the loop, the left side and the right."""
    kept = json.loads(PATH_FILE.read_text())
    return np.array([kept[side] for side in SIDES])


def _high(x: np.ndarray, hz: float, sr: int) -> np.ndarray:
    """What a capacitor lets through: a high pass of the first order, at rest on the first sample."""
    from scipy.signal import lfilter

    a = np.exp(-2.0 * np.pi * hz / sr)
    return lfilter([(1.0 + a) / 2.0, -(1.0 + a) / 2.0], [1.0, -a], x - x[0])


def _ready(copy: np.ndarray, capture: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    copy = _high(copy, ABOVE_HZ, RATE)
    for hz in (*COUPLED_HZ, ABOVE_HZ):
        capture = _high(capture, hz, RATE)
    return copy, capture


def learn(copy: np.ndarray, capture: np.ndarray) -> np.ndarray:
    """The least squares path from `capture` to `copy`, two takes of noise that begin together, for `np.convolve`.

    Over the stretch alone where every sample has all it is made of: with the ends taken as silence a copy 5 samples late
    read 1.7 %.
    """
    from scipy.linalg import cho_factor, cho_solve

    size, wide = min(len(copy), len(capture)), 2 * REACH + 1
    copy, capture = _ready(np.asarray(copy[:size], dtype=np.float64), np.asarray(capture[:size], dtype=np.float64))
    inner, whole = size - 2 * REACH, np.fft.rfft(capture, 2 * size)

    def against(part: np.ndarray) -> np.ndarray:
        return np.fft.irfft(np.conj(np.fft.rfft(part, 2 * size)) * whole, 2 * size)[:wide]

    products = np.zeros((wide, wide))
    products[0] = against(capture[:inner])
    for i in range(1, wide):  # one sample on: the first leaves the sum, the next comes in
        products[i, i:] = (products[i - 1, i - 1:-1] - capture[i - 1] * capture[i - 1:wide - 1]
                           + capture[i - 1 + inner] * capture[i - 1 + inner:wide - 1 + inner])
    products += np.triu(products, 1).T
    products[np.diag_indices(wide)] *= 1.0 + 1e-10
    return cho_solve(cho_factor(products), against(copy[REACH:size - REACH]))[::-1]


def off_copy(copy: np.ndarray, capture: np.ndarray, sr: int, side: int, skip: int = 0) -> dict:
    """{"worst": the largest difference as a share of the peak, "at_s": where, "fits": whether that is one place and not the
    whole take, "late": samples the copy lies behind the capture, "from_s", "to_s": between which it is judged, the rest of
    it lies outside the capture, "quiet": the noise of the loop alone may reach the limit}, for a take and its
    copy on the left (`side` 0) or the right (1). `skip` samples, the attack, are not judged and the times count from behind
    them; the couplings need them, at their end they are charged as in the loop. Silence, less than half a second and what
    is no number are infinitely far."""
    from scipy.ndimage import median_filter
    from scipy.signal import fftconvolve

    if sr != RATE:
        raise ValueError(f"the path of the loop is known at {RATE} Hz, not at {sr}")
    size = min(len(copy), len(capture))
    copy, capture = (np.asarray(x[:size], dtype=np.float64) for x in (copy, capture))
    nowhere = {"worst": float("inf"), "at_s": 0.0, "fits": True, "late": 0, "from_s": float("inf"), "to_s": 0.0, "quiet": False}
    first, last = max(skip, LOOK + REACH), size - LOOK - REACH
    if size - skip < sr // 2 or last - first < sr // 4:
        return nowhere
    if not all(np.isfinite(x).all() and np.ptp(x[skip:]) > 0.0 for x in (copy, capture)):
        return nowhere
    loudest = np.max(np.abs(capture[skip:] - capture[skip:].mean()))
    copy, capture = _ready(copy, capture)
    made = fftconvolve(capture, loop_path()[side], mode="same")

    def rest(late: int, a: int, b: int) -> tuple[np.ndarray, float]:
        here = made[a - late:b - late]
        level = float(here @ copy[a:b] / (here @ here))
        return copy[a:b] - level * here, level

    # Where the two are most alike, or nearly: of these the one that leaves the least.
    whole = 1 << int(np.ceil(np.log2(2 * size)))
    alike = np.fft.irfft(np.fft.rfft(copy, whole) * np.conj(np.fft.rfft(made, whole)), whole)
    alike = np.concatenate([alike[-LOOK - 1:], alike[:LOOK + 2]])
    tops = 1 + np.flatnonzero((alike[1:-1] >= alike[:-2]) & (alike[1:-1] >= alike[2:]) & (alike[1:-1] > 0.0))
    tops = tops[np.argsort(alike[tops])[::-1][:48]] - LOOK - 1
    if not len(tops) or not np.any(made[first - LOOK:last + LOOK]):
        return nowhere
    late = min((int(d) for d in tops), key=lambda d: float(np.sum(rest(d, first, last)[0] ** 2)))
    # Out of silence nothing the path reaches for is missing before the capture.
    reach = 0 if np.max(np.abs(capture[:REACH])) < 1e-4 * loudest else REACH
    first, last = max(skip, reach, reach + late), min(size, size + late) - REACH
    left, level = rest(late, first, last)
    before = int(BEFORE_S * sr) | 1
    off = np.abs(left[before:] - median_filter(left, before)[before // 2:len(left) - before + before // 2])
    # The peak the capture has, as loud as the copy: its edges overshoot, and that is no height of the sound.
    peak = loudest * abs(level) * np.linalg.norm(made[skip:]) / np.linalg.norm(capture[skip:])
    if not peak > 0.0:
        return nowhere
    at = int(np.argmax(off))
    piece = sr // 50
    sound = np.abs(made[first - late + before:][:len(off)])
    largest = [(np.max(sound[i:i + piece]), np.max(off[i:i + piece])) for i in range(0, len(off) - piece, piece)]
    floor = 0.1 * max(loud for loud, _ in largest)
    return {"worst": float(off[at] / peak), "at_s": (at + before + first - skip) / sr,
            "fits": bool(np.median([most for loud, most in largest if loud >= floor]) < off[at] / 2), "late": late,
            "from_s": (first + before - skip) / sr, "to_s": (last - skip) / sr, "quiet": bool(loudest < QUIET)}


if __name__ == "__main__":
    import sys
    import time

    noise, commit = Path(sys.argv[1]), sys.argv[2]
    sent = np.fromfile(noise.with_suffix(".f32raw"), "<f4").reshape(-1, 2)
    came = np.load(noise.with_suffix(".ur22copy.npz"))
    day = time.strftime("%Y-%m-%d", time.localtime(noise.with_suffix(".f32raw").stat().st_mtime))
    kept = {"take": noise.name, "commit": commit, "recorded": day, "rate": RATE}
    learnt = [learn(came[side], sent[:, at]) for at, side in enumerate(SIDES)]
    loop_path = lambda: learnt  # noqa: E731  the take it came from has to pass through it
    left = [off_copy(came[side], sent[:, at], RATE, at)["worst"] for at, side in enumerate(SIDES)]
    if max(left) > 0.0025:
        sys.exit(f"not written: {100 * max(left):.2f} % of the peak of {noise.name} is left through its own path")
    kept |= {side: [round(float(v), 8) for v in learnt[at]] for at, side in enumerate(SIDES)}
    PATH_FILE.write_text(json.dumps(kept) + "\n")
