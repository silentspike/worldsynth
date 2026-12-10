"""Alignment layer — sync-burst cross-correlation, MarkerEmitter protocol."""
from typing import Protocol

import numpy as np


class MarkerEmitter(Protocol):
    """Interface for emitting alignment markers. Synth-specific, NOT in core."""

    def emit_sync_burst(self, ws, duration_ms: int = 50) -> None:
        """Play a short, dry, broadband burst for alignment."""
        ...

    def restore_after_burst(self, ws) -> None:
        """Restore state after burst (e.g. re-enable FX)."""
        ...


def align_dual_capture(
    engine_sig: np.ndarray,
    ur22_sig: np.ndarray,
    sr: int,
    burst_region_s: float = 0.2,
) -> tuple[np.ndarray, np.ndarray, int]:
    """Align Engine + UR22 via cross-correlation on sync-burst region.

    Symmetric lag handling: both signals trimmed correctly regardless of lag sign.
    Burst region is removed from both signals after alignment.

    Returns: (engine_aligned, ur22_aligned, lag_samples)
    """
    from scipy.signal import correlate

    burst_samples = int(burst_region_s * sr)
    n = min(len(engine_sig), len(ur22_sig), burst_samples)
    if n < 100:
        return engine_sig, ur22_sig, 0

    corr = correlate(ur22_sig[:n], engine_sig[:n], mode='full')
    lag = int(np.argmax(np.abs(corr))) - n + 1

    # Symmetric trim: skip burst region + apply lag offset
    skip = int(burst_region_s * sr)
    if lag >= 0:
        e = engine_sig[skip:]
        u = ur22_sig[skip + lag:]
    else:
        e = engine_sig[skip + abs(lag):]
        u = ur22_sig[skip:]

    m = min(len(e), len(u))
    if m < 1:
        return engine_sig[skip:], ur22_sig[skip:], lag

    return e[:m], u[:m], lag
