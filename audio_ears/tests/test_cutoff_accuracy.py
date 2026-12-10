"""9-CutoffAcc measures where an SVF low-pass is 3 dB down (#538, A6)."""
import numpy as np
from scipy.signal import lfilter

from audio_ears.analyzers.objective import fit_svf_lowpass, measure_cutoff_freq, svf_lowpass_minus3db_hz

SR = 48_000


def _svf_lowpass(x: np.ndarray, cutoff: float, k: float = 2.0) -> np.ndarray:
    """The bilinear (prewarped) low-pass 1 / (s^2 + k s + 1), as the engine's SVF."""
    g = np.tan(np.pi * cutoff / SR)
    b = np.array([g * g, 2 * g * g, g * g])
    a = np.array([1 + k * g + g * g, -2 + 2 * g * g, 1 - k * g + g * g])
    return lfilter(b / a[0], a / a[0], x)


def _noise(seconds=2.0, seed=3):
    return np.random.default_rng(seed).normal(0.0, 0.2, int(SR * seconds))


def test_the_theory_is_the_svfs_own():
    assert abs(svf_lowpass_minus3db_hz(500, 0.0, SR) - 321.9) < 0.2
    assert abs(svf_lowpass_minus3db_hz(2000, 0.0, SR) / 2000 - 0.646) < 0.001


def test_an_exact_svf_is_measured_where_it_is_3_db_down():
    ref = _noise(seed=1)
    for fc in (440, 500, 2000):
        fit = fit_svf_lowpass(_svf_lowpass(_noise(seed=2), fc), SR, ref)
        expected = svf_lowpass_minus3db_hz(fc, 0.0, SR)
        assert abs(fit["minus3db_hz"] - expected) / expected < 0.02, (fc, fit, expected)


def test_one_crossing_in_two_runs_of_noise_was_chance():
    # What 9-CutoffAcc used: the crossing of -3 dB in the ratio of two runs of
    # noise, several percent off (it read 380 Hz for 322 before the passband
    # was mended, and still 368).
    ref = _noise(seed=1)
    crossing = measure_cutoff_freq(_svf_lowpass(_noise(seed=2), 500), SR, ref_signal=ref)
    assert abs(crossing - svf_lowpass_minus3db_hz(500, 0.0, SR)) / 321.9 > 0.05


def test_a_filter_12_percent_low_is_told_apart():
    ref = _noise(seed=1)
    fit = fit_svf_lowpass(_svf_lowpass(_noise(seed=2), 500 * 0.88), SR, ref)
    expected = svf_lowpass_minus3db_hz(500, 0.0, SR)
    assert abs(fit["minus3db_hz"] - expected) / expected > 0.08, fit


def test_a_reference_through_the_filter_open_at_20_khz_is_not_taken_as_flat():
    # The suites record their reference through the same SVF set to 20 kHz,
    # which is 6 dB down there: taken as flat, 8 kHz read 11 % high (#538).
    noise = _noise(seed=2)
    ref = _svf_lowpass(noise, 20000)
    for fc in (2000, 8000, 12000):
        fit = fit_svf_lowpass(_svf_lowpass(noise, fc), SR, ref, ref_cutoff_hz=20000)
        assert abs(fit["cutoff_hz"] - fc) / fc < 0.01, (fc, fit)
    flat = fit_svf_lowpass(_svf_lowpass(noise, 8000), SR, ref)
    assert flat["cutoff_hz"] > 8000 * 1.05, flat
