#!/usr/bin/env python3
"""The mix suite passes a mix that glides and fails one that steps.

Run: python3 -m unittest test_fx_mix_suite -v
"""
import unittest

import numpy as np

from audio_ears.suites import fx_mix as suite
from audio_ears.suites.chorus_flanger_phaser import _note_hz

SR = 48000
SECONDS = 4.0


def tone():
    t = np.arange(int(SR * SECONDS)) / SR
    return 0.5 * np.sin(2 * np.pi * _note_hz(suite.TONE) * t)


def knob_ride(steps=160):
    """The mix as the suite turns it: 0 -> 1 -> 0 in 160 steps."""
    index = np.minimum((np.arange(int(SR * SECONDS)) / (SR * SECONDS) * steps).astype(int), steps)
    return 1.0 - np.abs(2.0 * index / steps - 1.0)


def switched():
    mix = np.full(int(SR * SECONDS), 0.5)
    mix[SR:2 * SR] = 0.0
    mix[3 * SR:] = 0.0
    return mix


def smoothed(mix, tau_s=0.004):
    """Two lowpasses in a row, as the engine has them."""
    alpha = 1.0 - np.exp(-1.0 / (tau_s * SR))
    out = np.empty_like(mix)
    first = second = mix[0]
    for i, value in enumerate(mix):
        first += alpha * (value - first)
        second += alpha * (first - second)
        out[i] = second
    return out


def per_block(mix, block=128):
    """Read once a block and used as it came."""
    return np.repeat(mix[::block], block)[:len(mix)]


def through(effect, mix):
    dry = tone()
    if effect == "Distortion":
        wet = np.tanh(2.0 * dry)
    elif effect == "Delay":
        wet = 0.8 * np.concatenate([np.zeros(4320), dry[:-4320]])
    else:
        wet = 0.6 * np.concatenate([np.zeros(1777), dry[:-1777]]) + 0.4 * np.concatenate([np.zeros(3559), dry[:-3559]])
    out = dry + mix * (wet - dry)
    return out, out


class MixSuite(unittest.TestCase):
    def judge(self, shape):
        recordings = {}
        for name, _, _ in suite.EFFECTS:
            key = name.lower()[:4]
            recordings[f"mix_{key}_static"] = through(name, np.full(int(SR * SECONDS), 0.5))
            recordings[f"mix_{key}_ride"] = through(name, shape(knob_ride()))
            recordings[f"mix_{key}_onoff"] = through(name, shape(switched()))

        def load(name):
            pair = recordings.get(name)
            return None if pair is None else (pair[0], pair[1], SR)

        return {result["name"]: result for result in suite._judge(load)}

    def test_a_mix_that_glides_passes(self):
        results = self.judge(smoothed)
        self.assertEqual(sorted(results), sorted(suite.RECORDINGS))
        for name, result in results.items():
            self.assertEqual(result["objective_score"], 10, f"{name}: {result['detail']}")

    def test_a_mix_read_once_a_block_fails(self):
        glides = self.judge(smoothed)
        steps = self.judge(per_block)
        for name, result in steps.items():
            # Every one is far worse than with a mix that glides.
            self.assertGreater(result["between_db"], glides[name]["between_db"] + 30.0, f"{name}: {result['detail']}")
            # The ride of this mild distortion is the one case that stays
            # under the limit all the same (-71 dB): each of its 160 steps
            # moves the signal by very little.
            if name != "Distortion-Ride":
                self.assertLess(result["objective_score"], 8, f"{name}: {result['detail']}")


if __name__ == "__main__":
    unittest.main()
