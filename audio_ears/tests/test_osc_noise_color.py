"""O17 noise: the colour by octave bands, and stereo noise by its decorrelation (#120, 2026-11-26).

One Welch bin an octave wobbled by about 0.7 dB and R² >= 0.7 was asked of
white noise, where a line explains nothing: a clean take scored 8. The
stereo take was judged by its left channel alone.
"""
import numpy as np

from audio_ears.suites.osc_analyzers import OscNoiseColorAnalyzer

SR = 48000


def _noise(slope_db_oct, seconds=2.0, seed=1):
    rng = np.random.default_rng(seed)
    n = int(seconds * SR)
    spectrum = np.fft.rfft(rng.standard_normal(n))
    f = np.fft.rfftfreq(n, 1 / SR)
    f[0] = f[1]
    spectrum *= (f / 1000.0) ** (slope_db_oct / (20 * np.log10(2.0)))
    x = np.fft.irfft(spectrum, n)
    return 0.2 * x / np.sqrt(np.mean(x**2))


def _score(signal, nominal, **ctx):
    return OscNoiseColorAnalyzer().analyze_and_score(signal, SR, expected_slope=nominal, **ctx)


def test_each_colour_by_its_series_scores_nine_or_more():
    for nominal, slope in ((0, 0.0), (-3, -3.0103), (-6, -6.0206)):
        got = _score(_noise(slope), nominal)
        assert got["score"] >= 9, (nominal, got["detail"])
        assert got["slope_error"] < 0.15


def test_a_colour_half_a_decibel_an_octave_off_is_marked_down():
    got = _score(_noise(-3.0103 + 0.6), -3)
    assert got["score"] <= 8, got["detail"]


def test_white_noise_needs_no_fit_to_a_line_it_does_not_have():
    # The old R² of a flat spectrum was the wobble of its estimate; a clean
    # white noise scored 8 by it. Several seeds, all of them clean.
    for seed in range(5):
        got = _score(_noise(0.0, seed=seed), 0)
        assert got["score"] >= 9, got["detail"]
    # Pink noise passed off as white.
    pink = _score(_noise(-3.0103), 0)
    assert pink["score"] < 9, pink["detail"]


def test_stereo_noise_by_the_decorrelation_of_its_channels():
    left, right = _noise(0.0, seed=3), _noise(0.0, seed=4)
    apart = _score(np.stack([left, right], axis=1), 0, expect_decorrelated=True)
    assert abs(apart["decorrelation"]) < 0.02 and apart["score"] >= 9, apart["detail"]
    same = _score(np.stack([left, left], axis=1), 0, expect_decorrelated=True)
    assert same["decorrelation"] > 0.99 and same["score"] <= 4
    half = _score(np.stack([left, 0.7 * left + 0.7 * right], axis=1), 0, expect_decorrelated=True)
    assert half["score"] <= 7
    mono = _score(left, 0, expect_decorrelated=True)
    assert mono["score"] <= 3


def test_silence_scores_three():
    assert _score(np.zeros(2 * SR), 0)["score"] == 3


def _lowpassed(noise, corner_hz):
    from scipy.signal import butter, sosfilt
    sos = butter(2, corner_hz, fs=SR, output="sos")
    y = sosfilt(sos, noise)
    return y * np.sqrt(np.mean(noise**2) / np.mean(y**2))


def test_keytrack_by_its_corner_against_the_noise_without_it():
    corner = 16.0 * 261.6256
    dry, other = _noise(0.0, seed=5), _noise(0.0, seed=6)
    wet = _lowpassed(other, corner)
    got = _score(wet, 0, keytrack_corner_hz=corner, ref_signal=dry)
    assert abs(got["keytrack_corner_off_oct"]) < 0.05 and got["score"] >= 9, got["detail"]
    # 12 times the note instead of 16: off by 0.42 of an octave.
    wrong = _score(_lowpassed(other, 12.0 * 261.6256), 0, keytrack_corner_hz=corner, ref_signal=dry)
    assert wrong["score"] <= 4, wrong["detail"]
    # No keytrack at all: the noise never falls 3 dB.
    flat = _score(other, 0, keytrack_corner_hz=corner, ref_signal=dry)
    assert flat["score"] == 3


def _through_a_converter(x, top=21000.0):
    """What a converter at this rate passes: nothing over `top`."""
    spectrum = np.fft.rfft(x)
    spectrum[np.fft.rfftfreq(len(x), 1.0 / SR) > top] = 0.0
    return np.fft.irfft(spectrum, len(x))


def test_keytrack_keeps_its_level_over_a_loop_that_ends_at_21_khz():
    # The engine starts the same noise with each note (the two takes of a run
    # are coherent to 1.000 from 100 Hz to 3 kHz), so both sides have one
    # seed. Two seeds over 2 s scatter the corner by 0.05 of an octave.
    corner = 16.0 * 261.6256
    dry = _noise(0.0, seed=5)
    wet = _lowpassed(dry, corner)
    loop = _score(_through_a_converter(wet), 0, keytrack_corner_hz=corner, ref_signal=_through_a_converter(dry))
    straight = _score(wet, 0, keytrack_corner_hz=corner, ref_signal=dry)
    assert abs(loop["keytrack_level_db"]) <= 0.25 and loop["score"] == 10, loop["detail"]
    assert abs(loop["keytrack_level_db"] - straight["keytrack_level_db"]) < 0.05
    # A noise that is 0.7 dB too loud or too quiet is found on either path.
    for off in (0.7, -0.7):
        wrong = wet * 10 ** (off / 20.0)
        for x, ref in ((wrong, dry), (_through_a_converter(wrong), _through_a_converter(dry))):
            got = _score(x, 0, keytrack_corner_hz=corner, ref_signal=ref)
            assert abs(got["keytrack_level_db"] - off) < 0.2 and got["score"] < 9, got["detail"]
