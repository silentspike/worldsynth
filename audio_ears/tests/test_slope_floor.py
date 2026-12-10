"""The slope of a filter is fitted where the recording shows the filter, not the noise of the path."""
import numpy as np
from scipy.signal import butter, sosfilt

from audio_ears.analyzers.objective import measure_slope

SR = 48000


def _through_a_ladder(level_db: float, seconds: float = 3.0, seed: int = 1) -> np.ndarray:
    rng = np.random.default_rng(seed)
    noise = rng.standard_normal(int(seconds * SR))
    out = sosfilt(butter(4, 1000, btype="low", fs=SR, output="sos"), noise)     # 24 dB an octave
    return out / np.sqrt(np.mean(out ** 2)) * 10 ** (level_db / 20)


def _floor(level_db: float, seconds: float = 2.0, seed: int = 2) -> np.ndarray:
    return np.random.default_rng(seed).standard_normal(int(seconds * SR)) * 10 ** (level_db / 20)


def test_without_a_floor_nothing_changes():
    # Octave points up to half the sample rate, where a digital filter of four poles falls faster than
    # 24 dB an octave: the engine's own capture reads 28.6 for its ladder, and this model 29.3.
    got = measure_slope(_through_a_ladder(-36.7), SR, 1000)
    assert 27.0 < abs(got["slope_db_oct"]) < 31.0
    assert got["points"] == 4 and not got["ended_at_floor"]


def test_through_the_loop_the_old_fit_reads_the_floor():
    # A voice of noise at -42.6 dBFS in the loop (-36.7 from the engine, 5.9 dB of loop), the loop's noise at -93.6.
    recording = _through_a_ladder(-42.6) + _floor(-93.6, seconds=3.0, seed=5)
    without = abs(measure_slope(recording, SR, 1000)["slope_db_oct"])
    assert without < 19.0            # as measured on the appliance: 15.7 and 16.5 dB an octave
    with_floor = measure_slope(recording, SR, 1000, floor=_floor(-93.6))
    assert abs(with_floor["slope_db_oct"]) == __import__("pytest").approx(24.0, abs=2.5)
    assert with_floor["ended_at_floor"] and with_floor["points"] >= 4
    assert with_floor["fit_r2"] > 0.95


def test_a_filter_that_leaks_is_not_excused_by_the_floor():
    # A stopband that stops falling 40 dB down, far above the noise of the path, is the filter's fault:
    # the fit keeps those points and the slope comes out too flat.
    rng = np.random.default_rng(3)
    noise = rng.standard_normal(3 * SR)
    leaky = sosfilt(butter(4, 1000, btype="low", fs=SR, output="sos"), noise) + noise * 10 ** (-40 / 20)
    leaky = leaky / np.sqrt(np.mean(leaky ** 2)) * 10 ** (-42.6 / 20)
    got = measure_slope(leaky + _floor(-93.6, seconds=3.0, seed=5), SR, 1000, floor=_floor(-93.6))
    assert abs(got["slope_db_oct"]) < 14.0


def test_nothing_above_the_floor_is_no_slope():
    got = measure_slope(_floor(-93.6, seconds=3.0, seed=7), SR, 1000, floor=_floor(-93.6))
    assert got["slope_db_oct"] == 0 and got["fit_r2"] == 0 and got["ended_at_floor"]
