"""The measuring tools of the MSEG and sequencer suite against signals whose answer is known."""
import math

import numpy as np

from audio_ears.suites import mod_shapes as ms


def test_the_shape_is_mseg_zigs_curve():
    # A line is a line; a bend of 1 is (1 - e^-10t) / (1 - e^-10); an S is two halves; a hold steps at its end.
    line = [[0, 0, 0, 0, 0], [1, 1, 0, 0, 0]]
    assert abs(ms.value_at(line, 0.3) - 0.3) < 1e-12
    bent = [[0, 0, 0, 0, 0], [1, 1, 1.0, 0, 0]]
    assert abs(ms.value_at(bent, 0.1) - (1 - math.exp(-1)) / (1 - math.exp(-10))) < 1e-12
    s = [[0, 0, 0, 0, 0], [1, 1, 0.0, 0, 1]]
    assert abs(ms.value_at(s, 0.5) - 0.5) < 1e-12 and abs(ms.value_at(s, 0.25) - 0.25) < 1e-12
    hold = [[0, 0.2, 0, 0, 0], [1, 0.9, 0, 0, 2]]
    assert ms.value_at(hold, 0.99) == 0.2 and abs(ms.value_at(hold, 1.0) - 0.9) < 1e-12
    # Past the last point: its value.
    assert ms.value_at(ms.SHAPE, 1.0) == 0.0


def test_the_pitch_track_follows_a_glide_to_a_cent():
    sr = 48000
    t = np.arange(sr) / sr
    cents = 1200.0 * t                     # an octave in a second
    f = 440.0 * 2 ** (cents / 1200.0)
    x = np.sin(2 * np.pi * np.cumsum(f) / sr)
    track = ms.pitch_cents(x, sr, 440.0)
    inner = slice(int(0.05 * sr), int(0.95 * sr))
    assert np.max(np.abs(track[inner] - cents[inner][:len(track[inner])])) < 1.0


def test_onsets_are_found_on_their_sample_and_counted_once():
    sr = 48000
    x = np.zeros(sr)
    starts = [4800, 10800, 16800, 17400]   # the last two 12.5 ms apart
    for s in starts:
        n = np.arange(int(0.008 * sr))
        x[s:s + len(n)] += np.sin(2 * np.pi * 440 * n / sr) * np.exp(-n / (0.002 * sr))
    found = ms.onsets(x, sr)
    assert len(found) == len(starts)
    assert np.max(np.abs(found - np.array(starts))) <= int(0.0005 * sr)


def test_the_suite_is_in_the_table():
    from audio_ears.suites.table import SUITE_RUNNERS
    assert SUITE_RUNNERS["mod_shapes"] == ("suites.mod_shapes", "run_mod_shapes_suite")
