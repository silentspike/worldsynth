#!/usr/bin/env python3
"""The measures of the suite for the four layers, on tones made for them.

Run: python3 -m unittest test_layers_suite
"""
import unittest

import numpy as np

from audio_ears.suites import layers as L

SR = 48000
N = int(L.RECORD_S * SR)
T = np.arange(N) / SR


def tone(note: int, partials: int = 1, tilt: float = 1.0, level: float = 0.3) -> np.ndarray:
    """A steady tone: `partials` partials falling by 1/k ** tilt (1: a sine)."""
    f0 = L.note_hz(note)
    out = sum(np.sin(2 * np.pi * k * f0 * T) / k ** tilt for k in range(1, partials + 1) if k * f0 < 0.45 * SR)
    return level * out / np.max(np.abs(out))


def saw(note: int, level: float = 0.3) -> np.ndarray:
    return tone(note, partials=40, tilt=1.0, level=level)


def dull(note: int, level: float = 0.3) -> np.ndarray:
    """A saw through a low-pass: its upper partials much weaker."""
    return tone(note, partials=40, tilt=2.5, level=level)


def judged(name: str, recordings: dict) -> dict:
    return L.judge_one(name, {r: (s, SR) for r, s in recordings.items()})


class Same(unittest.TestCase):
    def test_the_same_sound_in_both_layers_passes(self):
        result = judged("B-As-A", {"lay_a_alone": saw(L.NOTE), "lay_b_alone": saw(L.NOTE)})
        self.assertEqual(result["objective_score"], 10, result["detail"])

    def test_another_filter_in_layer_b_fails(self):
        result = judged("B-As-A", {"lay_a_alone": saw(L.NOTE), "lay_b_alone": dull(L.NOTE)})
        self.assertFalse(result["passed"], result["detail"])

    def test_a_layer_b_twice_as_loud_fails(self):
        result = judged("B-As-A", {"lay_a_alone": saw(L.NOTE), "lay_b_alone": saw(L.NOTE, level=0.6)})
        self.assertFalse(result["passed"], result["detail"])


class OnlyB(unittest.TestCase):
    def test_b_changed_and_a_not_passes(self):
        result = judged("B-Only-B", {"lay_low_before": dull(L.LOW_NOTE), "lay_low_after": dull(L.LOW_NOTE),
                                     "lay_high_before": dull(L.HIGH_NOTE), "lay_high_after": saw(L.HIGH_NOTE)})
        self.assertEqual(result["objective_score"], 10, result["detail"])

    def test_a_changed_too_fails(self):
        result = judged("B-Only-B", {"lay_low_before": dull(L.LOW_NOTE), "lay_low_after": saw(L.LOW_NOTE),
                                     "lay_high_before": dull(L.HIGH_NOTE), "lay_high_after": saw(L.HIGH_NOTE)})
        self.assertFalse(result["passed"], result["detail"])

    def test_b_unchanged_fails(self):
        result = judged("B-Only-B", {"lay_low_before": dull(L.LOW_NOTE), "lay_low_after": dull(L.LOW_NOTE),
                                     "lay_high_before": dull(L.HIGH_NOTE), "lay_high_after": dull(L.HIGH_NOTE)})
        self.assertFalse(result["passed"], result["detail"])


