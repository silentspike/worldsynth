#!/usr/bin/env python3
"""The measurements of the chorus suite, checked on signals with a known answer."""
import unittest

import numpy as np

from audio_ears.suites.chorus_flanger_phaser import (
    far_energy_db,
    level_ripple_db,
    pitch_wander_cents,
)

SR = 48000


def _time(seconds: float) -> np.ndarray:
    return np.arange(int(seconds * SR)) / SR


class ChorusMeasurements(unittest.TestCase):
    def test_a_steady_tone_has_no_level_ripple(self):
        tone = 0.5 * np.sin(2 * np.pi * 49.0 * _time(4.0))
        self.assertLess(level_ripple_db(tone, SR, 49.0), 0.02)

    def test_level_ripple_reads_an_amplitude_modulation(self):
        t = _time(4.0)
        # +-10 % at 1 Hz: 20 log10(1.1 / 0.9) = 1.74 dB peak to peak
        tone = (1.0 + 0.1 * np.sin(2 * np.pi * 1.0 * t)) * np.sin(2 * np.pi * 49.0 * t)
        self.assertAlmostEqual(level_ripple_db(tone, SR, 49.0), 1.74, delta=0.15)

    def test_a_vibrato_moves_the_pitch_centre(self):
        t = _time(4.0)
        # +-1 % (17 cents) at 1 Hz
        phase = 2 * np.pi * 880.0 * t - 8.8 * np.cos(2 * np.pi * 1.0 * t)
        wander = pitch_wander_cents(np.sin(phase), SR, 880.0)
        # rms of a sine of 17 cents is 12; the frame of 171 ms smooths it a little
        self.assertGreater(wander, 9.0)
        self.assertLess(wander, 13.0)

    def test_two_voices_bending_against_each_other_keep_the_pitch_centre(self):
        t = _time(4.0)
        bend = 8.8 * np.cos(2 * np.pi * 1.0 * t)
        pair = np.sin(2 * np.pi * 880.0 * t - bend + 1.0) + np.sin(2 * np.pi * 880.0 * t + bend)
        self.assertLess(pitch_wander_cents(pair, SR, 880.0), 1.0)
        self.assertLess(pitch_wander_cents(np.sin(2 * np.pi * 880.0 * t), SR, 880.0), 0.05)

    def test_far_energy_sees_a_click_and_not_a_vibrato(self):
        t = _time(4.0)
        tone = 0.5 * np.sin(2 * np.pi * 987.8 * t)
        vibrato = 0.5 * np.sin(2 * np.pi * 987.8 * t - 6.0 * np.cos(2 * np.pi * 1.0 * t))
        clicked = tone.copy()
        clicked[len(clicked) // 2:] *= 0.7  # a gain step in mid-wave
        self.assertLess(far_energy_db(tone, SR, 987.8), -120.0)
        self.assertLess(far_energy_db(vibrato, SR, 987.8), -120.0)
        self.assertGreater(far_energy_db(clicked, SR, 987.8), -75.0)


if __name__ == "__main__":
    unittest.main()
