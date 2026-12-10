"""Unison behavior — spread, phase, beating. RAW VALUES ONLY."""
import numpy as np
from ..objective.spectrum import rms_db, flattop_fft


def measure_unison(signal_mono: np.ndarray, signal_stereo_l: np.ndarray,
                   signal_stereo_r: np.ndarray, sr: int) -> dict:
    """Analyze unison spread, beating, and stereo distribution."""
    # Beating detection via amplitude modulation
    import librosa
    rms_env = librosa.feature.rms(y=signal_mono.astype(np.float32), frame_length=1024, hop_length=256)[0]
    rms_std = float(np.std(rms_env))
    rms_mean = float(np.mean(rms_env))
    beating_depth = rms_std / (rms_mean + 1e-10)

    # Stereo spread (width from L/R difference)
    mid = (signal_stereo_l + signal_stereo_r) * 0.5
    side = (signal_stereo_l - signal_stereo_r) * 0.5
    mid_rms = rms_db(mid)
    side_rms = rms_db(side)
    spread = float(side_rms - mid_rms)  # higher = wider spread

    # Phase coherence between L and R
    min_len = min(len(signal_stereo_l), len(signal_stereo_r))
    if min_len > 100:
        correlation = float(np.corrcoef(signal_stereo_l[:min_len], signal_stereo_r[:min_len])[0, 1])
    else:
        correlation = 1.0

    return {
        "beating_depth": float(beating_depth),
        "stereo_spread_db": spread,
        "lr_correlation": correlation,
        "rms_mean": rms_mean,
        "rms_std": rms_std,
    }
