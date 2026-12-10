#!/usr/bin/env python3
"""The measure of the scene morph suite that tells a sine from a square.

Run: python3 -m unittest test_scene_morph_switch
"""
import unittest

import numpy as np

from audio_ears.suites.scene_morph import NOTE_HZ, square_not_sine

SR = 48000


def sine(t):
    return 0.2 * np.sin(2 * np.pi * NOTE_HZ * t)


def square(t, partials=40):
    return 0.2 * sum(np.sin(2 * np.pi * NOTE_HZ * k * t) / k for k in range(1, partials, 2))


class SquareNotSine(unittest.TestCase):
    def test_a_switch_is_placed_where_it_is(self):
        t = np.arange(int(3.2 * SR)) / SR
        signal = np.where(t < 1.725, sine(t), square(t))
        times, is_square = square_not_sine(signal, SR, NOTE_HZ)
        switches = [at for at, before, after in zip(times[1:], is_square[:-1], is_square[1:]) if before != after]
        self.assertEqual(len(switches), 1, switches)
        self.assertAlmostEqual(switches[0], 1.725, delta=0.03)
        self.assertFalse(is_square[0])
        self.assertTrue(is_square[-1])

    def test_a_sound_that_stays_has_no_switch_and_silence_is_left_out(self):
        t = np.arange(int(1.0 * SR)) / SR
        for wave in (sine, square):
            _, is_square = square_not_sine(wave(t), SR, NOTE_HZ)
            self.assertEqual(int(np.sum(is_square[1:] != is_square[:-1])), 0)
        times, _ = square_not_sine(np.zeros(SR), SR, NOTE_HZ)
        self.assertEqual(len(times), 0)

    def test_the_centroid_of_short_frames_wanders_on_a_steady_sine(self):
        # What the test used before: at the engine it read 557 to 2289 Hz for one steady sine.
        from audio_ears.analyzers.objective.spectrum import measure_spectral_centroid
        t = np.arange(int(0.5 * SR)) / SR
        frame = int(0.04 * SR)
        steady = sine(t).astype(np.float32)
        read = [measure_spectral_centroid(steady[i:i + frame], SR) for i in range(0, len(steady) - frame, frame)]
        self.assertGreater(max(read) - min(read), 500.0, read)


if __name__ == "__main__":
    unittest.main()
