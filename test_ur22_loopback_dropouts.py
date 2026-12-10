#!/usr/bin/env python3
"""Rests in a sound are not dropouts of the loopback recording.

Run: python3 -m unittest test_ur22_loopback_dropouts
"""
import unittest

import numpy as np

from audio_ears.analyzers.objective import detect_clicks
from audio_ears.core.path_scoring import dropouts_the_loopback_adds, sounding_part

SR = 48000


def arpeggio(seconds=3.0, step_s=0.25, gate=0.75, start=0):
    t = np.arange(int(seconds * SR)) / SR
    out = np.zeros(len(t))
    for i in range(int(seconds / step_s)):
        a, b = int(i * step_s * SR) + start, int((i + gate) * step_s * SR) + start
        out[a:b] = 0.2 * np.sin(2 * np.pi * 440.0 * t[a:b])
    return out


class LoopbackDropouts(unittest.TestCase):
    def test_the_rests_of_an_arpeggio_are_not_dropouts(self):
        engine = arpeggio()
        # The loopback: the same sound, quieter, cut at another sample, with a little noise.
        loop = 0.5 * arpeggio(start=700)[int(0.3 * SR):] + 1e-5 * np.random.default_rng(1).standard_normal(int(2.7 * SR))
        self.assertEqual(dropouts_the_loopback_adds(engine, loop, SR), 0)

    def test_a_hole_in_the_loopback_of_a_steady_tone_is_found(self):
        t = np.arange(3 * SR) / SR
        engine = 0.2 * np.sin(2 * np.pi * 440.0 * t)
        loop = engine.copy()
        loop[int(1.5 * SR): int(1.7 * SR)] = 0.0
        self.assertGreater(dropouts_the_loopback_adds(engine, loop, SR), 0)

    def test_a_note_that_rings_out_is_judged_at_the_level_of_the_capture(self):
        # A held note, then a release of 50 dB a second (suite layers,
        # Off-Rings), the loop 5.8 dB down as the session calibration has it.
        t = np.arange(int(1.5 * SR)) / SR
        level = np.where(t < 0.4, 1.0, 10.0 ** (-2.5 * (t - 0.4)))
        engine = (0.06 * level * np.sin(2 * np.pi * 220.0 * t))[int(0.3 * SR):]
        loop = engine * 10.0 ** (-5.8 / 20.0)
        self.assertGreater(dropouts_the_loopback_adds(engine, loop, SR), 0)  # the old way: "added" by the loop
        self.assertEqual(dropouts_the_loopback_adds(engine, loop, SR, loop_offset_db=-5.8), 0)
        # A hole in it is still a hole.
        holed = loop.copy()
        holed[int(0.3 * SR): int(0.45 * SR)] = 0.0
        self.assertGreater(dropouts_the_loopback_adds(engine, holed, SR, loop_offset_db=-5.8), 0)

    def test_holes_added_to_an_arpeggio_are_found(self):
        engine = arpeggio()
        loop = arpeggio()
        for at in (1.05, 1.55, 2.05, 2.3):
            loop[int(at * SR): int((at + 0.12) * SR)] = 0.0
        self.assertGreater(dropouts_the_loopback_adds(engine, loop, SR), 0)


def gated(seconds=3.0, step_s=0.25, gate=0.25, fade_s=0.004):
    """Short notes with long rests, each faded in and out."""
    t = np.arange(int(seconds * SR)) / SR
    out = np.zeros(len(t))
    for i in range(int(seconds / step_s)):
        a, b = int(i * step_s * SR), int((i + gate) * step_s * SR)
        n = np.arange(b - a)
        fade = np.minimum(1.0, np.minimum(n, (b - a) - n) / (fade_s * SR))
        out[a:b] = 0.2 * fade * np.sin(2 * np.pi * 440.0 * t[a:b])
    return out


class LoopbackClicks(unittest.TestCase):
    def setUp(self):
        self.engine = gated()
        noise = np.random.default_rng(2).standard_normal(len(self.engine))
        # The loopback: half the level, and its noise floor 99 dB down where the engine capture is exactly zero.
        self.loop = 0.5 * self.engine + 10.0 ** (-99.0 / 20.0) * noise

    def clicks(self, signal):
        return detect_clicks(sounding_part(signal.astype(np.float32), SR), SR)["click_count"]

    def test_the_whole_recordings_are_judged_differently_and_their_sounding_parts_alike(self):
        whole = detect_clicks(self.loop.astype(np.float32), SR)["click_count"] - detect_clicks(self.engine.astype(np.float32), SR)["click_count"]
        self.assertGreater(whole, 20)  # what made a faithful loopback fail
        self.assertLessEqual(abs(self.clicks(self.loop) - self.clicks(self.engine)), 20)

    def test_clicks_the_loopback_adds_are_still_found(self):
        struck = self.loop.copy()
        # Four stretches turned over in every note, as a loop that loses
        # samples would leave. The detector merges what lies within 5 ms, and
        # the scoring asks for more than 20 clicks beyond the engine capture.
        for i in range(12):
            for inside in (0.008, 0.020, 0.032, 0.044):
                at = int((i * 0.25 + inside) * SR)
                struck[at:at + 40] *= -1.0
        added = self.clicks(struck) - self.clicks(self.engine)
        self.assertGreater(added, 20, added)

    def test_a_sound_without_rests_is_left_as_it_is(self):
        t = np.arange(SR) / SR
        tone = 0.2 * np.sin(2 * np.pi * 440.0 * t)
        self.assertIs(sounding_part(tone, SR), tone)


if __name__ == "__main__":
    unittest.main()
