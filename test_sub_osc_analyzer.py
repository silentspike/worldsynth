#!/usr/bin/env python3
"""The sub-oscillator analyzer judges where the sub is, not how bright the mix is.

Run: python3 -m unittest test_sub_osc_analyzer -v
"""
import unittest

import numpy as np

from audio_ears.suites.osc_analyzers import OscSubOscAnalyzer

SR = 48000


def saw(freq, seconds=2.0):
    t = np.arange(int(SR * seconds)) / SR
    out = np.zeros_like(t)
    for k in range(1, int(SR / 2 / freq)):
        out += np.sin(2 * np.pi * k * freq * t) / k
    return 0.3 * out


def square(freq, seconds=2.0):
    t = np.arange(int(SR * seconds)) / SR
    out = np.zeros_like(t)
    for k in range(1, int(SR / 2 / freq), 2):
        out += np.sin(2 * np.pi * k * freq * t) / k
    return 0.3 * out


class SubOscAnalyzer(unittest.TestCase):
    def analyze(self, signal, expected):
        return OscSubOscAnalyzer().analyze(signal.astype(np.float32), SR, expected_sub_freq=expected)

    def test_square_sub_below_a_saw_is_found_on_its_frequency(self):
        # Band-limited to Nyquist and unfiltered: the centroid is far above
        # 50 times the sub frequency, the sub is where it belongs.
        metrics = self.analyze(saw(130.81) + square(65.41), 65.41)
        self.assertTrue(metrics["freq_ok"], metrics["detail"])
        self.assertLess(abs(metrics["sub_off_cents"]), 5.0)
        self.assertGreater(metrics["centroid_hz"], 50 * 65.41)

    def test_sub_an_octave_too_high_is_not_accepted(self):
        metrics = self.analyze(saw(130.81) + square(130.81), 65.41)
        self.assertFalse(metrics["freq_ok"], metrics["detail"])
        self.assertGreater(metrics["sub_off_cents"], 1000.0)

    def test_missing_sub_is_not_accepted(self):
        metrics = self.analyze(saw(130.81), 65.41)
        self.assertFalse(metrics["freq_ok"], metrics["detail"])

    def test_detuned_sub_is_not_accepted(self):
        metrics = self.analyze(saw(130.81) + square(65.41 * 2 ** (50 / 1200)), 65.41)
        self.assertFalse(metrics["freq_ok"], metrics["detail"])

    def test_silence_has_no_signal(self):
        metrics = self.analyze(np.zeros(SR * 2), 65.41)
        self.assertFalse(metrics["has_signal"])
        self.assertFalse(metrics["freq_ok"])


if __name__ == "__main__":
    unittest.main()
