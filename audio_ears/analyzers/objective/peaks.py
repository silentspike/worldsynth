"""The true peak of a signal: its highest value between the samples as well.

A converter makes a continuous wave of the samples, and that wave can rise
above the highest sample: a sine at a quarter of the rate, sampled 45 degrees
off its peaks, has every sample at 0.707 and peaks at 1.0 in between. What
lies over full scale between the samples is clipped by the converter's own
reconstruction, however well the samples were bounded.

ITU-R BS.1770-4, Annex 2 (unchanged in -5) finds those peaks by oversampling
four times with a FIR of 48 taps, twelve for each of the four phases, and
takes the largest absolute value. The filter is the one printed there. In
floating point the 12.04 dB of headroom the Annex begins with are not needed
(Annex 2, 3). Its four phases lie an eighth, three eighths, five eighths and
seven eighths of a sample after a sample, and their gain at low frequencies
is +0.014 dB (phases 0 and 3) and -0.24 dB (phases 1 and 2), and the two in
the middle swing with the pitch: +0.22 dB at 4186 Hz, -0.22 dB at 8 kHz,
+0.21 dB at 12544 Hz, +0.17 dB at 19 kHz. That is the meter of the
standard, and `true_peak` is it.

It is not good enough to hold a limiter to its limit: a sine of 12544 Hz
whose wave peaked 0.01 dB under the limit of the engine's output stage read
0.19 dB over it, which is over full scale (2026-11-26). `wave_peak` reads
the wave itself: eight points a sample from a sinc under a Kaiser window 128
samples long, flat to 21.5 kHz at 48 kHz with the images 100 dB down.
"""
from __future__ import annotations

import numpy as np

# Annex 2, 3: one row a phase, its twelve taps in the order printed.
BS1770_PHASES = np.array([
    [0.0017089843750, 0.0109863281250, -0.0196533203125, 0.0332031250000, -0.0594482421875, 0.1373291015625,
     0.9721679687500, -0.1022949218750, 0.0476074218750, -0.0266113281250, 0.0148925781250, -0.0083007812500],
    [-0.0291748046875, 0.0292968750000, -0.0517578125000, 0.0891113281250, -0.1665039062500, 0.4650878906250,
     0.7797851562500, -0.2003173828125, 0.1015625000000, -0.0582275390625, 0.0330810546875, -0.0189208984375],
    [-0.0189208984375, 0.0330810546875, -0.0582275390625, 0.1015625000000, -0.2003173828125, 0.7797851562500,
     0.4650878906250, -0.1665039062500, 0.0891113281250, -0.0517578125000, 0.0292968750000, -0.0291748046875],
    [-0.0083007812500, 0.0148925781250, -0.0266113281250, 0.0476074218750, -0.1022949218750, 0.9721679687500,
     0.1373291015625, -0.0594482421875, 0.0332031250000, -0.0196533203125, 0.0109863281250, 0.0017089843750],
])


def oversampled(signal: np.ndarray) -> np.ndarray:
    """The signal at four times its rate, as Annex 2 makes it (the four phases in the order of their times)."""
    x = np.asarray(signal, dtype=np.float64)
    taps = BS1770_PHASES.shape[1]
    if len(x) < taps:
        raise ValueError(f"a true peak needs {taps} samples at least, got {len(x)}")
    # Only where the filter lies wholly on the signal: at the ends of a
    # recording it would see a step from silence and ring over it.
    phases = [np.convolve(x, phase, mode="valid") for phase in BS1770_PHASES]
    return np.stack(phases, axis=1).reshape(-1)


def true_peak(signal: np.ndarray) -> float:
    """The highest absolute value of the signal between its samples as well (linear)."""
    return float(np.max(np.abs(oversampled(signal))))


def true_peak_dbtp(signal: np.ndarray) -> float:
    """The true peak in dB against full scale (dBTP)."""
    return float(20.0 * np.log10(max(true_peak(signal), 1e-15)))


# A sinc of this many samples to each side, under a Kaiser window: the
# band between its pass band and half the rate is (100 - 8) / (2.285 * 127)
# = 0.317 rad wide, 0.05 of the rate (2.4 kHz at 48 kHz).
WAVE_REACH = 64
WAVE_PARTS = 8
WAVE_KAISER_BETA = 10.0


def _wave_taps(between: float, reach: int = WAVE_REACH) -> np.ndarray:
    """The taps for the wave `between` (0 to 1) of the way from one sample to the next: tap i lies on
    the sample i + 1 - reach after the first of the two. They sum to 1."""
    t = between - (np.arange(2 * reach) + 1.0 - reach)
    along = t / reach
    taps = np.sinc(t) * np.i0(WAVE_KAISER_BETA * np.sqrt(np.maximum(1.0 - along * along, 0.0))) / np.i0(WAVE_KAISER_BETA)
    return taps / taps.sum()


def wave_points(signal: np.ndarray, parts: int = WAVE_PARTS, reach: int = WAVE_REACH) -> np.ndarray:
    """The wave through `signal` at `parts` points a sample (the samples themselves among them), where
    the sinc lies wholly on the signal: one row a sample, from sample `reach - 1` on."""
    x = np.asarray(signal, dtype=np.float64)
    if len(x) < 2 * reach:
        raise ValueError(f"the wave between the samples needs {2 * reach} samples at least, got {len(x)}")
    count = len(x) - 2 * reach + 1
    rows = [x[reach - 1:reach - 1 + count]]
    for part in range(1, parts):
        # np.convolve turns its second argument round; the taps are given oldest first.
        rows.append(np.convolve(x, _wave_taps(part / parts, reach)[::-1], mode="valid"))
    return np.stack(rows, axis=1)


def wave_peak(signal: np.ndarray) -> float:
    """The highest absolute value of the wave a converter makes of `signal` (linear).

    The crest lies between two of the points as a rule (at 21 kHz they are
    0.34 rad apart, and the highest of them can be 0.13 dB under it; a tone
    locked to the rate shows the same points again and again): it is taken
    from the parabola through the highest point and the two beside it.
    """
    points = np.abs(wave_points(signal)).reshape(-1)
    i = int(np.argmax(points))
    if i == 0 or i == len(points) - 1:
        return float(points[i])
    before, top, after = points[i - 1], points[i], points[i + 1]
    bend = before - 2.0 * top + after
    if bend >= 0.0:
        return float(top)
    return float(top - 0.125 * (after - before) ** 2 / bend)


def wave_peak_db(signal: np.ndarray) -> float:
    """The peak of the wave in dB against full scale."""
    return float(20.0 * np.log10(max(wave_peak(signal), 1e-15)))
