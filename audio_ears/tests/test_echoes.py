"""Finding the repeats of a burst (the measurement under the delay suite)."""
import numpy as np
import pytest

from audio_ears.analyzers.objective.echoes import (
    burst_start, find_repeats, level_db, one_pole_lowpass_db, round_gain_db,
)

SR = 48000


def _burst(seconds=0.03, f0=261.63):
    t = np.arange(int(seconds * SR)) / SR
    saw = 2.0 * ((t * f0) % 1.0) - 1.0
    envelope = np.minimum(1.0, np.minimum(t / 0.001, (seconds - t) / 0.005))
    return 0.2 * saw * envelope


def _delayed(signal, samples):
    """`signal` delayed by a whole or fractional number of samples (in the frequency domain)."""
    n = len(signal)
    spectrum = np.fft.rfft(signal)
    return np.fft.irfft(spectrum * np.exp(-2j * np.pi * np.fft.rfftfreq(n) * samples), n)


def _recording(delay_samples, feedback, repeats=6, seconds=2.5, start=0.4):
    out = np.zeros(int(seconds * SR))
    burst = _burst()
    padded = np.zeros(len(out))
    padded[int(start * SR):int(start * SR) + len(burst)] = burst
    out += padded
    for n in range(1, repeats + 1):
        out += feedback ** (n - 1) * _delayed(padded, n * delay_samples)
    return out


def test_a_repeat_a_whole_number_of_samples_later_is_found_there_at_its_level():
    recording = _recording(9600, 0.4)
    repeats = find_repeats(recording, SR, 0.2, 5)
    assert [r["n"] for r in repeats] == [1, 2, 3, 4, 5]
    assert repeats[0]["delay_samples"] == pytest.approx(9600, abs=0.01)
    assert repeats[0]["gain_db"] == pytest.approx(0.0, abs=0.005)
    assert repeats[2]["gain_db"] == pytest.approx(2 * 20 * np.log10(0.4), abs=0.01)
    assert round_gain_db(repeats, 1, 5) == pytest.approx(20 * np.log10(0.4), abs=0.005)
    assert min(r["fit"] for r in repeats) > 0.999


def test_a_repeat_between_samples_is_found_to_a_tenth_of_a_sample():
    wanted = 60.0 / 137.0 * 0.75 * SR  # a dotted eighth at 137 BPM: 15766.42 samples
    repeats = find_repeats(_recording(wanted, 0.0, repeats=1), SR, wanted / SR, 1)
    assert repeats[0]["delay_samples"] == pytest.approx(wanted, abs=0.1)


def test_a_delay_that_is_off_is_measured_as_off():
    # 44.1 kHz taken for 48: 375 ms come out as 16537.5 samples, 30 ms early.
    repeats = find_repeats(_recording(16537.5, 0.0, repeats=1), SR, 0.375, 1, search_s=0.05)
    assert repeats[0]["delay_samples"] == pytest.approx(16537.5, abs=0.1)
    assert repeats[0]["delay_samples"] - 18000 < -1400


def test_repeats_that_grow_have_a_round_gain_above_zero():
    repeats = find_repeats(_recording(9600, 1.2, repeats=5), SR, 0.2, 5)
    assert round_gain_db(repeats, 1, 5) == pytest.approx(20 * np.log10(1.2), abs=0.01)


def test_the_repeats_of_a_ping_pong_are_looked_for_where_they_are():
    left = _recording(9600 * 2, 0.36, repeats=2)          # the burst, then left again at 2T and 4T
    burst = left[burst_start(left, SR):burst_start(left, SR) + int(0.06 * SR)]
    right = 0.6 * _delayed(np.concatenate([left[:int(0.5 * SR)], np.zeros(len(left) - int(0.5 * SR))]), 9600)
    found = find_repeats(right, SR, 0.2, 1, template=burst, onset=burst_start(left, SR), expected_s=[0.2])
    assert found[0]["delay_samples"] == pytest.approx(9600, abs=0.01)
    assert found[0]["gain_db"] == pytest.approx(20 * np.log10(0.6), abs=0.01)


def test_silence_is_no_burst():
    with pytest.raises(ValueError, match="silent"):
        find_repeats(np.zeros(SR), SR, 0.2, 2)


def test_levels_and_the_one_pole_formula():
    assert level_db(np.zeros(100)) == -300.0
    assert level_db(np.full(1000, 0.5)) == pytest.approx(-6.0206, abs=1e-3)
    # At the corner a one-pole made with a = 1 - exp(-2 pi fc / sr) is near -3 dB (a little off, the warp).
    assert one_pole_lowpass_db(2000, 2000, SR) == pytest.approx(-3.0, abs=0.35)
    assert one_pole_lowpass_db(20, 2000, SR) == pytest.approx(0.0, abs=0.01)
