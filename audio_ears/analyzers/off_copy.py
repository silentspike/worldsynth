"""What a copy over the analog loop holds that its capture does not explain.

A held note on stairs has its edges on whole samples. The converters round them: a copy without a fault lies up to 47 %
of the peak off its stairs. What they do is linear and the same for every sample, so the copy is held against the
capture of the same take behind the best linear path, and the largest difference in time is what went wrong on the way.
An average of the power (path_scoring.channel_residual) does not see one wrong sample.
"""
from __future__ import annotations

import numpy as np

# Samples the path reaches to each side. Half a sample of delay reads 0.80 % at 128, 0.23 % here, and it is the delay an
# ideal band limit spreads the most; a copy of a saw over the real loop reads 0.05 %.
REACH = 256
# A difference is told from the median of this long before it: a lasting step counts whole, and not half before and half
# after it.
BEFORE_S = 0.002


def _path(capture: np.ndarray, copy: np.ndarray) -> np.ndarray:
    """The least squares path from `capture` to `copy[REACH:-REACH]`, for `np.convolve(capture, path, "valid")`.

    Over that stretch alone, where every sample has all it is made of: with the ends taken as silence a copy 5 samples
    late read 1.7 %.
    """
    from scipy.linalg import cho_factor, cho_solve

    size, wide = len(capture), 2 * REACH + 1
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


def off_copy(copy: np.ndarray, capture: np.ndarray, sr: int) -> dict:
    """{"worst": the largest difference as a share of the peak, "at_s": where}, for two takes that begin together, to a
    few samples. Silence, less than half a second and what is no number are infinitely far."""
    from scipy.ndimage import median_filter
    from scipy.signal import fftconvolve

    size = min(len(copy), len(capture))
    copy, capture = (np.asarray(x[:size], dtype=np.float64) for x in (copy, capture))
    if size < sr // 2 or not all(np.isfinite(x).all() and np.ptp(x) > 0.0 for x in (copy, capture)):
        return {"worst": float("inf"), "at_s": 0.0}
    copy, capture = copy - copy.mean(), capture - capture.mean()
    made = fftconvolve(capture, _path(capture, copy), mode="valid")
    rest = copy[REACH:size - REACH] - made
    before = int(BEFORE_S * sr) | 1
    off = np.abs(rest[before:] - median_filter(rest, before)[before // 2:len(rest) - before + before // 2])
    # The peak the capture has, as loud as the copy: its edges overshoot, and that is no height of the sound.
    peak = np.max(np.abs(capture)) * np.linalg.norm(made) / np.linalg.norm(capture[REACH:size - REACH])
    at = int(np.argmax(off))
    return {"worst": float(off[at] / peak) if peak > 0.0 else float("inf"), "at_s": (at + before + REACH) / sr}
