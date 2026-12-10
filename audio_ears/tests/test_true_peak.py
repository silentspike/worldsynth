"""The true peak of BS.1770-4: between the samples as well, and nothing made up at the ends."""
import numpy as np
import pytest

from audio_ears.analyzers.objective.peaks import (
    BS1770_PHASES, oversampled, true_peak, true_peak_dbtp, wave_peak, wave_peak_db, wave_points,
)

SR = 48000


def test_a_low_sine_reads_its_amplitude():
    n = np.arange(SR)
    sine = 0.5 * np.sin(2 * np.pi * 997.0 * n / SR + 0.3)
    # The Annex's filter is +0.014 dB at low frequencies on two of its phases.
    assert true_peak_dbtp(sine) == pytest.approx(20 * np.log10(0.5), abs=0.03)


def test_a_sine_at_a_quarter_of_the_rate_peaks_between_its_samples():
    # Every sample at 0.707, the wave between them at 1.0: a meter of samples reads 3 dB too little.
    n = np.arange(SR)
    sine = np.sin(np.pi * n / 2 + np.pi / 4)
    sample_db = 20 * np.log10(np.abs(sine).max())
    assert sample_db == pytest.approx(-3.01, abs=0.01)
    # The nearest phase lies an eighth of a sample off the peak (-0.17 dB), the filter is +0.22 dB there.
    assert true_peak_dbtp(sine) == pytest.approx(0.0, abs=0.3)
    assert true_peak_dbtp(sine) - sample_db > 2.5


def test_a_constant_reads_its_level_and_the_ends_are_not_steps():
    # From silence to 0.8 at the first sample the filter would ring 0.6 dB over; only where it lies on the signal counts.
    level = np.full(1000, 0.8)
    gain = float(BS1770_PHASES[0].sum())
    assert gain == pytest.approx(1.0015869, abs=1e-6)
    assert true_peak(level) == pytest.approx(0.8 * gain, abs=1e-9)


def test_the_four_phases_come_in_the_order_of_their_times():
    up = oversampled(np.sin(2 * np.pi * 1000.0 * np.arange(4800) / SR))
    assert len(up) == 4 * (4800 - 11)
    # A quarter of a sample apart a sine of 1 kHz moves by at most 0.033 (and the
    # phases' gains differ by up to 0.029 at its peak); a whole sample apart, as
    # one phase after the other would put them, by 0.13.
    steps = np.diff(up[100:400])
    assert np.abs(steps).max() < 0.065


def test_too_short_a_signal_is_refused():
    with pytest.raises(ValueError, match="12 samples"):
        true_peak(np.ones(5))


def test_the_wave_of_a_sine_peaks_at_its_amplitude_at_any_pitch():
    # 8 and 16 kHz are locked to the rate (a sixth and a third of it): the
    # same points of the wave again and again, none of them on its crest.
    n = np.arange(SR // 2)
    for hz in (220.0, 997.0, 4186.0, 8000.0, 12543.85, 16000.0, 19000.0, 21000.0):
        sine = 0.985 * np.sin(2 * np.pi * hz * n / SR + 0.7)
        assert wave_peak_db(sine) == pytest.approx(20 * np.log10(0.985), abs=0.003), hz


def test_the_crest_between_two_points_is_found():
    # A sixth of the rate, 48 points a period: without the parabola the
    # highest point is up to 0.019 dB under the crest.
    n = np.arange(2000)
    for phase in np.linspace(0.0, np.pi / 24, 7):
        sine = np.sin(2 * np.pi * 8000.0 * n / SR + phase)
        assert 20 * np.log10(wave_peak(sine)) == pytest.approx(0.0, abs=0.001), phase


def test_the_meter_of_the_standard_reads_a_high_sine_two_tenths_of_a_db_over():
    # Why the output stage is not judged with it: at 12544 Hz two of the
    # Annex's phases are +0.21 dB, and a wave at the limit reads over full scale.
    n = np.arange(SR // 2)
    sine = 0.985 * np.sin(2 * np.pi * 12543.85 * n / SR + 0.7)
    assert true_peak_dbtp(sine) - 20 * np.log10(0.985) == pytest.approx(0.21, abs=0.02)
    assert true_peak_dbtp(sine) > 0.0 > wave_peak_db(sine)


def test_the_wave_of_a_sine_at_a_quarter_of_the_rate_peaks_3_db_over_its_samples():
    n = np.arange(4000)
    sine = np.sin(np.pi * n / 2 + np.pi / 4)
    assert np.abs(sine).max() == pytest.approx(0.70711, abs=1e-5)
    assert wave_peak(sine) == pytest.approx(1.0, abs=1e-4)


def test_the_points_of_the_wave_lie_on_the_sine_they_are_taken_from():
    hz, parts, reach = 15000.0, 8, 64
    n = np.arange(2000)
    points = wave_points(np.sin(2 * np.pi * hz * n / SR))
    assert points.shape == (2000 - 2 * reach + 1, parts)
    times = (reach - 1 + np.arange(points.shape[0])[:, None] + np.arange(parts)[None, :] / parts) / SR
    assert np.abs(points - np.sin(2 * np.pi * hz * times)).max() < 1e-4


def test_a_standing_level_is_read_as_it_is_and_too_short_a_signal_is_refused():
    assert wave_peak(np.full(1000, 0.8)) == pytest.approx(0.8, abs=1e-12)
    with pytest.raises(ValueError, match="128 samples"):
        wave_peak(np.ones(100))
