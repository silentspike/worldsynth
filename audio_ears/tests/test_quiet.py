"""Levels of what is next to nothing: known noise and known tones read as what they are."""
import numpy as np
import pytest

from audio_ears.core.quiet import HEARD_DBFS_A, a_weight, beside_tone_dbfs_a, level_dbfs_a

SR = 48000
T = np.arange(4 * SR) / SR


def _sine(hz, dbfs):
    return 10.0 ** (dbfs / 20.0) * np.sin(2 * np.pi * hz * T)


def test_the_a_curve_has_the_values_of_the_standard():
    # Its table holds at the exact thirds of an octave: 31.5 Hz is 10 to the power 1.5, 31.62.
    for exponent, db in ((1.5, -39.4), (2.0, -19.1), (3.0, 0.0), (3.4, 1.3), (4.0, -2.5)):
        hz = 10.0 ** exponent
        assert 20 * np.log10(a_weight(np.array([hz]))[0]) == pytest.approx(db, abs=0.1)


@pytest.mark.parametrize("dbfs", [0.0, -60.0, -130.0])
def test_a_sine_at_1_khz_reads_as_its_level(dbfs):
    assert level_dbfs_a(_sine(1000.0, dbfs), SR) == pytest.approx(dbfs, abs=0.05)


def test_noise_reads_as_the_a_curve_weighs_it():
    noise = np.random.default_rng(1).standard_normal(len(T)) * 10.0 ** (-100.0 / 20.0) / np.sqrt(2.0)
    f = np.linspace(0.0, SR / 2, 20001)
    expected = -100.0 + 10 * np.log10(np.mean(a_weight(f) ** 2))
    assert level_dbfs_a(noise, SR) == pytest.approx(expected, abs=0.2)


def test_digital_silence_is_under_the_bound():
    assert level_dbfs_a(np.zeros(SR), SR) < HEARD_DBFS_A


@pytest.mark.parametrize("hz", [997.0, 1000.37])
def test_a_clean_soft_tone_has_nothing_beside_it(hz):
    tone, rest = beside_tone_dbfs_a(_sine(hz, -60.0), SR, hz)
    assert tone == pytest.approx(-60.0, abs=0.05)
    assert rest < -145.0


def test_a_soft_tone_in_32_bit_floats_passes_and_in_16_bits_fails():
    tone = _sine(997.0, -60.0)
    assert beside_tone_dbfs_a(tone.astype(np.float32), SR, 997.0)[1] < HEARD_DBFS_A
    assert beside_tone_dbfs_a(np.round(tone * 32768.0) / 32768.0, SR, 997.0)[1] > HEARD_DBFS_A


def test_a_line_beside_the_tone_is_read_at_its_level():
    rest = beside_tone_dbfs_a(_sine(997.0, -60.0) + _sine(1500.0, -110.0), SR, 997.0)[1]
    assert rest == pytest.approx(-110.0 + 20 * np.log10(a_weight(np.array([1500.0]))[0]), abs=0.1)
