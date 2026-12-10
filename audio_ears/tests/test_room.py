"""The measures of a room's tail (the measurement under the reverb suite), on tails made to order."""
import math

import numpy as np
import pytest
from scipy.signal import istft, stft, welch

from audio_ears.analyzers.objective.room import (
    OCTAVES_HZ, band_level_db, channel_correlation, decay_time, jot_t60_hz, lines_over_envelope, response_from,
    model_band_t60, mono_loss_db, octave_band, welch_dof,
)

SR = 48000
LEAD_S = 0.2
# The lines of the hall at size 0.5 (reverb_fdn.zig TYPE_DELAYS times 1.375).
HALL_LINES = [1494, 1764, 2036, 2327, 2583, 2872, 3152, 3441]


def _decaying_noise(t60_s, seconds, seed, lead_s=LEAD_S, sigma=1.0):
    """White noise that falls 60 dB in t60_s, after lead_s of silence."""
    rng = np.random.default_rng(seed)
    n = int(seconds * SR)
    tail = sigma * rng.standard_normal(n) * 10.0 ** (-3.0 * np.arange(n) / SR / t60_s)
    return np.concatenate([np.zeros(int(lead_s * SR)), tail])


def _band_power(tails, centre):
    """The power of an octave band, summed over tails that decay alike: one decay of each, read together."""
    return sum(octave_band(tail, SR, centre) ** 2 for tail in tails)


def _decaying_by_frequency(t60_hz, seconds, seed):
    """White noise in which each frequency falls 60 dB in its own t60_hz(f), made frame by frame of a short-time spectrum."""
    rng = np.random.default_rng(seed)
    n = int(seconds * SR)
    freqs, times, spectrum = stft(rng.standard_normal(n), fs=SR, nperseg=1024, noverlap=768)
    t60 = np.asarray(t60_hz(np.maximum(freqs, 1.0)), dtype=np.float64)
    spectrum = spectrum * 10.0 ** (-3.0 * times[None, :] / t60[:, None])
    _, tail = istft(spectrum, fs=SR, nperseg=1024, noverlap=768)
    return np.concatenate([np.zeros(int(LEAD_S * SR)), tail[:n]])


def test_a_tail_that_decays_alike_reads_its_decay_time_in_every_octave():
    tails = [_decaying_noise(1.5, 2.2, seed) for seed in range(1, 7)]
    for centre in OCTAVES_HZ:
        got = decay_time(_band_power(tails, centre), SR, int(LEAD_S * SR))
        assert got["reason"] == "", centre
        # Six decays scatter by 2.4 % at 125 Hz (ISO 3382-2), by 1.2 % at 500 Hz.
        assert got["t60_s"] == pytest.approx(1.5, rel=0.10 if centre < 500 else 0.05), centre
        if centre >= 1000:
            # One exponential: straight (below, T20 scatters too much to tell).
            assert abs(got["curvature_pct"]) < 10.0, centre


def test_a_tail_of_half_the_time_reads_half_and_not_what_was_set():
    tails = [_decaying_noise(0.75, 1.2, seed) for seed in range(11, 17)]
    got = decay_time(_band_power(tails, 1000.0), SR, int(LEAD_S * SR))
    assert got["t60_s"] == pytest.approx(0.75, rel=0.05)
    # Against 1.5 s set, -50 %: far outside the 10 % of a 9.
    assert got["t60_s"] / 1.5 - 1.0 < -0.4


def test_a_floor_under_the_tail_is_taken_off_and_left_on_it_reads_a_longer_decay():
    rng = np.random.default_rng(40)
    # A floor of white noise 50 dB under the start of the tail, before and under it.
    tails = []
    for seed in range(41, 47):
        tail = _decaying_noise(1.5, 3.0, seed)
        tails.append(tail + 10.0 ** (-50.0 / 20.0) * rng.standard_normal(len(tail)))
    power = _band_power(tails, 1000.0)
    floor = float(np.mean(power[int(0.05 * SR):int(0.18 * SR)]))
    got = decay_time(power, SR, int(LEAD_S * SR), floor_power=floor)
    assert got["reason"] == ""
    assert got["range_db"] == pytest.approx(50.0, abs=3.0)
    assert got["t60_s"] == pytest.approx(1.5, rel=0.08)
    # The floor left on: the curve flattens, the decay reads longer or not at all.
    left_on = decay_time(power, SR, int(LEAD_S * SR))
    assert not left_on["t60_s"] <= 1.5 * 1.1


def test_a_band_too_close_to_its_floor_has_no_decay_time():
    rng = np.random.default_rng(50)
    tails = []
    for seed in range(51, 57):
        tail = _decaying_noise(1.5, 2.0, seed)
        tails.append(tail + 10.0 ** (-30.0 / 20.0) * rng.standard_normal(len(tail)))
    power = _band_power(tails, 1000.0)
    floor = float(np.mean(power[int(0.05 * SR):int(0.18 * SR)]))
    got = decay_time(power, SR, int(LEAD_S * SR), floor_power=floor)
    assert math.isnan(got["t60_s"])
    assert got["range_db"] == pytest.approx(30.0, abs=3.0)
    assert "above its floor" in got["reason"]


