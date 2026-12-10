#!/usr/bin/env python3
"""Controls turned under a held sine: a glide passes, a jump is found.

Run: python3 -m unittest test_turned_without_step
"""
import unittest

import numpy as np

from audio_ears.analyzers.objective import bend_over_level, turned_without_step, step_score

SR = 48000
HZ = 659.0


def through_delay(delay_at, level_at=None, seconds=3.2):
    """A sine and its copy a varying time later (in samples), read between the samples."""
    n = np.arange(int(seconds * SR))
    dry = 0.2 * np.sin(2 * np.pi * HZ * n / SR)
    delay = delay_at(n / SR)
    wet = 0.2 * np.sin(2 * np.pi * HZ * (n - delay) / SR)
    level = level_at(n / SR) if level_at is not None else 1.0
    return dry + level * wet


def smooth(from_value, to_value, at_s, over_s):
    """From one value to the other, setting off and arriving at rest."""
    def value(t):
        x = np.clip((t - at_s) / over_s, 0.0, 1.0)
        return from_value + (to_value - from_value) * (3 * x * x - 2 * x * x * x)
    return value


class TurnedWithoutStep(unittest.TestCase):
    def test_a_sine_bends_by_the_square_of_its_frequency(self):
        n = np.arange(SR)
        self.assertAlmostEqual(bend_over_level(np.sin(2 * np.pi * HZ * n / SR)), (2 * np.pi * HZ / SR) ** 2, delta=2e-5)

    def test_a_gliding_time_passes_with_its_pitch_allowed(self):
        # 75 ms shorter within 0.15 s: the copy sounds up to 1.75 times as high for a moment.
        glide = through_delay(smooth(0.375 * SR, 0.300 * SR, 1.0, 0.15))
        allowed = turned_without_step(glide, SR, [1.0], pitch_factors=[1.75])
        self.assertLessEqual(allowed["worst"], 1.15)
        self.assertEqual(step_score(allowed["worst"]), 10)
        # Without the allowance it shows as what it is: more than a sine of this pitch bends.
        self.assertGreater(turned_without_step(glide, SR, [1.0])["worst"], 1.3)

    def test_a_jumping_time_is_found(self):
        jump = through_delay(lambda t: np.where(t < 1.0, 0.375 * SR, 0.300 * SR + 7.3))
        found = turned_without_step(jump, SR, [1.0], pitch_factors=[1.5])
        self.assertGreater(found["worst"], 10.0)
        self.assertEqual(step_score(found["worst"]), 0)

    def test_a_gliding_level_passes_and_a_jumping_one_is_found(self):
        still = lambda t: np.full_like(t, 0.375 * SR)
        glide = through_delay(still, smooth(0.4, 1.0, 1.0, 0.02))
        self.assertLessEqual(turned_without_step(glide, SR, [1.0])["worst"], 1.15)
        jump = through_delay(still, lambda t: np.where(t < 1.0 + 0.00037, 0.4, 1.0))
        self.assertGreater(turned_without_step(jump, SR, [1.0])["worst"], 10.0)

    def test_the_moment_may_be_off_by_a_few_hundredths(self):
        jump = through_delay(lambda t: np.where(t < 1.06, 0.375 * SR, 0.300 * SR + 7.3))
        self.assertGreater(turned_without_step(jump, SR, [1.0])["worst"], 10.0)
        early = through_delay(lambda t: np.where(t < 0.93, 0.375 * SR, 0.300 * SR + 7.3))
        self.assertGreater(turned_without_step(early, SR, [1.0])["worst"], 10.0)


def through_lowpass(cutoff_at, seconds=2.6, hz=1047.0):
    """A sine through a two-pole low-pass (state variable, trapezoidal) whose cutoff follows `cutoff_at` sample by sample."""
    n = int(seconds * SR)
    x = 0.3 * np.sin(2 * np.pi * hz * np.arange(n) / SR)
    cut = cutoff_at(np.arange(n) / SR)
    g = np.tan(np.pi * cut / SR)
    k = 2.0 - 2.0 * 0.3
    out = np.empty(n)
    s1 = s2 = 0.0
    for i in range(n):
        a1 = 1.0 / (1.0 + g[i] * (g[i] + k))
        v1 = a1 * (s1 + g[i] * (x[i] - s2))
        v2 = s2 + g[i] * v1
        s1 = 2.0 * v1 - s1
        s2 = 2.0 * v2 - s2
        out[i] = v2
    return out


def staircase(steps=40, low=200.0, high=10000.0, start_s=0.2, duration_s=2.0):
    def cutoff(t):
        index = np.clip(np.floor((t - start_s) / (duration_s / steps)), 0, steps)
        return low + (high - low) * index / steps
    return cutoff


def smoothed(cutoff_at, time_s=0.005):
    """What an engine does that glides to each new value in a few milliseconds."""
    def cutoff(t):
        raw = cutoff_at(t)
        alpha = 1.0 - np.exp(-1.0 / (time_s * SR))
        out = np.empty_like(raw)
        now = raw[0]
        for i, value in enumerate(raw):
            now += (value - now) * alpha
            out[i] = now
        return out
    return cutoff


class SweptWithoutStep(unittest.TestCase):
    def measured(self, cutoff_at):
        from audio_ears.analyzers.objective import swept_without_step
        return swept_without_step(through_lowpass(cutoff_at), SR)

    def test_the_middle_is_what_the_sine_does(self):
        swept = self.measured(smoothed(staircase()))
        self.assertAlmostEqual(swept["middle"], (2 * np.pi * 1047.0 / SR) ** 2, delta=2e-4)

    def test_a_filter_swept_without_steps_passes(self):
        swept = self.measured(lambda t: 200.0 + 9800.0 * np.clip((t - 0.2) / 2.0, 0.0, 1.0))
        self.assertLessEqual(swept["worst"], 1.05, swept)

    def test_a_filter_that_glides_to_each_step_passes(self):
        swept = self.measured(smoothed(staircase()))
        self.assertLessEqual(swept["worst"], 1.15, swept)
        self.assertEqual(step_score(swept["worst"]), 10)
        # Gliding in a millisecond is rougher and still no step.
        self.assertGreaterEqual(step_score(self.measured(smoothed(staircase(), 0.001))["worst"]), 9)

    def test_a_filter_that_jumps_to_each_step_is_found(self):
        swept = self.measured(staircase())
        self.assertGreater(swept["worst"], 2.5, swept)
        self.assertLess(step_score(swept["worst"]), 8)


if __name__ == "__main__":
    unittest.main()
