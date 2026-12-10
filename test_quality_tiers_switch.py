#!/usr/bin/env python3
"""The case of the quality tiers suite for a warp switched in a held note (#545).

Run: python3 -m unittest test_quality_tiers_switch
"""
import unittest

import numpy as np

from audio_ears.core.checks import MissingTake
from audio_ears.core.reading import judge
from audio_ears.suites import quality_tiers as qt

SR = 48000


def sine(seconds: float = qt.SWITCH_S) -> np.ndarray:
    t = np.arange(int(seconds * SR)) / SR
    return 0.5 * np.sin(2 * np.pi * qt.SWITCH_HZ * t)


def with_gap(x: np.ndarray, at: int, length: int) -> np.ndarray:
    y = x.copy()
    y[at:at + length] = 0.0
    return y


def crossfade_to_inverse(x: np.ndarray, at: int, length: int) -> np.ndarray:
    """A band-limited passage to the inverted wave: what a fold of 0.3 is close to."""
    w = np.clip((np.arange(len(x)) - at) / length, 0.0, 1.0)
    return x * (1.0 - 2.0 * w)


class StandInTakes:
    """The recordings of one path, as the judge of a check reads them."""

    path = "internal"

    def __init__(self, recordings: dict):
        self.recordings = recordings
        self.health_issues = []

    def mono(self, name):
        if name not in self.recordings:
            raise MissingTake(name)
        return self.recordings[name], SR

    def limit(self, internal, ur22):
        return internal


class WarpSwitch(unittest.TestCase):
    def test_a_held_sine_is_quiet_only_at_its_zero_crossings(self):
        self.assertLessEqual(qt.longest_quiet(sine()), 2)

    def test_the_old_gap_of_the_oversampler_is_found(self):
        # Oscillator 1 missing for 23 (High) or 34 samples (Ultra).
        for length in (16, 23, 34):
            self.assertGreaterEqual(qt.longest_quiet(with_gap(sine(), 20000, length)), length)

    def test_a_band_limited_passage_to_the_inverse_wave_is_no_gap(self):
        # The hardest passage a switch makes: to the wave turned upside down,
        # over as long as the filters of High (24) and Ultra (34) take, at
        # any phase of the sine. Within the limit of a 9.
        for length in (12, 24, 34):
            for at in (20000, 20007, 20013, 20020):
                self.assertLessEqual(qt.longest_quiet(crossfade_to_inverse(sine(), at, length)), qt.QUIET_NINE)

    def test_the_tier_with_the_gap_is_the_one_named(self):
        clean = {qt._switch_take(tier): sine() for tier in qt.TIERS}
        good = judge("5-WarpSwitch", "quality", qt.judge_switch(StandInTakes(clean)))
        self.assertTrue(good["passed"])
        self.assertEqual(good["objective_score"], 10.0)
        gapped = dict(clean)
        gapped[qt._switch_take("high")] = with_gap(sine(), 20000, 23)
        bad = judge("5-WarpSwitch", "quality", qt.judge_switch(StandInTakes(gapped)))
        self.assertFalse(bad["passed"])
        self.assertTrue(bad["detail"].startswith("high:"), bad["detail"])
        self.assertIn("align_oscillators", bad["where"])

    def test_no_recording_is_no_pass(self):
        with self.assertRaises(MissingTake):
            qt.judge_switch(StandInTakes({}))


if __name__ == "__main__":
    unittest.main()