def test_a_take_that_ends_before_the_decay_has_no_decay_time():
    tails = [_decaying_noise(1.5, 0.4, seed) for seed in range(61, 67)]
    got = decay_time(_band_power(tails, 1000.0), SR, int(LEAD_S * SR))
    assert math.isnan(got["t60_s"])
    assert "does not reach" in got["reason"]


def test_two_decays_in_one_take_are_read_together():
    first = _decaying_noise(0.6, 1.4, 70)
    take = np.concatenate([first, _decaying_noise(0.6, 1.4, 71)])
    starts = [int(LEAD_S * SR), len(first) + int(LEAD_S * SR)]
    got = decay_time(octave_band(take, SR, 4000.0) ** 2, SR, starts)
    assert got["reason"] == ""
    assert got["t60_s"] == pytest.approx(0.6, rel=0.05)


def test_the_law_of_jot_at_dc_at_nyquist_and_without_damping():
    # DC decays in T, Nyquist in hf_ratio T, in every line alike.
    at = jot_t60_hz([0.0, SR / 2.0], HALL_LINES, 2.0, 0.1, 2000.0, SR)
    assert at[0] == pytest.approx(2.0, rel=1e-9)
    assert at[1] == pytest.approx(0.2, rel=1e-6)
    # Without damping every frequency rings as long as the lows.
    flat = jot_t60_hz(np.geomspace(20.0, 20000.0, 50), HALL_LINES, 3.14, 1.0, 2000.0, SR)
    assert np.allclose(flat, 3.14, rtol=1e-9)
    # A line that would keep more than the cap a pass keeps the cap.
    capped = jot_t60_hz([100.0], [10], 100.0, 1.0, 2000.0, SR, gain_cap=0.9995)
    assert capped[0] == pytest.approx(60.0 * 10 / (-20.0 * math.log10(0.9995) * SR), rel=1e-9)


def test_the_damping_leaves_the_lows_at_their_decay_and_is_half_way_in_rate_at_no_one_place():
    # Two octaves under the knee of the shelves the decay is what was set,
    # at a damping of 0.9 too (the shelf of first order took a fifth there).
    lows = jot_t60_hz([125.0, 250.0, 500.0], HALL_LINES, 3.14, 0.05 ** 0.9, 2000.0, SR)
    assert np.all(lows > 0.97 * 3.14) and np.all(lows <= 3.14)
    # The decay falls all the way: no frequency rings longer than a lower one.
    falling = jot_t60_hz(np.geomspace(100.0, 20000.0, 200), HALL_LINES, 3.14, 0.05 ** 0.9, 2000.0, SR)
    assert np.all(np.diff(falling) <= 1e-12)
    assert falling[-1] == pytest.approx(0.05 ** 0.9 * 3.14, rel=0.02)


def _click(seed=7):
    n = 100
    at = np.arange(n)
    shape = np.minimum(at / 48.0, 1.0) * np.exp(-5.0 * np.maximum(at - 48, 0) / 48.0)
    return 0.3 * np.random.default_rng(seed).standard_normal(n) * shape


def test_the_answer_of_a_system_is_found_from_a_click_and_what_the_system_made_of_it():
    click = _click()
    answer = _decaying_noise(1.0, 1.0, 97, lead_s=0.0)
    answer[:113] = 0.0
    wet = np.convolve(click, answer)[:len(answer)]
    got = response_from(click, wet, SR)
    assert len(got) == len(wet)
    # The answer itself, where the click has something to divide by (nearly everywhere).
    assert np.corrcoef(got[113:24000], answer[113:24000])[0, 1] > 0.98
    # And nothing before it begins.
    assert np.max(np.abs(got[:100])) < 0.1 * np.max(np.abs(answer))
    # Not from another click: what comes of that is no answer, and lies before the answer as well.
    other = response_from(_click(8), wet, SR)
    assert abs(np.corrcoef(other[113:24000], answer[113:24000])[0, 1]) < 0.3
    with pytest.raises(ValueError, match="silence"):
        response_from(np.zeros(100), wet, SR)


def test_the_model_of_a_band_reads_a_decay_that_is_the_same_everywhere_as_it_is():
    for centre in OCTAVES_HZ:
        assert model_band_t60(lambda f: np.full_like(f, 1.3), centre, SR) == pytest.approx(1.3, rel=1e-6), centre


