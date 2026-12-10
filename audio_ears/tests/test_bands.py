"""Noise colours against white noise, band by band (the measurement under the colored_noise suite)."""
import numpy as np
import pytest

from audio_ears.analyzers.objective.bands import (
    OCTAVE_OF_PINK_DB, band_edges, band_ratio_db, colour_against_white, colour_power, correlation,
    third_octave_centres,
)

SR = 48000


def _white(seconds, seed):
    return np.random.default_rng(seed).uniform(-1.0, 1.0, int(seconds * SR))


def _through(white, power):
    """`white` through a filter of the power response `power(freqs)`, made in the spectrum of the whole take."""
    spectrum = np.fft.rfft(white)
    freqs = np.fft.rfftfreq(len(white), 1.0 / SR)
    return np.fft.irfft(spectrum * np.sqrt(power(freqs)), len(white))


def _one_pole_power(freqs, pole):
    """y = pole y + (1 - pole) x, as the engine's brown noise (pole 1/1.02)."""
    w = 2.0 * np.pi * freqs / SR
    return (1.0 - pole) ** 2 / (1.0 + pole * pole - 2.0 * pole * np.cos(w))


def test_the_third_octaves_of_the_audio_band():
    centres = third_octave_centres(20.0, 20000.0)
    assert len(centres) == 31
    assert centres[0] == pytest.approx(19.686, abs=0.01)
    assert centres[-1] == pytest.approx(20158.7, abs=0.5)
    lo, hi = band_edges(centres)
    assert np.allclose(hi / lo, 2.0 ** (1.0 / 3.0))
    assert np.allclose(hi[:-1], lo[1:])


def test_pink_and_brown_made_from_the_same_white_noise_read_their_colour_band_by_band():
    white = _white(6.0, 1)
    for exponent in (1.0, 2.0):
        coloured = 0.1 * _through(white, lambda f: colour_power(f, exponent, SR, 10.0))
        found = colour_against_white(coloured, white, SR, exponent, highpass_hz=10.0)
        assert np.max(np.abs(found["deviation_db"])) < 0.05
        assert found["slope_db_per_octave"] == pytest.approx(-exponent * OCTAVE_OF_PINK_DB, abs=0.01)
        # Under what the suite allows the measurement for a 9 (0.1 dB).
        assert np.max(found["scatter_db"]) < 0.1
        assert abs(found["infrasonic_excess_db"]) < 0.2


def test_a_brown_that_is_flat_under_its_corner_is_found_at_the_bottom():
    # The engine's leaky integrator: its corner at ln(1.02) 48000 / 2 pi = 151 Hz.
    white = _white(6.0, 2)
    brown = _through(white, lambda f: _one_pole_power(f, 1.0 / 1.02) * colour_power(f, 0.0, SR, 10.0))
    found = colour_against_white(brown, white, SR, 2.0, highpass_hz=10.0)
    assert found["centres"][found["worst"]] < 100.0
    assert np.max(np.abs(found["deviation_db"])) > 5.0
    assert found["slope_db_per_octave"] > -5.5
    # The measurement is sure of it: well under the 0.3 dB and more that
    # two different sequences scatter by (0.19 dB in the CI's first run).
    assert np.max(found["scatter_db"]) < 0.25, np.max(found["scatter_db"])


def test_a_coloured_noise_of_another_sequence_shows_its_scatter():
    white = _white(6.0, 3)
    other = _through(_white(6.0, 4), lambda f: colour_power(f, 1.0, SR, 10.0))
    found = colour_against_white(other, white, SR, 1.0, highpass_hz=10.0)
    # The lowest third-octaves rest on a handful of bins in each piece.
    assert np.max(found["scatter_db"][:5]) > 0.3


def test_more_below_20_hz_than_the_highpass_leaves_is_read_as_an_excess():
    white = _white(6.0, 5)
    unfiltered = _through(white, lambda f: colour_power(f, 1.0, SR, None))
    found = colour_against_white(unfiltered, white, SR, 1.0, highpass_hz=10.0)
    # 1/f from 1 to 17.5 Hz is ln(17.5) = 2.86 against 0.59 behind the
    # 10 Hz high-pass: 6.9 dB more.
    assert found["infrasonic_excess_db"] > 5.0


def test_too_short_a_take_is_refused():
    with pytest.raises(ValueError, match="too short"):
        colour_against_white(_white(2.0, 6), _white(2.0, 6), SR, 1.0)


def test_two_independent_noises_scatter_by_what_their_bands_hold():
    a, b = _white(12.0, 7), _white(12.0, 8)
    edges = (20.0, 200.0, 2000.0, 20000.0)
    bands = band_ratio_db(a, b, SR, edges)
    for band in bands:
        # 4.34 sqrt(2 / (B T)) for white noise.
        expected = 10.0 / np.log(10.0) * np.sqrt(2.0 / ((band["hi_hz"] - band["lo_hz"]) * 12.0))
        assert band["sigma_db"] == pytest.approx(expected, rel=0.2)
        assert abs(band["ratio_db"]) < 5.0 * band["sigma_db"]
    louder = band_ratio_db(a * 10 ** (0.5 / 20.0), a, SR, edges)
    assert all(band["ratio_db"] == pytest.approx(0.5, abs=1e-9) for band in louder)


def test_independent_noises_are_uncorrelated_and_shared_ones_are_not():
    a, b = _white(4.0, 9), _white(4.0, 10)
    apart = correlation(a, b)
    assert apart["sigma"] == pytest.approx(1.0 / np.sqrt(len(a)), rel=0.1)
    assert abs(apart["r"]) < 5.0 * apart["sigma"]
    assert correlation(a, a)["r"] == pytest.approx(1.0, abs=1e-12)
    # Half of the power shared: r = 1 / sqrt(2).
    assert correlation(a, (a + b) / np.sqrt(2.0))["r"] == pytest.approx(1.0 / np.sqrt(2.0), abs=5.0 * apart["sigma"])
