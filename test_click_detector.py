#!/usr/bin/env python3
"""The click detector does not report the start of a recording, and still finds a click.

Run with the Python that has essentia: /venv/bin/python3 -m unittest test_click_detector -v
"""
import unittest

import numpy as np

from audio_ears.analyzers.objective import detect_clicks as detect_a

SR = 48000


def staircase(seconds: float = 2.3, start: int = 0) -> np.ndarray:
    """A saw of 261.6 Hz with its phase in three steps, as the quantize warp makes it: flat, with steep edges."""
    phase = (261.6256 * (np.arange(int(seconds * SR)) + start) / SR) % 1.0
    return (0.4262 * (np.floor(phase * 3.0) - 1.0)).astype(np.float32)


def hard(result: dict) -> list:
    return [click for click in result["clicks"] if click["type"] == "essentia_click"]


def not_onsets(result: dict) -> list:
    """What the suites count as a hard click."""
    return [click for click in result["clicks"] if click["type"] != "onset_unexpected"]


class ClickDetector(unittest.TestCase):
    def test_the_start_of_a_recording_is_not_a_click(self):
        # Wherever the recording begins: before, the first edge after the start was reported each time.
        for detect in (detect_a,):
            for start in (0, 100, 232, 400, 1000):
                self.assertEqual(hard(detect(staircase(start=start), SR)), [], start)

    def test_a_click_in_a_smooth_tone_is_found(self):
        tone = (0.4 * np.sin(2 * np.pi * 261.6256 * np.arange(int(2.3 * SR)) / SR)).astype(np.float32)
        for detect in (detect_a,):
            self.assertEqual(not_onsets(detect(tone, SR)), [])
            clicked = tone.copy()
            # 0.6 on a tone of 0.4. (Smaller ones are not found: one of 0.3
            # passes all three layers, and essentia's layer finds none of
            # any size in a plain tone. That is a weakness of its own,
            # issue #470.)
            clicked[SR] += 0.6
            # Reports within 5 ms of each other are one, whichever layer made them.
            found = not_onsets(detect(clicked, SR))
            self.assertEqual(len(found), 1)
            self.assertAlmostEqual(found[0]["time_s"], 1.0, delta=0.01)

    def test_a_step_at_the_very_start_is_still_found_by_the_first_layer(self):
        tone = (0.01 * np.sin(2 * np.pi * 261.6256 * np.arange(int(2.3 * SR)) / SR)).astype(np.float32)
        tone[1000] += 0.5
        for detect in (detect_a,):
            spikes = [click for click in detect(tone, SR)["clicks"] if click["type"] == "delta_spike"]
            self.assertTrue(any(abs(click["sample"] - 1000) <= 1 for click in spikes))


if __name__ == "__main__":
    unittest.main()
