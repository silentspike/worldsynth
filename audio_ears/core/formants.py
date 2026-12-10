"""The first formant read off a spectrum: one rule for every suite that
names F1 (the vocoder's formant suite, WP-451; the golden patches' vowel
profile, WP-513).

F1 is the lowest peak inside the band that stands F1_PROMINENCE_DB over the
spectrum around it. Not the highest point: for U (300/870 Hz) and O
(570/840 Hz) F2 lies in the band as well, and where it is louder than F1 the
highest point is F2. Nor the lowest peak within some dB of the highest: with
F2 more than that over F1 it reads F2 again. A peak's prominence does not
depend on how loud F2 is.
"""
from __future__ import annotations

import numpy as np

F1_PROMINENCE_DB = 3.0


def lowest_prominent_peak(freqs, db, lo: float, hi: float,
                          prominence_db: float = F1_PROMINENCE_DB) -> float:
    """The lowest frequency in [lo, hi] whose level is a peak standing
    `prominence_db` over the spectrum around it. The spectrum may reach past
    the band, so that a peak near its edge is judged against what lies
    beyond; a point at either end of the list is never a peak. With no such
    peak in the band, its highest point; with no point in it, NaN."""
    from scipy.signal import find_peaks
    f = np.asarray(freqs, dtype=float)
    d = np.asarray(db, dtype=float)
    inside = (f >= lo) & (f <= hi)
    if not inside.any():
        return float("nan")
    peaks, _ = find_peaks(d, prominence=prominence_db)
    peaks = [p for p in peaks if inside[p]]
    if peaks:
        return float(f[peaks[0]])
    idx = np.flatnonzero(inside)
    return float(f[idx[np.argmax(d[idx])]])
