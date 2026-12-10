"""Loudness after ITU-R BS.1770: the K-weighted power of all channels, in LUFS.

For a steady sound over the whole piece given, without the gate of the
standard (a held tone has no quiet stretches to leave out). The K filter is
made for the rate at hand from its analogue design (a high shelf of +4 dB
from about 1.7 kHz and a high-pass at 38 Hz), the way libebur128 and
pyloudnorm make it; at 48 kHz that gives the coefficients the standard
tabulates. A plain RMS, which some suites called LUFS, weighs a bass as
loud as a treble of the same power.
"""
from __future__ import annotations

import numpy as np

# The analogue K filter (BS.1770-4, as derived in libebur128 and pyloudnorm).
SHELF_GAIN_DB = 3.999843853973347
SHELF_HZ = 1681.974450955533
SHELF_Q = 0.7071752369554196
SHELF_VB_EXPONENT = 0.4996667741545416
HIGHPASS_HZ = 38.13547087602444
HIGHPASS_Q = 0.5003270373238773
# Cancels the gain of the K filter at 997 Hz: a full-scale sine of 997 Hz on one channel reads -3.01 LUFS.
OFFSET_DB = -0.691


def k_filter(sr: int) -> tuple[tuple[np.ndarray, np.ndarray], tuple[np.ndarray, np.ndarray]]:
    """The two biquads of the K filter at `sr`: (b, a) of the shelf, (b, a) of the high-pass."""
    k = np.tan(np.pi * SHELF_HZ / sr)
    vh = 10.0 ** (SHELF_GAIN_DB / 20.0)
    vb = vh ** SHELF_VB_EXPONENT
    a0 = 1.0 + k / SHELF_Q + k * k
    shelf_b = np.array([(vh + vb * k / SHELF_Q + k * k) / a0, 2.0 * (k * k - vh) / a0, (vh - vb * k / SHELF_Q + k * k) / a0])
    shelf_a = np.array([1.0, 2.0 * (k * k - 1.0) / a0, (1.0 - k / SHELF_Q + k * k) / a0])
    k = np.tan(np.pi * HIGHPASS_HZ / sr)
    a0 = 1.0 + k / HIGHPASS_Q + k * k
    high_b = np.array([1.0, -2.0, 1.0])
    high_a = np.array([1.0, 2.0 * (k * k - 1.0) / a0, (1.0 - k / HIGHPASS_Q + k * k) / a0])
    return (shelf_b, shelf_a), (high_b, high_a)


def loudness_lufs(channels, sr: int, settle_s: float = 0.1) -> float:
    """The loudness of the channels together, LUFS; the first `settle_s` after the filters start are left out."""
    from scipy.signal import lfilter

    (sb, sa), (hb, ha) = k_filter(sr)
    skip = int(settle_s * sr)
    power = 0.0
    for channel in channels:
        x = np.asarray(channel, dtype=np.float64)
        if len(x) <= 2 * skip:
            raise ValueError(f"too short for a loudness: {len(x)} samples")
        y = lfilter(hb, ha, lfilter(sb, sa, x))[skip:]
        power += float(np.mean(y * y))
    return OFFSET_DB + 10.0 * np.log10(max(power, 1e-300))