def test_the_model_reads_a_band_as_the_measurement_does_where_the_decay_changes_across_it():
    def law(f):
        return jot_t60_hz(f, HALL_LINES, 1.18, 0.05 ** 0.9, 2000.0, SR)

    tails = [_decaying_by_frequency(law, 1.6, seed) for seed in range(80, 86)]
    for centre in (1000.0, 8000.0):
        got = decay_time(_band_power(tails, centre), SR, int(LEAD_S * SR))
        assert got["reason"] == "", centre
        t30 = model_band_t60(law, centre, SR, tilt_db_per_octave=0.0)
        t20 = model_band_t60(law, centre, SR, tilt_db_per_octave=0.0, span_db=20.0)
        assert got["t60_s"] == pytest.approx(t30, rel=0.06), centre
        # And as curved: a band whose decay time changes across it is not straight, by the law itself.
        assert got["curvature_pct"] == pytest.approx(100.0 * (t30 / t20 - 1.0), abs=5.0), centre


def test_the_degrees_of_freedom_of_a_welch_average():
    assert welch_dof(4096, 4096, 10) == pytest.approx(20.0)
    assert welch_dof(4096, 2048, 1) == pytest.approx(2.0)
    # Hann at half overlap: a window overlaps its neighbour by a sixth of its energy.
    segments = 34
    wanted = 2.0 * segments / (1.0 + 2.0 * (1.0 - 1.0 / segments) / 36.0)
    assert welch_dof(4096, 2048, segments) == pytest.approx(wanted, rel=1e-3)
    # And what a noise does: the scatter of its bins.
    noise = np.random.default_rng(90).standard_normal(4096 + (segments - 1) * 2048)
    _, psd = welch(noise, fs=SR, window="hann", nperseg=4096, noverlap=2048, detrend=False)
    share = psd[50:1900] / np.mean(psd[50:1900])
    assert np.var(share) == pytest.approx(2.0 / wanted, rel=0.15)


def test_a_colourless_tail_has_no_line_above_what_chance_allows():
    for seed in (91, 92, 93):
        lines = lines_over_envelope(_decaying_noise(3.0, 1.5, seed, lead_s=0.0), SR)
        assert lines["segments"] == 34
        assert 2.0 < lines["chance_db"] < 5.0
        # Passed by chance in one tail of a hundred; a decibel more in practically none.
        assert lines["strongest_db"] < lines["chance_db"] + 1.0, (seed, lines["strongest_db"], lines["at_hz"])


def test_a_mode_that_rings_out_of_the_tail_is_found_where_it_is():
    tail = _decaying_noise(3.0, 1.5, 91, lead_s=0.0)
    t = np.arange(len(tail)) / SR
    # A mode a quarter of the noise's amplitude: some 16 dB over its neighbours in a bin of 17.6 Hz.
    mode = 0.25 * np.sin(2.0 * np.pi * 2000.0 * t) * 10.0 ** (-3.0 * t / 3.0)
    lines = lines_over_envelope(tail + mode, SR)
    assert lines["strongest_db"] > lines["chance_db"] + 6.0
    assert lines["at_hz"] == pytest.approx(2000.0, abs=12.0)


def test_sides_apart_one_behind_the_other_and_opposed():
    rng = np.random.default_rng(95)
    a, b = rng.standard_normal(SR), rng.standard_normal(SR)
    apart = channel_correlation(a, b, SR)
    assert abs(apart["at_zero"]) < 0.02 and apart["iacc"] < 0.03
    assert abs(mono_loss_db(a, b)) < 0.1
    # The same sound half a millisecond later on the right: alike, though not at zero.
    behind = channel_correlation(a, np.concatenate([np.zeros(24), a[:-24]]), SR)
    assert abs(behind["at_zero"]) < 0.02
    assert behind["iacc"] > 0.99 and behind["lag_ms"] == pytest.approx(0.5)
    # Opposed: the mono sum is gone.
    opposed = channel_correlation(a, -a, SR)
    assert opposed["at_zero"] == pytest.approx(-1.0) and opposed["iacc"] == pytest.approx(1.0)
    assert mono_loss_db(a, -a) == 300.0
    assert mono_loss_db(a, -0.5 * a) == pytest.approx(10.0 * math.log10(1.25 / 0.25))


def test_the_level_of_a_band_is_a_level_and_not_a_density():
    noise = 10.0 ** (-65.0 / 20.0) * np.random.default_rng(96).standard_normal(SR)
    # White noise of -65 dB RMS: the band from 20 Hz to 20 kHz holds 19980 of its 24000 Hz.
    assert band_level_db(noise, SR) == pytest.approx(-65.0 + 10.0 * math.log10(19980.0 / 24000.0), abs=0.15)
    # The measure the suite had read the median of a density: 43 dB lower (audit B2).
    _, psd = welch(noise, fs=SR, nperseg=8192)
    assert band_level_db(noise, SR) - 10.0 * math.log10(float(np.median(psd))) > 40.0
    t = np.arange(SR) / SR
    assert band_level_db(0.5 * np.sin(2.0 * np.pi * 1000.0 * t), SR) == pytest.approx(20.0 * math.log10(0.5 / math.sqrt(2.0)), abs=1e-6)
    assert band_level_db(0.5 * np.sin(2.0 * np.pi * 21000.0 * t), SR) < -200.0
    assert band_level_db(np.zeros(SR), SR) == -300.0
