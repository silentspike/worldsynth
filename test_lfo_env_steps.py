"""The judgement of 5-StepLFO (#527) on signals of known brightness."""
import unittest

import numpy as np

from audio_ears.suites import lfo_env as le

SR = 48_000


def filtered_saw(cutoff_of_t, seconds: float = 5.0, f0: float = 110.0) -> np.ndarray:
    """A saw of `f0` whose harmonics are weighed by a 4-pole low pass at
    the cutoff of the moment (a stand-in for the engine's filter)."""
    t = np.arange(int(seconds * SR)) / SR
    cutoff = cutoff_of_t(t)
    out = np.zeros_like(t)
    for k in range(1, 80):
        gain = (1.0 / k) / np.sqrt(1.0 + (k * f0 / cutoff) ** 8)
        out += gain * np.sin(2 * np.pi * k * f0 * t)
    return out / np.abs(out).max()


def stepped(levels, rate_hz: float, phase_s: float = 0.0):
    count = len(levels)
    step_s = 1.0 / (rate_hz * count)

    def cutoff(t):
        index = np.floor(((t + phase_s) % (count * step_s)) / step_s).astype(int) % count
        lfo = 2.0 * np.asarray(levels)[index] - 1.0
        return 800.0 * 2.0 ** (0.65 * lfo)
    return cutoff


class StepLfo(unittest.TestCase):
    def test_steps_in_their_order_pass(self):
        for phase in (0.0, 0.11, 0.9):
            result = le.judge_steps(filtered_saw(stepped(le.STEP_LEVELS, le.STEP_RATE_HZ, phase)), SR)
            self.assertTrue(result["passed"], result["detail"])

    def test_a_smooth_lfo_of_the_same_rate_fails(self):
        def sine(t):
            return 800.0 * 2.0 ** (0.65 * np.sin(2 * np.pi * le.STEP_RATE_HZ * t))
        result = le.judge_steps(filtered_saw(sine), SR)
        self.assertFalse(result["passed"], result["detail"])

    def test_the_steps_in_another_order_fail(self):
        shuffled = (0.0, 0.15, 0.3, 0.45, 0.6, 0.7, 0.85, 1.0)  # rising: what a saw LFO in steps would do
        result = le.judge_steps(filtered_saw(stepped(shuffled, le.STEP_RATE_HZ)), SR)
        self.assertFalse(result["passed"], result["detail"])

    def test_eight_steps_heard_as_four_fail(self):
        # The engine ran through 8 whatever the count: here the count is 4.
        result = le.judge_steps(filtered_saw(stepped(le.STEP_LEVELS[:4], le.STEP_RATE_HZ * 2)), SR)
        self.assertFalse(result["passed"], result["detail"])

    def test_no_movement_fails(self):
        result = le.judge_steps(filtered_saw(lambda t: np.full_like(t, 800.0)), SR)
        self.assertFalse(result["passed"], result["detail"])

    def test_silence_fails(self):
        self.assertFalse(le.judge_steps(np.zeros(SR * 5), SR)["passed"])


if __name__ == "__main__":
    unittest.main()
