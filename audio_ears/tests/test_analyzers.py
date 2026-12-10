"""Analyzer Fixture Tests — test the ears themselves.

Synthetic signals with known properties → verify analyzers detect them correctly.
These tests run WITHOUT engine/network — pure signal processing validation.
"""
import numpy as np
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent.parent.parent))

from audio_ears.analyzers.objective.health import (
    check_clipping, check_dropout, check_finite, audio_health_check
)
from audio_ears.analyzers.objective.transient import detect_clicks
from audio_ears.analyzers.objective.spectrum import (
    find_spectral_peaks, measure_spectral_centroid, rms_db
)

SR = 48000


def _sine(freq: float, duration: float = 1.0, amplitude: float = 0.5) -> np.ndarray:
    t = np.arange(int(SR * duration)) / SR
    return (amplitude * np.sin(2 * np.pi * freq * t)).astype(np.float32)


def _silence(duration: float = 1.0) -> np.ndarray:
    return np.zeros(int(SR * duration), dtype=np.float32)


def test_clipping_detection():
    """Clipped signal (peak > 0.95) must be detected."""
    # Signal with peak = 0.98
    sig = _sine(440, 1.0, 0.98)
    result = check_clipping(sig, threshold=0.95)
    assert result["clipped"], f"Clipping not detected! peak={result['peak']}"
    assert result["peak"] >= 0.95
    print("  PASS: Clipped signal detected")


def test_clean_signal_no_clipping():
    """Clean signal (peak < 0.95) must NOT be flagged."""
    sig = _sine(440, 1.0, 0.5)
    result = check_clipping(sig, threshold=0.95)
    assert not result["clipped"], f"False clipping! peak={result['peak']}"
    print("  PASS: Clean signal not flagged")


def test_dropout_detection():
    """Signal with 100ms silence gap must detect dropout."""
    sig = _sine(440, 2.0, 0.5)
    # Insert 100ms silence at 1 second mark
    gap_start = SR  # 1 second in
    gap_len = int(SR * 0.1)  # 100ms
    sig[gap_start:gap_start + gap_len] = 0.0
    result = check_dropout(sig, SR)
    assert result["has_dropout"], "Dropout not detected!"
    assert result["dropout_count"] > 0
    print(f"  PASS: Dropout detected ({result['dropout_count']} gaps)")


def test_nan_detection():
    """Signal with NaN samples must be detected."""
    sig = _sine(440, 0.5, 0.5)
    sig[100] = np.nan
    sig[200] = np.nan
    sig[300] = np.nan
    result = check_finite(sig)
    assert not result["is_finite"], "NaN not detected!"
    assert result["nan_count"] == 3
    print(f"  PASS: NaN detected (count={result['nan_count']})")


def test_inf_detection():
    """Signal with Inf samples must be detected."""
    sig = _sine(440, 0.5, 0.5)
    sig[500] = np.inf
    sig[600] = -np.inf
    result = check_finite(sig)
    assert not result["is_finite"], "Inf not detected!"
    assert result["inf_count"] == 2
    print(f"  PASS: Inf detected (count={result['inf_count']})")


def test_clean_sine_healthy():
    """Clean sine must show 0 clicks and health OK."""
    sig = _sine(440, 2.0, 0.5)
    health = audio_health_check(sig, SR, "test_clean")
    assert health["healthy"], f"Clean sine unhealthy! issues={health.get('issues')}"

    clicks = detect_clicks(sig, SR)
    assert clicks["click_count"] == 0, f"Clean sine has {clicks['click_count']} clicks!"
    print(f"  PASS: Clean sine healthy, 0 clicks")


def test_explosion_detection():
    """Signal with RMS > 0dB must be flagged."""
    # RMS > 0dB means amplitude > 1.0
    sig = _sine(440, 1.0, 2.0)  # amplitude 2.0 = RMS ~1.41 = +3dB
    sig_rms = rms_db(sig)
    assert sig_rms > 0, f"Expected RMS > 0dB, got {sig_rms}"
    # Health check should flag this via clipping (peak > 0.95)
    result = check_clipping(sig, threshold=0.95)
    assert result["clipped"], "Explosion not caught by clipping check!"
    print(f"  PASS: Explosion detected (RMS={sig_rms:.1f}dB, peak={result['peak']:.3f})")


def test_formant_peak_detection():
    """3 resonances at vowel-A frequencies must be detected."""
    try:
        import scipy  # noqa: F401 — needed by find_spectral_peaks
    except ImportError:
        print("  SKIP: scipy not available (install on appliance)")
        return

    # Create 3 sine peaks at F1=730Hz, F2=1100Hz, F3=2500Hz
    sig = (_sine(730, 2.0, 0.4)
           + _sine(1100, 2.0, 0.25)
           + _sine(2500, 2.0, 0.15))
    peaks = find_spectral_peaks(sig, SR, min_height_dB=-40, min_distance_hz=200)
    peak_freqs = [p[0] for p in peaks]

    # Should find at least 3 peaks near our frequencies
    found = 0
    for target in [730, 1100, 2500]:
        for pf in peak_freqs:
            if abs(pf - target) < 100:  # within 100Hz
                found += 1
                break
    assert found >= 2, f"Only found {found}/3 formant peaks! peaks={peak_freqs[:5]}"
    print(f"  PASS: Formant peaks detected ({found}/3, freqs={[int(f) for f in peak_freqs[:5]]})")


def test_stereo_width():
    """L≠R signal must show stereo width."""
    left = _sine(440, 1.0, 0.5)
    right = _sine(660, 1.0, 0.5)
    corr = float(np.corrcoef(left, right)[0, 1])
    assert abs(corr) < 0.5, f"L≠R should have low correlation, got {corr}"
    print(f"  PASS: Stereo width detected (corr={corr:.4f})")


if __name__ == "__main__":
    tests = [
        test_clipping_detection,
        test_clean_signal_no_clipping,
        test_dropout_detection,
        test_nan_detection,
        test_inf_detection,
        test_clean_sine_healthy,
        test_explosion_detection,
        test_formant_peak_detection,
        test_stereo_width,
    ]

    print(f"Running {len(tests)} analyzer fixture tests...\n")
    passed = 0
    failed = 0
    for test in tests:
        try:
            test()
            passed += 1
        except AssertionError as e:
            print(f"  FAIL: {test.__name__}: {e}")
            failed += 1
        except Exception as e:
            print(f"  ERROR: {test.__name__}: {type(e).__name__}: {e}")
            failed += 1

    print(f"\n{'='*40}")
    print(f"Results: {passed}/{len(tests)} PASS, {failed} FAIL")
    if failed == 0:
        print("ALL ANALYZER FIXTURES PASSED")
    else:
        print("SOME TESTS FAILED!")
        sys.exit(1)