class SplitAndLayered(unittest.TestCase):
    def test_a_sine_below_and_a_saw_above_passes(self):
        result = judged("Split", {"lay_split_low": tone(L.LOW_NOTE), "lay_split_high": saw(L.HIGH_NOTE)})
        self.assertEqual(result["objective_score"], 10, result["detail"])

    def test_one_sound_on_both_sides_fails(self):
        self.assertFalse(judged("Split", {"lay_split_low": saw(L.LOW_NOTE), "lay_split_high": saw(L.HIGH_NOTE)})["passed"])
        self.assertFalse(judged("Split", {"lay_split_low": tone(L.LOW_NOTE), "lay_split_high": tone(L.HIGH_NOTE)})["passed"])

    def test_sine_and_saw_together_passes(self):
        both = tone(L.NOTE) + saw(L.NOTE, level=0.15)
        result = judged("Layered", {"lay_layered": both, "lay_layered_sine": tone(L.NOTE), "lay_layered_saw": saw(L.NOTE, level=0.15)})
        self.assertEqual(result["objective_score"], 10, result["detail"])

    def test_a_saw_against_the_phase_of_the_sine_passes(self):
        # Two oscillators that start together: the fundamental of the saw
        # takes from the sine's, and the sum is quieter than the sine alone.
        against = -saw(L.NOTE, level=0.15)
        result = judged("Layered", {"lay_layered": tone(L.NOTE) + against, "lay_layered_sine": tone(L.NOTE),
                                    "lay_layered_saw": against})
        self.assertEqual(result["objective_score"], 10, result["detail"])
        self.assertLess(result["fundamental_db"], 0.0)

    def test_the_sine_alone_fails(self):
        self.assertFalse(judged("Layered", {"lay_layered": tone(L.NOTE), "lay_layered_sine": tone(L.NOTE),
                                            "lay_layered_saw": saw(L.NOTE, level=0.15)})["passed"])

    def test_the_saw_alone_fails(self):
        self.assertFalse(judged("Layered", {"lay_layered": saw(L.NOTE, level=0.15), "lay_layered_sine": tone(L.NOTE),
                                            "lay_layered_saw": saw(L.NOTE, level=0.15)})["passed"])

    def test_the_saw_at_another_level_fails(self):
        both = tone(L.NOTE) + saw(L.NOTE, level=0.3)
        self.assertFalse(judged("Layered", {"lay_layered": both, "lay_layered_sine": tone(L.NOTE),
                                            "lay_layered_saw": saw(L.NOTE, level=0.15)})["passed"])


class Level(unittest.TestCase):
    def test_half_the_level_passes(self):
        result = judged("Level", {"lay_level_full": saw(L.NOTE), "lay_level_half": saw(L.NOTE, level=0.15)})
        self.assertEqual(result["objective_score"], 10, result["detail"])

    def test_a_level_without_effect_fails(self):
        self.assertFalse(judged("Level", {"lay_level_full": saw(L.NOTE), "lay_level_half": saw(L.NOTE)})["passed"])

    def test_the_level_as_decibels_instead_of_a_gain_fails(self):
        # 0.5 taken as -0.5 dB, or as a quarter: not 6.02 dB down.
        self.assertFalse(judged("Level", {"lay_level_full": saw(L.NOTE), "lay_level_half": saw(L.NOTE, level=0.3 * 10 ** (-0.5 / 20))})["passed"])
        self.assertFalse(judged("Level", {"lay_level_full": saw(L.NOTE), "lay_level_half": saw(L.NOTE, level=0.075)})["passed"])

    def test_another_colour_at_half_the_level_fails(self):
        self.assertFalse(judged("Level", {"lay_level_full": saw(L.NOTE), "lay_level_half": dull(L.NOTE, level=0.15)})["passed"])


class OffRings(unittest.TestCase):
    @staticmethod
    def held_then(after) -> np.ndarray:
        base = saw(L.NOTE)
        envelope = np.where(T < L.OFF_AT_S, 1.0, after(T - L.OFF_AT_S))
        return base * envelope

    def test_a_release_after_the_switch_passes(self):
        signal = self.held_then(lambda t: np.exp(-t / (L.OFF_RELEASE_S / 4.0)))
        result = judged("Off-Rings", {"lay_off_rings": signal})
        self.assertEqual(result["objective_score"], 10, result["detail"])

    def test_cut_at_the_switch_fails(self):
        signal = self.held_then(lambda t: np.zeros_like(t))
        self.assertFalse(judged("Off-Rings", {"lay_off_rings": signal})["passed"])

    def test_going_on_as_if_on_fails(self):
        signal = self.held_then(lambda t: np.ones_like(t))
        self.assertFalse(judged("Off-Rings", {"lay_off_rings": signal})["passed"])


class Silence(unittest.TestCase):
    def test_no_tone_is_no_pass(self):
        quiet = np.zeros(N)
        for name, spec in L.TESTS.items():
            self.assertFalse(judged(name, {r: quiet for r in spec["recordings"]})["passed"], name)


if __name__ == "__main__":
    unittest.main()
