"""Each channel of the UR22 copy against the engine's, by what a linear path leaves over (#538, A9)."""
import numpy as np
from scipy.signal import butter, sosfilt

from audio_ears.core.path_scoring import channel_residual

SR = 48000


def _engine(seconds=2.0, seed=1):
    rng = np.random.default_rng(seed)
    t = np.arange(int(SR * seconds)) / SR
    return 0.3 * np.sign(np.sin(2 * np.pi * 220 * t)) * 0.2 + 0.05 * rng.standard_normal(len(t))


def _loop(x):
    # The converters: a gain, a band limit, a phase that turns at the top.
    return 0.56 * sosfilt(butter(4, 21000, fs=SR, output="sos"), x)


def test_a_clean_copy_leaves_almost_nothing():
    x = _engine()
    found = channel_residual(x, _loop(x), SR)
    assert found["residual_db"] < -30.0 and found["polarity"] == 1


def test_a_foreign_part_10_db_under_the_signal_is_seen_where_the_correlation_passed_it():
    x = _engine()
    hum = np.sin(2 * np.pi * 50 * np.arange(len(x)) / SR)
    hum *= np.sqrt(np.mean(x ** 2) / np.mean(hum ** 2)) * 10 ** (-10 / 20)
    # The hum alone takes the normalised correlation to 1/sqrt(1.1) = 0.953,
    # above the 0.9 the comparison asked for.
    with_hum = x + hum
    corr = float(np.dot(x, with_hum) / np.sqrt(np.dot(x, x) * np.dot(with_hum, with_hum)))
    assert abs(corr - 1 / np.sqrt(1.1)) < 0.005 and corr > 0.9
    found = channel_residual(x, _loop(with_hum), SR)
    assert -11.0 < found["residual_db"] < -9.0


def test_an_inverted_channel_is_named():
    x = _engine()
    assert channel_residual(x, -_loop(x), SR)["polarity"] == -1


def test_a_channel_with_a_foreign_part_or_inverted_is_a_fault():
    from audio_ears.core.path_scoring import channel_faults, residual_limit_db

    cal = {"ur22_noise_floor_db": -90.0}
    clean = {"residual_db": -60.0, "polarity": 1, "ur22_level_db": -25.0}
    hum = {"residual_db": -10.0, "polarity": 1, "ur22_level_db": -25.0}
    inverted = {"residual_db": -60.0, "polarity": -1, "ur22_level_db": -25.0}
    assert channel_faults([clean, clean], cal) == []
    assert channel_faults([clean, hum], cal) == ["R -10.0dB not the engine's (limit -20.0dB)"]
    assert channel_faults([clean, inverted], cal) == ["R inverted"]
    # A loop that inverts both is calibrated so: no fault.
    assert channel_faults([inverted, inverted], {**cal, "ur22_polarity": -1}) == []
    # A quiet channel may carry the loop's noise: -90 against -80 is -10, plus 6.
    assert residual_limit_db(-80.0, cal) == -4.0
    assert residual_limit_db(-25.0, cal) == -20.0
