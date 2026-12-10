#!/usr/bin/env python3
"""The measure of the wavetable shape tests: how far a partial moves against a reference.

Run: python3 -m unittest test_wt_shape_measure
"""
import unittest

import numpy as np

from audio_ears.suites.osc_analyzers import OscWTShapeAnalyzer, OscWTAliasAnalyzer

SR = 48000
HZ = 261.63


def tone(partials, seconds=1.5, cents=(0.0,)):
    t = np.arange(int(seconds * SR)) / SR
    out = np.zeros(len(t))
    for detune in cents:
        f = HZ * 2.0 ** (detune / 1200.0)
        for k, size in partials.items():
            out += size * np.sin(2 * np.pi * k * f * t) / len(cents)
    return (0.3 * out).astype(np.float32)


class Shape(unittest.TestCase):
    def setUp(self):
        self.analyzer = OscWTShapeAnalyzer()

    def judged(self, signal, ref):
        m = self.analyzer.analyze(signal, SR, expected_freq=HZ, ref_signal=ref)
        return m, self.analyzer.score(m)

    def test_the_same_sound_twice_has_not_moved(self):
        sine = tone({1: 1.0})
        m, score = self.judged(sine, tone({1: 1.0}))
        self.assertLess(m["partial_shift_db"], 1.0)
        self.assertLess(score, 8)

    def test_a_partial_that_appears_is_found_and_named(self):
        m, score = self.judged(tone({1: 1.0, 3: 0.1}), tone({1: 1.0}))
        self.assertEqual(m["shifted_partial"], 3)
        self.assertGreater(m["partial_shift_db"], 50.0)
        self.assertEqual(score, 10)

    def test_voices_a_few_cents_apart_are_one_partial(self):
        spread = (-10.0, -3.0, 3.0, 10.0)
        m, _ = self.judged(tone({1: 1.0, 2: 0.2}, cents=spread), tone({1: 1.0}, cents=spread))
        self.assertEqual(m["shifted_partial"], 2)
        same, _ = self.judged(tone({1: 1.0, 2: 0.2}, cents=spread), tone({1: 1.0, 2: 0.2}, cents=spread))
        self.assertLess(same["partial_shift_db"], 3.0)

    def test_a_reference_is_marked_as_one(self):
        m = self.analyzer.analyze(tone({1: 1.0}), SR, expected_freq=HZ)
        self.assertTrue(m["is_reference"])


class Alias(unittest.TestCase):
    def test_the_limit_is_75_db(self):
        analyzer = OscWTAliasAnalyzer()
        self.assertEqual(analyzer.score({"aliasing_rejection_db": 113.6}), 10)
        self.assertEqual(analyzer.score({"aliasing_rejection_db": 80.0}), 9)
        self.assertLess(analyzer.score({"aliasing_rejection_db": 74.0}), 8)


if __name__ == "__main__":
    unittest.main()
