#!/usr/bin/env python3
"""The phaser suite passes a correct phaser and fails wrong ones.

The recordings are computed here, sample by sample, by a phaser built like
the one of the engine (rotation stages, the feedback loop solved without a
delay), and then spoiled one property at a time.

Run: python3 -m unittest test_phaser_suite -v
"""
import math
import unittest

import numpy as np

from audio_ears.suites import phaser as suite
from audio_ears.suites.chorus_flanger_phaser import _note_hz

SR = 48000
SECONDS = 4.0
AMPLITUDE = 0.5


def sine(tone_hz, seconds=SECONDS):
    t = np.arange(int(SR * seconds)) / SR
    return AMPLITUDE * np.sin(2 * np.pi * tone_hz * t)


def phased(tone_hz, stages, feedback=0.0, mix=1.0, behind=0.0, start=0.37, law="exponential", seconds=SECONDS):
    """One channel of a sine through the phaser. `behind`: cycles its LFO lags; `start`: where the LFO is at time 0."""
    x = sine(tone_hz, seconds)
    k = feedback * suite.MAX_FEEDBACK
    held = [0.0] * stages
    out = np.empty_like(x)
    turn = 2 * math.pi * suite.RATE_HZ / SR
    lower = suite.CENTRE_HZ * 2.0 ** -suite.MAX_SWEEP_OCTAVES
    upper = suite.CENTRE_HZ * 2.0 ** suite.MAX_SWEEP_OCTAVES
    for n in range(len(x)):
        lfo = math.sin(turn * n + 2 * math.pi * (start - behind))
        if law == "exponential":
            hz = suite.CENTRE_HZ * 2.0 ** (suite.MAX_SWEEP_OCTAVES * lfo)
        else:  # the same ends, equal steps in hertz
            hz = lower + (upper - lower) * 0.5 * (1.0 + lfo)
        a = math.tan(math.pi * hz / SR - math.pi / 4)
        c = math.sqrt((1 - a) * (1 + a))
        gain, carried = 1.0, 0.0
        for h in held:
            carried = a * carried + c * h
            gain *= a
        v = (x[n] + k * carried) / (1 - k * gain)
        for s in range(stages):
            y = a * v + c * held[s]
            held[s] = c * v - a * held[s]
            v = y
        out[n] = (1 - 0.5 * mix * (1 + k)) * x[n] + 0.5 * mix * (1 - k * k) * v
    return out


def good_recordings():
    mid, low, high, ride = (_note_hz(n) for n in (suite.TONE_MID, suite.TONE_LOW, suite.TONE_HIGH, suite.TONE_RIDE))
    static = phased(ride, 4)
    recordings = {
        "pha_dry_mid": (sine(mid, 1.5), sine(mid, 1.5)),
        "pha_dry_low": (sine(low, 1.5), sine(low, 1.5)),
        "pha_dry_high": (sine(high, 1.5), sine(high, 1.5)),
        "pha_mid": (phased(mid, 2), phased(mid, 2, behind=0.25)),
        "pha_low": (phased(low, 2), phased(low, 2, behind=0.25)),
        "pha_high": (phased(high, 2), phased(high, 2, behind=0.25)),
        "pha_six": (phased(mid, 6), phased(mid, 6, behind=0.25)),
        "pha_feedback": (phased(mid, 2, feedback=0.8), phased(mid, 2, feedback=0.8, behind=0.25)),
        "pha_static": (static, static),
        "pha_ride": (static, static),
        "pha_onoff": (static, static),
    }
    return recordings, (mid, low, high, ride)


class PhaserSuite(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.good, cls.tones = good_recordings()

    def judge(self, **changed):
        recordings = dict(self.good)
        recordings.update(changed)

        def load(name):
            pair = recordings.get(name)
            return None if pair is None else (pair[0], pair[1], SR)

        return {result["name"]: result for result in suite._judge(load)}

    def test_a_correct_phaser_passes_everything(self):
        results = self.judge()
        self.assertEqual(sorted(results), sorted(suite.RECORDINGS))
        for name, result in results.items():
            self.assertEqual(result["objective_score"], 10, f"{name}: {result['detail']}")

    def test_a_sweep_in_equal_steps_of_hertz_fails(self):
        _, low, high, _ = self.tones
        results = self.judge(
            pha_low=(phased(low, 2, law="linear"), phased(low, 2, law="linear", behind=0.25)),
            pha_high=(phased(high, 2, law="linear"), phased(high, 2, law="linear", behind=0.25)),
        )
        self.assertLess(results["2-Sweep"]["objective_score"], 8, results["2-Sweep"]["detail"])

    def test_two_channels_sweeping_together_fail(self):
        mid = self.tones[0]
        both = phased(mid, 2)
        results = self.judge(pha_mid=(both, both))
        self.assertLess(results["3-Stereo"]["objective_score"], 8, results["3-Stereo"]["detail"])
        self.assertEqual(results["1-Notch"]["objective_score"], 10)

    def test_four_stages_where_six_are_set_fail(self):
        mid = self.tones[0]
        results = self.judge(pha_six=(phased(mid, 4), phased(mid, 4, behind=0.25)))
        self.assertLess(results["4-Stages"]["objective_score"], 8, results["4-Stages"]["detail"])

    def test_a_notch_that_is_not_complete_fails(self):
        mid = self.tones[0]
        results = self.judge(pha_mid=(phased(mid, 2, mix=0.85), phased(mid, 2, mix=0.85, behind=0.25)))
        self.assertLess(results["1-Notch"]["objective_score"], 8, results["1-Notch"]["detail"])

    def test_feedback_that_does_not_arrive_fails(self):
        mid = self.tones[0]
        results = self.judge(pha_feedback=(phased(mid, 2, feedback=0.3), phased(mid, 2, feedback=0.3, behind=0.25)))
        self.assertLess(results["5-Feedback"]["objective_score"], 8, results["5-Feedback"]["detail"])

    def test_a_phaser_that_adds_level_fails(self):
        left, right = self.good["pha_mid"]
        results = self.judge(pha_mid=(left * 1.15, right * 1.15))
        self.assertLess(results["6-NeverLouder"]["objective_score"], 8, results["6-NeverLouder"]["detail"])

    def test_a_hard_switch_fails(self):
        static = self.good["pha_static"][0]
        switched = static.copy()
        dry = sine(self.tones[3])
        switched[SR:2 * SR] = dry[SR:2 * SR]
        results = self.judge(pha_onoff=(switched, switched))
        self.assertLess(results["8-OnOff"]["objective_score"], 8, results["8-OnOff"]["detail"])


if __name__ == "__main__":
    unittest.main()
