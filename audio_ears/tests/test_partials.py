"""Partials read where they lie, and two oscillators compared left against right (quality_tiers, colored_noise)."""
import numpy as np
import pytest

from audio_ears.analyzers.objective.partials import harmonic_levels_db, left_right_change, line_phasors

SR = 48000
C4 = 261.6256
T = np.arange(int(3.0 * SR)) / SR


def _saw(f0=C4, delay_samples=0.0, phase=0.0, top_hz=18000.0, gains=None):
    """A saw of its partials up to `top_hz`, `delay_samples` late, its start at `phase` of a period."""
    out = np.zeros(len(T))
    k = 1
    while k * f0 <= top_hz:
        gain = 1.0 if gains is None else gains(k * f0)
        out += gain * np.sin(2 * np.pi * k * (f0 * (T - delay_samples / SR) + phase)) / k
        k += 1
    return 0.2 * out


def test_the_level_and_phase_of_a_line_between_two_bins_are_read():
    x = 0.3 * np.cos(2 * np.pi * 1234.567 * T + 0.7) + 0.01 * np.cos(2 * np.pi * 5555.5 * T - 2.0)
    found = line_phasors(x, SR, [1234.567, 5555.5])
    assert np.abs(found) == pytest.approx([0.3, 0.01], rel=1e-5)
    assert np.angle(found) == pytest.approx([0.7, -2.0], abs=1e-5)


def test_the_partials_of_a_saw_are_its_levels_and_a_line_beside_one_leaves_it_alone():
    levels = harmonic_levels_db(_saw(), SR, C4, 10000.0)
    assert len(levels) == 38
    expected = 20 * np.log10(0.2 / np.arange(1, 39))
    assert np.max(np.abs(levels - expected)) < 1e-3
    beside = _saw() + 0.02 * np.sin(2 * np.pi * (5 * C4 + 20.0) * T)  # 20 Hz off the 5th, 6 dB under it
    assert harmonic_levels_db(beside, SR, C4, 10000.0)[4] == pytest.approx(expected[4], abs=1e-3)


def test_a_partial_that_is_missing_reads_missing():
    no_third = _saw(gains=lambda f: 0.0 if abs(f - 3 * C4) < 1.0 else 1.0)
    assert harmonic_levels_db(no_third, SR, C4, 2000.0)[2] < -140.0


def test_a_fraction_of_a_sample_between_left_and_right_is_measured_whatever_their_start():
    # Oscillator 2 starts 0.37 of a period after oscillator 1 in both takes;
    # in the second it comes 0.3 samples later besides.
    reference = (_saw(), _saw(phase=0.37))
    other = (_saw(), _saw(phase=0.37, delay_samples=0.3))
    found = left_right_change(reference, other, SR, C4)
    assert found["delay_samples"] == pytest.approx(0.3, abs=0.002)
    assert abs(found["level_db"]) < 1e-3
    assert found["reference_level_db"] == pytest.approx(0.0, abs=1e-3)
    same = left_right_change(reference, reference, SR, C4)
    assert abs(same["delay_samples"]) < 1e-6


def test_the_old_gap_of_the_oversampler_is_measured_whole():
    # Oscillator 1 (left) 23 samples late at High, as before #545.
    reference = (_saw(), _saw(phase=0.37))
    other = (_saw(delay_samples=23.0), _saw(phase=0.37))
    assert left_right_change(reference, other, SR, C4)["delay_samples"] == pytest.approx(-23.0, abs=0.01)


def test_a_filter_on_one_side_shows_as_a_change_of_level_where_it_acts():
    reference = (_saw(), _saw(phase=0.37))
    duller = (_saw(), _saw(phase=0.37, gains=lambda f: 10 ** (-0.5 / 20) if f > 5000.0 else 1.0))
    found = left_right_change(reference, duller, SR, C4)
    assert found["level_db"] == pytest.approx(-0.5, abs=1e-3)
    assert found["at_partial"] * C4 > 5000.0
    assert abs(found["delay_samples"]) < 0.01
