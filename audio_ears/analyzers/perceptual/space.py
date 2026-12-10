"""Space — stereo width, depth, decorrelation, tail density. RAW VALUES ONLY."""
import numpy as np
from ..objective.spectrum import rms_db


def measure_space(left: np.ndarray, right: np.ndarray, sr: int) -> dict:
    """Raw spatial metrics from stereo signal."""
    min_len = min(len(left), len(right))
    left, right = left[:min_len], right[:min_len]

    if min_len < 100:
        return {"width": 0, "error": "signal too short"}

    # Mid/Side analysis
    mid = (left + right) * 0.5
    side = (left - right) * 0.5

    mid_rms = rms_db(mid)
    side_rms = rms_db(side)

    # Width: ratio of side to mid energy (0 = mono, 1 = wide)
    mid_power = np.mean(mid ** 2)
    side_power = np.mean(side ** 2)
    width = float(side_power / (mid_power + side_power + 1e-30))

    # Correlation coefficient (-1 to 1, 1 = identical, 0 = decorrelated, -1 = inverted)
    correlation = float(np.corrcoef(left, right)[0, 1])

    # Mono compatibility: mid RMS vs full stereo RMS
    stereo_rms = rms_db(np.concatenate([left, right]))
    mono_compat = float(mid_rms - stereo_rms)  # should be close to 0 for good compat

    return {
        "width": width,
        "mid_rms_db": float(mid_rms),
        "side_rms_db": float(side_rms),
        "correlation": correlation,
        "mono_compatibility_db": mono_compat,
    }
