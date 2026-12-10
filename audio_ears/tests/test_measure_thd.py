"""SNR and SINAD of measure_thd count only what is not the tone (#538, A16)."""
import numpy as np

from audio_ears.analyzers.objective.distortion import measure_thd

SR = 48_000


def _tone(seconds=1.0, freq=1000.0, amp=0.5):
    t = np.arange(int(SR * seconds)) / SR
    return amp * np.sin(2 * np.pi * freq * t)


def test_a_pure_sine_has_a_high_snr():
    r = measure_thd(_tone(), SR, 1000.0)
    # It read -4.4 dB: the fundamental's main lobe counted as noise.
    assert r["snr_db"] > 120, r["snr_db"]


def test_white_noise_is_measured_at_its_level():
    rng = np.random.default_rng(7)
    sig = _tone() + rng.normal(0.0, 0.005, SR)
    r = measure_thd(sig, SR, 1000.0)
    expected = 10 * np.log10((0.5 ** 2 / 2) / 0.005 ** 2)  # 37.0 dB
    assert abs(r["snr_db"] - expected) < 0.5, (r["snr_db"], expected)


def test_a_harmonic_lowers_sinad_not_snr():
    t = np.arange(SR) / SR
    sig = _tone() + 0.05 * np.sin(2 * np.pi * 3000.0 * t)
    r = measure_thd(sig, SR, 1000.0)
    assert abs(r["thd_pct"] - 10.0) < 0.2
    assert abs(r["sinad_db"] - 20.0) < 0.3, r["sinad_db"]
    assert r["snr_db"] > 100
