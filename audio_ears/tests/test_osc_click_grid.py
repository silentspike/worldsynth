"""The oscillator click summary tells a wave's own edges from clicks (#545)."""
from unittest import mock

import numpy as np

from audio_ears.suites import osc_analyzers

SR = 48_000
FREQ = 261.6256  # C4
PERIOD = SR / FREQ


def _spikes(samples):
    return {"clicks": [{"type": "delta_spike", "sample": int(s), "time_s": s / SR} for s in samples]}


def _summary(samples):
    with mock.patch("audio_ears.analyzers.objective.detect_clicks", return_value=_spikes(samples)):
        return osc_analyzers._filtered_click_summary(
            np.zeros(SR), SR, ignore_onset_only=True, allow_periodic_spikes=True, expected_freq=FREQ)


def test_edges_on_the_period_grid_with_gaps_are_no_clicks():
    # Edges of a folded saw seen now and then: on the grid, gaps up to 17 periods.
    periods = [0, 2, 17, 30, 43, 51, 64, 75, 83, 96, 109, 124]
    s = _summary([round(37_000 + k * PERIOD) for k in periods])
    assert s["click_count"] == 0, s
    assert s["periodic_count"] == len(periods), s


def test_a_click_between_the_edges_is_one_click():
    periods = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9]
    samples = [round(37_000 + k * PERIOD) for k in periods]
    samples.insert(5, samples[4] + round(PERIOD * 0.37))  # a step at another phase
    s = _summary(samples)
    assert s["click_count"] == 1, s


def test_the_two_edges_of_a_square_are_no_clicks():
    rising = [round(37_000 + k * PERIOD) for k in range(12)]
    falling = [round(37_000 + (k + 0.5) * PERIOD) for k in range(12)]
    s = _summary(sorted(rising + falling))
    assert s["click_count"] == 0, s


def test_a_click_among_the_edges_of_a_square_is_one_click():
    rising = [round(37_000 + k * PERIOD) for k in range(12)]
    falling = [round(37_000 + (k + 0.5) * PERIOD) for k in range(12)]
    s = _summary(sorted(rising + falling + [round(37_000 + 4.21 * PERIOD)]))
    assert s["click_count"] == 1, s
