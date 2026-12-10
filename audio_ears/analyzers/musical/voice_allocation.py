"""Voice allocation — stealing, priority, polyphony. RAW VALUES ONLY."""
import numpy as np
from ..objective.spectrum import rms_db


def measure_voice_allocation(signals_per_voice_count: dict[int, np.ndarray], sr: int) -> dict:
    """Analyze voice allocation behavior at different polyphony levels.

    Input: {voice_count: mono_signal} e.g. {1: sig1, 8: sig8, 32: sig32, 128: sig128}
    """
    results = {}
    rms_values = {}

    for count, sig in sorted(signals_per_voice_count.items()):
        rms = rms_db(sig)
        rms_values[count] = rms
        has_nan = bool(np.any(np.isnan(sig)))
        has_inf = bool(np.any(np.isinf(sig)))
        results[f"voices_{count}_rms_db"] = float(rms)
        results[f"voices_{count}_stable"] = not has_nan and not has_inf

    # Check if signal degrades gracefully with more voices
    counts = sorted(rms_values.keys())
    if len(counts) >= 2:
        # Level should stay roughly consistent (within 6dB)
        rms_range = max(rms_values.values()) - min(rms_values.values())
        results["rms_range_db"] = float(rms_range)
        results["level_consistent"] = rms_range < 6.0

    # All stable?
    results["all_stable"] = all(results.get(f"voices_{c}_stable", False) for c in counts)

    return results
