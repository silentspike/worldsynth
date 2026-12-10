#!/usr/bin/env python3
"""The measures of the wheels suite, on tones made for them.

Run: python3 -m unittest test_wheels_suite
"""
import unittest

import numpy as np

from audio_ears.suites import wheels as W

SR = 48000
BLOCK = 128
N = int(W.RECORD_S * SR)
T = np.arange(N) / SR


def sine_with_cents(hz, cents_at, per_block=False):
    cents = cents_at(T)
    if per_block:
        cents = cents[(np.arange(N) // BLOCK) * BLOCK]
    return 0.3 * np.sin(2 * np.pi * np.cumsum(hz * 2.0 ** (cents / 1200.0) / SR))


def glide_to(target, tau_s):
    return lambda t: target * (1.0 - np.exp(-np.maximum(t - W.MOVE_AT_S, 0.0) / tau_s)) * (t >= W.MOVE_AT_S)


class Bend(unittest.TestCase):
    def test_a_bend_is_read_to_the_cent(self):
        for name, asked in (("Bend-Up", 200.0), ("Bend-Octave-Down", -1200.0)):
            result = W.judge_one(name, sine_with_cents(W.note_hz(W.NOTE), glide_to(asked, 0.005)), SR, SR / BLOCK)
            self.assertAlmostEqual(result["bend_cents"], asked, delta=0.05)
            self.assertEqual(result["objective_score"], 10)

    def test_a_wheel_that_does_nothing_or_bends_wrongly_fails(self):
        still = W.judge_one("Bend-Up", sine_with_cents(W.note_hz(W.NOTE), lambda t: 0.0 * t), SR, SR / BLOCK)
        self.assertEqual(still["objective_score"], 0)
        short = W.judge_one("Bend-Up", sine_with_cents(W.note_hz(W.NOTE), glide_to(190.0, 0.005)), SR, SR / BLOCK)
        self.assertLess(short["objective_score"], 8)

    def test_a_glide_passes_and_a_jump_fails(self):
        glide = W.judge_one("Bend-Glide", sine_with_cents(W.note_hz(W.NOTE), glide_to(200.0, 0.005)), SR, SR / BLOCK)
        self.assertEqual(glide["objective_score"], 10, glide)
        jump = W.judge_one("Bend-Glide", sine_with_cents(W.note_hz(W.NOTE), lambda t: 200.0 * (t >= W.MOVE_AT_S)), SR, SR / BLOCK)
        self.assertLess(jump["objective_score"], 8, jump)
        # Wherever the jump falls inside a period, the larger of its two parts is 100 cents at least.
        self.assertGreaterEqual(jump["largest_step_cents"], 100.0)


class Vibrato(unittest.TestCase):
    def test_a_pitch_set_once_per_block_is_found(self):
        vibrato = lambda t: 50.0 * np.sin(2 * np.pi * 6.0 * t)
        smooth = W.judge_one("Vibrato-Clean", sine_with_cents(W.note_hz(W.HIGH_NOTE), vibrato), SR, SR / BLOCK)
        stepped = W.judge_one("Vibrato-Clean", sine_with_cents(W.note_hz(W.HIGH_NOTE), vibrato, per_block=True), SR, SR / BLOCK)
        self.assertEqual(smooth["objective_score"], 10, smooth)
        self.assertLess(stepped["objective_score"], 8, stepped)
        self.assertGreater(stepped["sidebands_db"], -60.0)

    def test_a_tone_without_vibrato_does_not_pass_for_a_clean_one(self):
        still = W.judge_one("Vibrato-Clean", sine_with_cents(W.note_hz(W.HIGH_NOTE), lambda t: 0.0 * t), SR, SR / BLOCK)
        self.assertEqual(still["objective_score"], 0)


class Level(unittest.TestCase):
    def test_the_level_ratio(self):
        gain = np.where(T < W.MOVE_AT_S, 1.0, 0.2)
        result = W.judge_one("ModWheel-Level", gain * sine_with_cents(W.note_hz(W.NOTE), lambda t: 0.0 * t), SR, SR / BLOCK)
        self.assertEqual(result["objective_score"], 10, result)
        unmoved = W.judge_one("ModWheel-Level", sine_with_cents(W.note_hz(W.NOTE), lambda t: 0.0 * t), SR, SR / BLOCK)
        self.assertEqual(unmoved["objective_score"], 0)



def released_at(when_s, tau_s=0.01):
    """The level of a note that starts to ring out at `when_s` (None: never)."""
    if when_s is None:
        return np.ones(N)
    return np.exp(-np.maximum(T - when_s, 0.0) / tau_s)


class Sustain(unittest.TestCase):
    LIFT = W.MOVE_AT_S + W.LIFT_AFTER_S

    def tone(self, level):
        return level * sine_with_cents(W.note_hz(W.NOTE), lambda t: 0.0 * t)

    def test_a_note_held_by_the_pedal_and_let_go_when_it_is_lifted_passes(self):
        for name in ("Sustain-Holds", "Controllers-Reset"):
            result = W.judge_one(name, self.tone(released_at(self.LIFT)), SR, SR / BLOCK)
            self.assertEqual(result["objective_score"], 10, result)

    def test_a_pedal_that_does_not_hold_fails(self):
        result = W.judge_one("Sustain-Holds", self.tone(released_at(W.MOVE_AT_S)), SR, SR / BLOCK)
        self.assertEqual(result["objective_score"], 0)
        self.assertIn("did not hold", result["detail"])

    def test_a_note_that_sounds_on_after_the_pedal_or_the_reset_fails(self):
        for name in ("Sustain-Holds", "Controllers-Reset"):
            result = W.judge_one(name, self.tone(released_at(None)), SR, SR / BLOCK)
            self.assertEqual(result["objective_score"], 0, result)
            self.assertIn("sounds on", result["detail"])


if __name__ == "__main__":
    unittest.main()
