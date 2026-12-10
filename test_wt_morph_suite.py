#!/usr/bin/env python3
"""The measures of the wavetable morph suite, on tones made from its own model and from the table as it was.

Run: python3 -m unittest test_wt_morph_suite
"""
import unittest

import numpy as np

from audio_ears.suites import wt_morph as W

SR = 48000
HZ = W.note_hz(W.NOTE)


def tone(sizes_at_place, gain=0.2):
    """A recording as the suite makes it: the position goes through its places while a note is held."""
    total = int((W.LEAD_S + W.PLACES * W.PLACE_S + 0.2) * SR)
    t = np.arange(total) / SR
    out = np.zeros(total)
    for place in range(W.PLACES):
        sizes = sizes_at_place(place)
        start = int((W.LEAD_S + place * W.PLACE_S) * SR)
        end = int((W.LEAD_S + (place + 1) * W.PLACE_S) * SR)
        for k in range(1, 129):
            if sizes[k] > 0.0:
                out[start:end] += gain * sizes[k] * np.sin(2 * np.pi * k * HZ * t[start:end])
    return out


def by_name(results):
    return {result["name"]: result for result in results}


class Model(unittest.TestCase):
    def test_the_ends_of_a_way_are_the_key_frames_and_its_level_is_the_line(self):
        keys = W.key_frames()
        for a, b in zip(keys[:-1], keys[1:]):
            np.testing.assert_allclose(W.travel(a, b, 0.0), np.abs(a), atol=1e-12)
            np.testing.assert_allclose(W.travel(a, b, 1.0), np.abs(b), atol=1e-12)
            for t in (0.2, 0.5, 0.8):
                level = np.sqrt(np.sum(W.travel(a, b, t) ** 2))
                self.assertAlmostEqual(level, (1 - t) * np.sqrt(np.sum(a * a)) + t * np.sqrt(np.sum(b * b)), places=12)

    def test_a_partial_travels(self):
        a = np.zeros(W.TABLE_PARTIALS + 1); b = a.copy()
        a[4] = 1.0; b[16] = 1.0
        half_way = W.travel(a, b, 0.5)
        self.assertAlmostEqual(half_way[8], 1.0, places=12)
        self.assertEqual(half_way[4], 0.0)


class Judged(unittest.TestCase):
    def test_tones_of_the_model_pass(self):
        for way in ("fade", "travel"):
            results = by_name(W.judge_way(way, tone(lambda place: W.model(way, place)), SR, HZ))
            for result in results.values():
                self.assertEqual(result["objective_score"], 10, result)

    def test_the_table_as_it_was_fails(self):
        # The saw upside down against the sine and the square: the crossfade loses the fundamental.
        keys = W.key_frames()
        keys[1] = -keys[1]

        def as_it_was(place):
            position = 3.0 * place / (W.PLACES - 1)
            span = min(int(position), 2)
            return np.abs((1 - (position - span)) * keys[span] + (position - span) * keys[span + 1])

        results = by_name(W.judge_way("fade", tone(as_it_was), SR, HZ))
        self.assertEqual(results["Fade-Level"]["objective_score"], 0, results["Fade-Level"])
        self.assertGreater(results["Fade-Level"]["level_off_db"], 6.0)
        self.assertLess(results["Fade-Spectrum"]["objective_score"], 8)

    def test_a_fade_is_not_taken_for_the_transport(self):
        results = by_name(W.judge_way("travel", tone(lambda place: W.model("fade", place)), SR, HZ))
        self.assertLess(results["Travel-Spectrum"]["objective_score"], 8, results["Travel-Spectrum"])


class UserKeys(unittest.TestCase):
    def tone(self, sizes_at_place, gain=0.2):
        total = int((W.LEAD_S + W.USER_PLACES * W.PLACE_S + 0.2) * SR)
        t = np.arange(total) / SR
        out = np.zeros(total)
        for place in range(W.USER_PLACES):
            sizes = sizes_at_place(place)
            start = int((W.LEAD_S + place * W.PLACE_S) * SR)
            end = int((W.LEAD_S + (place + 1) * W.PLACE_S) * SR)
            for k in range(1, 33):
                if sizes[k] > 0.0:
                    out[start:end] += gain * sizes[k] * np.sin(2 * np.pi * k * HZ * t[start:end])
        return out

    def test_the_transport_of_the_users_key_frames_passes(self):
        result = W.judge_user(self.tone(W.user_model), SR, HZ)
        self.assertEqual(result["objective_score"], 10, result)

    def test_a_crossfade_of_them_or_the_factory_table_fails(self):
        def faded(place):
            t = place / (W.USER_PLACES - 1)
            return (1 - t) * W.user_model(0) + t * W.user_model(W.USER_PLACES - 1)
        self.assertLess(W.judge_user(self.tone(faded), SR, HZ)["objective_score"], 8)
        factory = W.judge_user(self.tone(lambda place: W.model("travel", place * 3)), SR, HZ)
        self.assertLess(factory["objective_score"], 8)


if __name__ == "__main__":
    unittest.main()
