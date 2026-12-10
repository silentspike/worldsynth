"""Audio Health Checks — mandatory for EVERY test recording.

Three non-negotiable checks that must pass before any scoring:
1. Clipping: peak >= 0.99 → FAIL
2. Dropout: short silence gaps in active signal → FAIL
3. NaN/Inf: any non-finite sample → FAIL

These are not scored — they are hard gates. A clipped recording
cannot be "10/10 PASS" no matter what the other metrics say.
"""
import numpy as np

from ...core.levels import at_voice_level


def check_clipping(signal: np.ndarray, threshold: float = 0.95) -> dict:
    """Check for digital clipping / soft-limiter engagement.

    Threshold 0.95 catches softClip engagement — the engine's Padé tanh
    limiter compresses above 0.95, so any peak above that means the signal
    was driven into the limiter. This sounds like clipping on monitors
    even though the recorded samples never exceed 1.0.

    Returns:
        peak: maximum absolute sample value
        clip_count: number of samples >= threshold
        clipped: True if limiter engagement detected
        sustained_clip: True if >100 consecutive samples above threshold (severe)
    """
    abs_sig = np.abs(signal)
    peak = float(np.max(abs_sig)) if len(signal) > 0 else 0.0
    clip_mask = abs_sig >= threshold
    clip_count = int(np.sum(clip_mask))

    # Detect sustained clipping (>100 consecutive samples = >2ms at 48kHz)
    sustained = False
    if clip_count > 0:
        runs = np.diff(np.where(np.concatenate(([clip_mask[0]],
                       clip_mask[:-1] != clip_mask[1:], [True])))[0])[::2]
        if len(runs) > 0 and np.max(runs) > 100:
            sustained = True

    return {
        "peak": peak,
        "clip_count": clip_count,
        "clipped": clip_count > 0,
        "sustained_clip": sustained,
    }


def check_dropout(signal: np.ndarray, sr: int,
                  window_ms: float = 10.0,
                  threshold_db: float = at_voice_level(-60.0),
                  min_active_db: float = at_voice_level(-40.0)) -> dict:
    """Check for audio dropouts (sudden silence in active signal).

    Only flags dropouts if the signal is otherwise active (RMS > min_active_db).
    A recording of intentional silence is not a dropout.

    Returns:
        dropout_count: number of dropout windows detected
        dropout_positions_ms: list of dropout start positions
        has_dropout: True if dropouts detected in active signal
    """
    if len(signal) < 100:
        return {"dropout_count": 0, "dropout_positions_ms": [], "has_dropout": False}

    # Check if signal is active at all
    overall_rms = float(20 * np.log10(np.sqrt(np.mean(signal ** 2)) + 1e-30))
    if overall_rms < min_active_db:
        return {"dropout_count": 0, "dropout_positions_ms": [], "has_dropout": False}

    window_samples = max(1, int(sr * window_ms / 1000.0))
    # Skip first 30% (attack transient) and last 5% (release)
    start = int(len(signal) * 0.3)
    end = int(len(signal) * 0.95)
    active = signal[start:end]

    dropout_positions = []
    for i in range(0, len(active) - window_samples, window_samples):
        chunk = active[i:i + window_samples]
        chunk_rms = float(20 * np.log10(np.sqrt(np.mean(chunk ** 2)) + 1e-30))
        if chunk_rms < threshold_db:
            pos_ms = (start + i) / sr * 1000.0
            dropout_positions.append(pos_ms)

    return {
        "dropout_count": len(dropout_positions),
        "dropout_positions_ms": dropout_positions[:20],  # limit output
        "has_dropout": len(dropout_positions) > 0,
    }


def check_finite(signal: np.ndarray) -> dict:
    """Check for NaN or Inf samples.

    Returns:
        nan_count: number of NaN samples
        inf_count: number of Inf samples
        is_finite: True if all samples are finite
    """
    nan_count = int(np.sum(np.isnan(signal)))
    inf_count = int(np.sum(np.isinf(signal)))
    return {
        "nan_count": nan_count,
        "inf_count": inf_count,
        "is_finite": nan_count == 0 and inf_count == 0,
    }


class OverdriveMode:
    """Oversteuerungslogik: hard clip vs hot resonance vs normal."""
    NORMAL = "normal"          # peak >= 0.95 = FAIL
    HOT_RESONANCE = "hot"     # peak 0.95-0.99 = WARNING, >= 0.99 = FAIL
    SELFOSC = "selfosc"       # peak < 0.99 = OK (self-osc is expected to be loud)


def audio_health_check(signal: np.ndarray, sr: int, name: str = "",
                       ur22_signal: np.ndarray | None = None,
                       mode: str = OverdriveMode.NORMAL) -> dict:
    """Run all 3 health checks on a signal + optional UR22 verification.

    If ANY check fails, the recording is unhealthy and the test should
    either FAIL or have its score capped.

    Args:
        signal: Engine capture (f32 mono)
        sr: Sample rate
        name: Recording name for logging
        ur22_signal: Optional UR22 loopback recording for analog clipping check

    Returns:
        healthy: True only if ALL checks pass
        clipping: check_clipping result
        dropout: check_dropout result
        finite: check_finite result
        ur22_clipping: check_clipping result on UR22 (if provided)
        issues: list of human-readable issue descriptions
    """
    # Mode-dependent clipping threshold
    if mode == OverdriveMode.SELFOSC:
        clip = check_clipping(signal, threshold=0.99)   # only hard digital overload
    elif mode == OverdriveMode.HOT_RESONANCE:
        clip = check_clipping(signal, threshold=0.99)   # hard clip only; 0.95-0.99 is tagged separately
    else:
        clip = check_clipping(signal, threshold=0.95)   # standard: any limiter engagement = FAIL

    drop = check_dropout(signal, sr)
    finite = check_finite(signal)

    issues = []
    if not finite["is_finite"]:
        issues.append(f"NaN={finite['nan_count']} Inf={finite['inf_count']}")
    if clip["clipped"]:
        severity = "SUSTAINED CLIP" if clip.get("sustained_clip") else "HARD CLIP" if mode != OverdriveMode.NORMAL else "CLIP"
        issues.append(f"{severity} peak={clip['peak']:.4f} count={clip['clip_count']}")
    elif mode == OverdriveMode.HOT_RESONANCE and clip["peak"] >= 0.95:
        # Not a hard fail but tag it
        issues.append(f"HOT_RESO peak={clip['peak']:.4f}")
    if drop["has_dropout"]:
        issues.append(f"DROPOUT {drop['dropout_count']} gaps")

    # UR22 analog clipping check
    ur22_clip = None
    if ur22_signal is not None and len(ur22_signal) > 100:
        ur22_clip = check_clipping(ur22_signal, threshold=0.95)
        if ur22_clip["clipped"]:
            issues.append(f"UR22 CLIP peak={ur22_clip['peak']:.4f} count={ur22_clip['clip_count']}")

    healthy = (finite["is_finite"] and not clip["clipped"] and not drop["has_dropout"]
               and (ur22_clip is None or not ur22_clip["clipped"]))

    if issues and name:
        print(f"    ! {name}: {', '.join(issues)}")

    return {
        "healthy": healthy,
        "clipping": clip,
        "dropout": drop,
        "finite": finite,
        "ur22_clipping": ur22_clip,
        "issues": issues,
    }
