#!/usr/bin/env python3
"""The measures of the chord suite, on tones made for them.

Run: python3 -m unittest test_chord_suite
"""
import unittest

import numpy as np

from audio_ears.suites import arp, chord as C

SR = 48000


def notes_together(notes, seconds=C.RECORD_S, gains=None):
    t = np.arange(int(seconds * SR)) / SR
    gains = gains or [1.0] * len(notes)
    return sum(0.1 * g * np.sin(2 * np.pi * arp.note_hz(n) * t) for n, g in zip(notes, gains))


def notes_in_turn(notes, step_s=0.25, seconds=C.ARP_RECORD_S):
    t = np.arange(int(seconds * SR)) / SR
    out = np.zeros(len(t))
    for i in range(int(seconds / step_s)):
        a, b = int(i * step_s * SR), int((i + 0.75) * step_s * SR)
        out[a:b] = 0.2 * np.sin(2 * np.pi * arp.note_hz(notes[i % len(notes)]) * t[a:b])
    return out


class Chord(unittest.TestCase):
    def test_the_chord_asked_for_passes(self):
        for name in ("Major", "Off", "Shared", "Learned"):
            result = C.judge_one(name, notes_together(C.TESTS[name]["sound"]), SR)
            self.assertEqual(result["objective_score"], 10, result)

    def test_a_missing_or_an_extra_note_fails(self):
        self.assertEqual(C.judge_one("Major", notes_together((60, 64)), SR)["objective_score"], 0)
        self.assertEqual(C.judge_one("Major", notes_together((60, 63, 67)), SR)["objective_score"], 0)
        self.assertEqual(C.judge_one("Off", notes_together((60, 64, 67)), SR)["objective_score"], 0)
        # Shared: the first key's notes must be gone.
        self.assertEqual(C.judge_one("Shared", notes_together((60, 64, 67, 68, 71)), SR)["objective_score"], 0)

    def test_notes_of_unequal_size_lose_points(self):
        result = C.judge_one("Major", notes_together((60, 64, 67), gains=[1.0, 0.6, 1.0]), SR)
        self.assertLess(result["objective_score"], 8, result)

    def test_an_arpeggio_of_the_chord_passes_and_the_chord_at_once_does_not(self):
        self.assertEqual(C.judge_one("Arpeggio", notes_in_turn((60, 64, 67)), SR)["objective_score"], 10)
        self.assertEqual(C.judge_one("Arpeggio", notes_in_turn((60, 67, 64)), SR)["objective_score"], 0)
        self.assertEqual(C.judge_one("Arpeggio", notes_together((60, 64, 67), seconds=C.ARP_RECORD_S), SR)["objective_score"], 0)


if __name__ == "__main__":
    unittest.main()
