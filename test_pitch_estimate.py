#!/usr/bin/env python3
"""Pitch estimate of the advanced-engine analysis: has to resolve fractions of a sample period."""
import unittest

import numpy as np

from audio_ears.suites.advanced_analyzers import cents_error, estimate_pitch_hz

SR = 48000


def _saw(freq: float, seconds: float = 1.0, sr: int = SR) -> np.ndarray:
    """Band-limited sawtooth."""
    t = np.arange(int(seconds * sr)) / sr
    out = np.zeros_like(t)
    for k in range(1, int((sr / 2) // freq) + 1):
        out += np.sin(2 * np.pi * k * freq * t) / k
    return (0.5 * out).astype(np.float32)


def _pluck(freq: float, seconds: float = 1.0, sr: int = SR) -> np.ndarray:
    """Decaying harmonic tone, like a plucked string."""
    t = np.arange(int(seconds * sr)) / sr
    out = np.zeros_like(t)
    for k in range(1, 20):
        if k * freq >= sr / 2:
            break
        out += np.sin(2 * np.pi * k * freq * t + 0.3 * k) * np.exp(-t * (2.0 + 0.8 * k)) / k
    return (0.6 * out).astype(np.float32)


class PitchEstimateTests(unittest.TestCase):
    def test_periods_between_samples_are_resolved(self) -> None:
        # C4, C5 and A4: none of their periods is a whole number of samples at 48 kHz.
        for freq in (261.626, 523.251, 440.0, 196.0, 1046.5):
            for make in (_saw, _pluck):
                with self.subTest(freq=freq, signal=make.__name__):
                    estimate = estimate_pitch_hz(make(freq), SR, freq)
                    self.assertLess(cents_error(estimate, freq), 0.5, f"{estimate:.3f} Hz for {freq} Hz")

    def test_a_detuned_tone_is_reported_as_detuned(self) -> None:
        # 3 cents sharp must not disappear in the estimate.
        freq = 261.626 * 2 ** (3.0 / 1200.0)
        estimate = estimate_pitch_hz(_saw(freq), SR, 261.626)
        signed_cents = 1200.0 * np.log2(estimate / 261.626)
        self.assertAlmostEqual(signed_cents, 3.0, delta=0.5)

    def test_expected_pitch_selects_the_octave(self) -> None:
        estimate = estimate_pitch_hz(_saw(220.0), SR, 220.0)
        self.assertLess(cents_error(estimate, 220.0), 0.5)

    def test_noise_does_not_break_the_estimate(self) -> None:
        rng = np.random.default_rng(1)
        tone = _saw(523.251) + rng.normal(0.0, 0.02, SR).astype(np.float32)
        self.assertLess(cents_error(estimate_pitch_hz(tone, SR, 523.251), 523.251), 1.0)

    def test_silence_and_short_input_give_zero(self) -> None:
        self.assertEqual(estimate_pitch_hz(np.zeros(SR, dtype=np.float32), SR, 440.0), 0.0)
        self.assertEqual(estimate_pitch_hz(_saw(440.0)[:500], SR, 440.0), 0.0)
        self.assertEqual(estimate_pitch_hz(_saw(440.0), SR, 0.0), 0.0)


if __name__ == "__main__":
    unittest.main()
