"""Partials read where they are, and the level of a tone from moment to moment."""
import numpy as np
import pytest

from audio_ears.analyzers.objective.tones import (
    deepest_dip_db, partial_amplitudes, thd_db, tone_envelope, tone_window,
)

SR = 48000
F0 = 987.77  # between two bins of a second


def _tone(seconds=1.0):
    t = np.arange(int(seconds * SR)) / SR
    return t, (0.5 * np.sin(2 * np.pi * F0 * t) + 0.01 * np.sin(2 * np.pi * 3 * F0 * t + 0.4)
               + 0.001 * np.sin(2 * np.pi * 5 * F0 * t + 1.1))


def test_each_partial_is_read_at_its_amplitude():
    _t, x = _tone()
    a = partial_amplitudes(x, SR, F0, top_hz=20000.0)
    assert len(a) == 20  # 20 * 987.77 Hz = 19.76 kHz
    assert a[0] == pytest.approx(0.5, rel=1e-6)
    assert a[2] == pytest.approx(0.01, rel=1e-5)
    assert a[4] == pytest.approx(0.001, rel=1e-4)
    # What is not there reads nothing: the fundamental's side lobes are far under the floor of a float.
    assert a[1] < 1e-9 and a[3] < 1e-9
    assert thd_db(a) == pytest.approx(10 * np.log10((0.01 ** 2 + 0.001 ** 2) / 0.25), abs=0.001)


def test_a_partial_read_a_cent_off_its_place_is_still_found():
    # The counter test: read at the wrong frequency by a cent, the 20th partial (19.8 kHz)
    # lies 11 Hz off and is lost; that is why the suite reads the tone's frequency first.
    t = np.arange(SR) / SR
    x = sum(0.01 * np.sin(2 * np.pi * k * F0 * t) for k in (1, 20))
    right = partial_amplitudes(x, SR, F0)
    wrong = partial_amplitudes(x, SR, F0 * 2 ** (1 / 1200))
    assert right[19] == pytest.approx(0.01, rel=1e-4)
    assert wrong[19] < 0.001


def test_thd_of_a_pure_tone_and_of_no_tone():
    assert thd_db(np.array([0.3])) == -300.0
    with pytest.raises(ValueError):
        thd_db(np.array([0.0, 0.1]))


def test_the_envelope_follows_a_dip_of_a_few_milliseconds():
    t = np.arange(int(0.2 * SR)) / SR
    dip = 1.0 - 0.5 * np.exp(-0.5 * ((t - 0.1) / 0.002) ** 2)  # half the level, 4 ms wide
    x = 0.8 * dip * np.sin(2 * np.pi * 4400.0 * t)
    envelope = tone_envelope(x, SR, 4400.0)
    edge = len(tone_window(4400.0, SR))
    depth, at = deepest_dip_db(envelope[edge:-edge])
    assert depth == pytest.approx(6.02, abs=0.15)
    assert (at + edge) / SR == pytest.approx(0.1, abs=0.0005)
    # A steady tone has no dip: the other half of the tone, at twice its frequency, is 62 dB down.
    steady = tone_envelope(0.8 * np.sin(2 * np.pi * 4400.0 * t), SR, 4400.0)
    assert deepest_dip_db(steady[edge:-edge])[0] < 0.01
    assert np.median(steady) == pytest.approx(0.8, abs=1e-3)


def test_a_level_that_rises_is_no_dip():
    t = np.arange(int(0.1 * SR)) / SR
    rising = np.minimum(1.0, 0.8 + 2.0 * t) * np.sin(2 * np.pi * 2093.0 * t)
    edge = len(tone_window(2093.0, SR))
    assert deepest_dip_db(tone_envelope(rising, SR, 2093.0)[edge:-edge])[0] < 0.01
