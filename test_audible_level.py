#!/usr/bin/env python3
"""Silence is measured above 20 Hz: the wander of the analog loop does not count, anything audible does.

Run: python3 -m unittest test_audible_level
"""
import unittest

import numpy as np

from audio_ears.analyzers.objective.spectrum import audible_rms_db, rms_db

SR = 48000


def tone(hz, level_db, seconds=2.0):
    t = np.arange(int(seconds * SR)) / SR
    return 10 ** (level_db / 20) * np.sqrt(2) * np.sin(2 * np.pi * hz * t)


class AudibleLevel(unittest.TestCase):
    def test_wander_below_hearing_does_not_count(self):
        rng = np.random.default_rng(7)
        noise = rng.standard_normal(2 * SR) * 10 ** (-100 / 20)
        loop = noise + tone(3.0, -70.0)          # what the rig does: 30 dB of wander over its noise
        self.assertGreater(rms_db(loop), -71.0)  # the plain level reads the wander
        self.assertAlmostEqual(audible_rms_db(loop, SR), -100.0, delta=0.5)

    def test_what_can_be_heard_counts_in_full(self):
        for hz in (40.0, 100.0, 1000.0, 15000.0):
            self.assertAlmostEqual(audible_rms_db(tone(hz, -60.0), SR), -60.0, delta=0.15, msg=f"{hz} Hz")

    def test_the_edge(self):
        self.assertAlmostEqual(audible_rms_db(tone(20.0, -60.0, 4.0), SR), -66.0, delta=0.4)
        self.assertLess(audible_rms_db(tone(10.0, -60.0, 4.0), SR), -100.0)

    def test_a_leak_under_the_wander_is_found(self):
        # A tone of -85 dB at 1 kHz: far below the wander in the plain level, plainly audible in a silent room.
        rng = np.random.default_rng(11)
        loop = rng.standard_normal(2 * SR) * 10 ** (-100 / 20) + tone(3.0, -70.0) + tone(1000.0, -85.0)
        self.assertAlmostEqual(audible_rms_db(loop, SR), -84.9, delta=0.4)

    def test_short_pieces_are_left_alone(self):
        piece = tone(1000.0, -40.0, 0.05)
        self.assertEqual(audible_rms_db(piece, SR), rms_db(piece))


if __name__ == "__main__":
    unittest.main()
