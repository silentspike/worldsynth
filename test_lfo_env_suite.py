#!/usr/bin/env python3
"""The measures of the LFO and envelope suite, on models.

Run: python3 -m unittest test_lfo_env_suite
"""
import unittest

import numpy as np

from audio_ears.suites import lfo_env

SR = 48000


def note(attack, decay, sustain, release, held, began=0.31, seconds=1.9, hz=1047.0):
    t = np.arange(int(seconds * SR)) / SR
    return lfo_env.adsr_model(t - began, attack, decay, sustain, release, held) * 0.3 * np.sin(2 * np.pi * hz * t)


class Adsr(unittest.TestCase):
    SET = (0.1, 0.2, 0.5, 0.3)

    def test_the_envelope_the_controls_describe_passes(self):
        for began, held in ((0.31, 0.7), (0.345, 0.726), (0.29, 0.66)):
            shape = lfo_env.adsr_against_model(note(*self.SET, held, began), SR, *self.SET, held_about=0.7)
            self.assertLessEqual(shape["off"], 0.03, (began, held, shape))
            self.assertAlmostEqual(shape["held_s"], held, delta=0.004)

    def test_another_envelope_is_found(self):
        for wrong in ((0.05, 0.2, 0.5, 0.3), (0.1, 0.4, 0.5, 0.3), (0.1, 0.2, 0.4, 0.3), (0.1, 0.2, 0.5, 0.6)):
            shape = lfo_env.adsr_against_model(note(*wrong, 0.7), SR, *self.SET, held_about=0.7)
            self.assertGreater(shape["off"], 0.08, wrong)
            self.assertLess(lfo_env.adsr_score(shape["off"]), 8, wrong)


class Jump(unittest.TestCase):
    def test_a_faded_note_has_no_jump_and_a_cut_one_has(self):
        t = np.arange(4800) / SR
        sine = np.sin(2 * np.pi * lfo_env.RAPID_HZ * t)
        let_go = 2400 + 46  # at the top of a wave
        faded = sine * np.minimum(1.0, t / 0.001) * lfo_env.fade_out((np.arange(4800) - let_go) / SR)
        self.assertLess(lfo_env.jump_beside_the_fade(faded, SR), 0.08)
        cut = sine.copy()
        cut[let_go:] = 0.0
        self.assertGreater(lfo_env.jump_beside_the_fade(cut, SR), 0.5)


if __name__ == "__main__":
    unittest.main()
