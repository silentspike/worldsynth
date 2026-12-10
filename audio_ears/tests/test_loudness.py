"""Loudness after BS.1770, for the levels of the quality tiers and of the stereo noise."""
import numpy as np
import pytest

from audio_ears.analyzers.objective.loudness import k_filter, loudness_lufs

SR = 48000
T = np.arange(int(2.0 * SR)) / SR


def test_the_k_filter_is_the_one_the_standard_tabulates_at_48_khz():
    (shelf_b, shelf_a), (high_b, high_a) = k_filter(48000)
    # ITU-R BS.1770-4, tables 1 and 2.
    assert shelf_b == pytest.approx([1.53512485958697, -2.69169618940638, 1.19839281085285], abs=1e-5)
    assert shelf_a == pytest.approx([1.0, -1.69065929318241, 0.73248077421585], abs=1e-5)
    assert high_b == pytest.approx([1.0, -2.0, 1.0])
    assert high_a == pytest.approx([1.0, -1.99004745483398, 0.99007225036621], abs=1e-5)


def test_a_full_scale_sine_of_997_hz_on_one_channel_reads_minus_3_01():
    sine = np.sin(2 * np.pi * 997.0 * T)
    assert loudness_lufs([sine], SR) == pytest.approx(-3.01, abs=0.02)
    assert loudness_lufs([sine, np.zeros(len(T))], SR) == pytest.approx(-3.01, abs=0.02)


def test_the_channels_add_their_power():
    sine = 0.25 * np.sin(2 * np.pi * 997.0 * T)
    assert loudness_lufs([sine, sine], SR) - loudness_lufs([sine], SR) == pytest.approx(10 * np.log10(2), abs=1e-6)


def test_a_bass_is_quieter_than_a_treble_of_the_same_power():
    # What a plain RMS, called LUFS in the suite before, could not tell apart.
    low = np.sin(2 * np.pi * 40.0 * T)
    mid = np.sin(2 * np.pi * 997.0 * T)
    assert np.sqrt(np.mean(low ** 2)) == pytest.approx(np.sqrt(np.mean(mid ** 2)), rel=1e-3)
    assert loudness_lufs([low], SR) < loudness_lufs([mid], SR) - 4.0
