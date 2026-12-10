#!/usr/bin/env python3
"""The measures of the recorder suite, on tones made for them.

Run: python3 -m unittest test_recorder_suite
"""
import unittest

import numpy as np

from audio_ears.suites import recorder as R

SR = 48000
HZ = 440.0 * 2.0 ** ((R.NOTE - 69) / 12.0)


def tone(level: np.ndarray) -> np.ndarray:
    return 0.3 * level * np.sin(2 * np.pi * HZ * np.arange(len(level)) / SR)


def times(name: str) -> np.ndarray:
    return np.arange(int(R.TESTS[name]["record_s"] * SR)) / SR


def looped(t: np.ndarray, start: float, period: float, seam_s: float) -> np.ndarray:
    """The level of a ramp gesture in a loop from `start`: down along the ramp, back within `seam_s`."""
    phase = np.where(t >= start, ((t - start) / period) % 1.0, 0.0)
    macro = phase.copy()
    if seam_s > 0.0:
        seam = seam_s / period
        into = np.clip((phase - (1.0 - seam)) / seam, 0.0, 1.0)
        macro = np.clip(phase - (0.5 - 0.5 * np.cos(np.pi * into)), 0.0, 1.0)
    return R.level_for(macro)


class Once(unittest.TestCase):
    def level(self, start_off=0.0, floor=None, scale=1.0):
        spec = R.TESTS["Once"]
        t = times("Once")
        phase = (t - spec["move_at_s"] - start_off) / spec["length_s"]
        macro = np.where(phase >= 0.0, R.gesture_at(spec["corners"], phase), 0.0) * scale
        level = R.level_for(macro)
        return level if floor is None else np.maximum(level, floor)

    def test_a_gesture_that_is_followed_passes_whenever_it_starts(self):
        for late in (0.0, 0.012, 0.21):
            result = R.judge_one("Once", tone(self.level(start_off=late)), SR)
            self.assertEqual(result["objective_score"], 10, result["detail"])
            self.assertAlmostEqual(result["held"], R.FLOOR, delta=0.01)

    def test_no_playback_or_half_a_gesture_fails(self):
        still = R.judge_one("Once", tone(np.ones(len(times("Once")))), SR)
        self.assertFalse(still["passed"], still["detail"])
        half = R.judge_one("Once", tone(self.level(scale=0.5)), SR)
        self.assertFalse(half["passed"], half["detail"])


class Loop(unittest.TestCase):
    def test_a_loop_with_its_seam_passes(self):
        spec = R.TESTS["Loop"]
        result = R.judge_one("Loop", tone(looped(times("Loop"), spec["move_at_s"], spec["length_s"], R.SEAM_S)), SR)
        self.assertEqual(result["objective_score"], 10, result["detail"])
        self.assertAlmostEqual(result["period_s"], spec["length_s"], delta=0.001)
        self.assertLess(result["steepest"], 0.25)

    def test_a_loop_that_jumps_back_fails(self):
        spec = R.TESTS["Loop"]
        result = R.judge_one("Loop", tone(looped(times("Loop"), spec["move_at_s"], spec["length_s"], 0.0)), SR)
        self.assertGreater(result["steepest"], 0.45)
        self.assertFalse(result["passed"], result["detail"])

    def test_a_loop_of_another_length_fails(self):
        spec = R.TESTS["Loop"]
        result = R.judge_one("Loop", tone(looped(times("Loop"), spec["move_at_s"], spec["length_s"] * 1.05, R.SEAM_S)), SR)
        self.assertFalse(result["passed"], result["detail"])


class Tempo(unittest.TestCase):
    def level(self, fast_period: float) -> np.ndarray:
        spec = R.TESTS["Tempo"]
        t = times("Tempo")
        move = spec["move_at_s"]
        # The phase runs on where the tempo changes.
        rate = np.where(t < move, 1.0 / 1.0, 1.0 / fast_period)
        phase = (np.cumsum(rate) / SR) % 1.0
        seam = R.SEAM_S / np.where(t < move, 1.0, fast_period)
        into = np.clip((phase - (1.0 - seam)) / seam, 0.0, 1.0)
        return R.level_for(np.clip(phase - (0.5 - 0.5 * np.cos(np.pi * into)), 0.0, 1.0))

    def test_two_beats_at_both_tempos(self):
        result = R.judge_one("Tempo", tone(self.level(0.5)), SR)
        self.assertEqual(result["objective_score"], 10, result["detail"])

    def test_a_loop_that_ignores_the_tempo_fails(self):
        result = R.judge_one("Tempo", tone(self.level(1.0)), SR)
        self.assertFalse(result["passed"], result["detail"])


class Key(unittest.TestCase):
    def level(self, restarts: bool) -> np.ndarray:
        spec = R.TESTS["Key"]
        t = times("Key")
        level = np.full(len(t), R.FLOOR)
        if restarts:
            phase = (t - spec["move_at_s"] - 0.06) / spec["length_s"]
            level = np.where(phase >= 0.0, R.level_for(R.gesture_at(spec["corners"], phase)), level)
        # The key: a gap of 50 ms.
        level[(t >= spec["move_at_s"]) & (t < spec["move_at_s"] + 0.05)] = 0.0
        return level

    def test_a_key_starts_the_gesture_again(self):
        result = R.judge_one("Key", tone(self.level(True)), SR)
        self.assertEqual(result["objective_score"], 10, result["detail"])

    def test_a_gesture_that_stays_at_its_end_fails(self):
        result = R.judge_one("Key", tone(self.level(False)), SR)
        self.assertFalse(result["passed"], result["detail"])


class SyncedLfo(unittest.TestCase):
    def level(self, hz: float) -> np.ndarray:
        # A bipolar LFO on a level that is at its top: only its lower half is heard.
        return np.clip(1.0 + 0.8 * np.sin(2 * np.pi * hz * times("Synced-LFO")), 0.0, 1.0)

    def test_one_and_a_half_swings_a_second_at_90(self):
        result = R.judge_one("Synced-LFO", tone(self.level(1.5)), SR)
        self.assertEqual(result["objective_score"], 10, result["detail"])

    def test_the_tempo_of_120_fails(self):
        result = R.judge_one("Synced-LFO", tone(self.level(2.0)), SR)
        self.assertFalse(result["passed"], result["detail"])


class Silence(unittest.TestCase):
    def test_no_tone_is_no_pass(self):
        for name in R.TESTS:
            result = R.judge_one(name, np.zeros(len(times(name))), SR)
            self.assertFalse(result["passed"])


if __name__ == "__main__":
    unittest.main()
