"""measure_aliasing looks at every fold, also under 828 Hz (#538, A4)."""
import numpy as np

from audio_ears.analyzers.objective.distortion import measure_aliasing

SR = 48_000


def _saws(freq: float):
    t = np.arange(SR) / SR
    naive = 2.0 * ((t * freq) % 1.0) - 1.0
    limited = np.zeros_like(t)
    k = 1
    while k * freq < SR / 2:
        limited += (2.0 / np.pi) * ((-1) ** (k + 1)) * np.sin(2 * np.pi * k * freq * t) / k
        k += 1
    return naive, limited


def test_a_naive_saw_on_c5_aliases_and_a_band_limited_one_does_not():
    naive, limited = _saws(523.25)
    bad, good = measure_aliasing(naive, SR, 523.25), measure_aliasing(limited, SR, 523.25)
    # Before: 0 folds looked at, both read 184 dB.
    assert bad["alias_count"] > 10 and good["alias_count"] > 10
    assert bad["rejection_db"] < 60, bad["rejection_db"]
    assert good["rejection_db"] > 100, good["rejection_db"]


def test_folds_beyond_the_first_are_found():
    naive, _ = _saws(261.63)  # C4: its harmonics fold many times
    r = measure_aliasing(naive, SR, 261.63)
    assert r["alias_count"] > 50
    assert r["rejection_db"] < 60
