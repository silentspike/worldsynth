#!/usr/bin/env python3
"""What the loopback adds to a sound, and what it does not: rests and steep edges are the engine's own.

Run: python3 -m unittest test_ur22_loopback_dropouts
"""
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import numpy as np
from scipy.signal import butter, sosfilt

from audio_ears.analyzers.objective import detect_clicks
from audio_ears.core import path_scoring
from audio_ears.core.path_scoring import (
    clicks_of_the_loop, dropouts_the_loopback_adds, only_sounding, samples_lost_between, sounding_frames, what_the_loop_adds,
)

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


def edges(hz=110.0, seconds=3.0, partials=60):
    """A wave that lies still most of the time and has one steep edge in each turn: what the detector takes for clicks."""
    t = np.arange(int(seconds * SR)) / SR
    wave = sum(np.sin(2 * np.pi * hz * k * t) for k in range(1, partials + 1) if hz * k < 20000.0)
    return 0.25 * wave / np.abs(wave).max()


def over_the_loop(signal, seed=2, floor_db=-99.0):
    """The converters: a level, a high pass that turns the lows, a cut at the top, and their noise."""
    out = sosfilt(butter(1, 2.0, "highpass", fs=SR, output="sos"), 0.5 * np.asarray(signal))
    out = sosfilt(butter(4, 21000.0, fs=SR, output="sos"), out)
    return out + 10.0 ** (floor_db / 20.0) * np.random.default_rng(seed).standard_normal(len(out))


def old_count(engine, loop):
    def of(signal):
        return detect_clicks(only_sounding(signal, sounding_frames(signal, SR), SR), SR)["click_count"]
    return max(0, of(loop) - of(engine))


class LoopbackClicks(unittest.TestCase):
    def test_the_edges_of_a_wave_are_no_clicks_of_the_loop(self):
        # A long quiet end after the bright part: the median the detector measures against is another one in each recording.
        bright = edges()
        soft = 0.02 * np.sin(2 * np.pi * 110.0 * np.arange(3 * SR) / SR)
        engine = np.concatenate([bright, soft])
        self.assertGreater(detect_clicks(engine, SR)["click_count"], 100)  # the detector does take them for clicks
        self.assertEqual(clicks_of_the_loop(engine, over_the_loop(engine), SR), 0)

    def test_the_rests_of_a_gated_sound_are_no_clicks(self):
        engine = gated()
        self.assertEqual(clicks_of_the_loop(engine, over_the_loop(engine), SR), 0)

    def test_noise_through_the_loop_has_no_clicks(self):
        engine = 0.1 * np.random.default_rng(5).standard_normal(3 * SR)
        self.assertEqual(clicks_of_the_loop(engine, over_the_loop(engine), SR), 0)

    def test_every_click_put_in_is_counted_where_the_two_counts_see_none(self):
        engine = edges()
        loop = over_the_loop(engine)
        for level_db in (-40.0, -50.0, -60.0):
            with self.subTest(level_db=level_db):
                struck = loop.copy()
                struck[np.random.default_rng(3).permutation(130)[:30] * 1000 + 6000] += 10.0 ** (level_db / 20.0)
                # The detector may count one of them twice, never leave one out.
                self.assertGreaterEqual(clicks_of_the_loop(engine, struck, SR), 30)
                self.assertLessEqual(old_count(engine, struck), 5)

    def test_clicks_in_step_with_the_blocks_are_not_learned_as_the_path(self):
        # Each eighth block of 128, and a wave that turns in two blocks: every click lies at the same place of the wave.
        engine = edges(hz=SR / 256.0)
        struck = over_the_loop(engine)
        struck[8192 + 1024 * np.arange(30)] += 10.0 ** (-50.0 / 20.0)
        self.assertGreaterEqual(clicks_of_the_loop(engine, struck, SR), 30)

    def test_a_click_of_the_engine_is_none_of_the_loop(self):
        engine = edges()
        engine[[20000, 60000, 100000]] += 0.05
        self.assertEqual(clicks_of_the_loop(engine, over_the_loop(engine), SR), 0)

    def test_stretches_turned_over_are_found_in_a_gated_sound(self):
        engine = gated()
        struck = over_the_loop(engine)
        for i in range(12):
            for inside in (0.008, 0.020, 0.032, 0.044):
                at = int((i * 0.25 + inside) * SR)
                struck[at:at + 40] *= -1.0
        self.assertGreater(clicks_of_the_loop(engine, struck, SR), 20)

    def test_a_silent_engine_leaves_the_copy_as_it_is(self):
        loop = over_the_loop(np.zeros(SR))
        np.testing.assert_array_equal(what_the_loop_adds(np.zeros(SR), loop), loop)

    def test_a_sound_without_rests_is_left_as_it_is(self):
        tone = 0.2 * np.sin(2 * np.pi * 440.0 * np.arange(SR) / SR)
        self.assertIs(only_sounding(tone, sounding_frames(tone, SR), SR), tone)


class LostBlocks(unittest.TestCase):
    def test_a_block_that_went_missing_is_named_with_its_side(self):
        engine = edges(hz=97.0) + 0.01 * np.random.default_rng(7).standard_normal(3 * SR)
        for sign, moved in ((1, -128), (-1, 128)):
            with self.subTest(moved=moved):
                a, b = np.delete(engine, slice(SR, SR + 128)), engine
                copy, own = (a, b) if sign > 0 else (b, a)
                self.assertEqual(samples_lost_between(own, over_the_loop(copy), SR), moved)

    def test_a_whole_copy_and_another_sound_have_lost_none(self):
        engine = edges(hz=97.0)
        self.assertEqual(samples_lost_between(engine, over_the_loop(engine), SR), 0)
        self.assertEqual(samples_lost_between(engine, np.random.default_rng(8).standard_normal(len(engine)), SR), 0)


class TheScoreSaysSo(unittest.TestCase):
    """The whole judgement of one recording, with the two recordings put in its hands."""

    def judge(self, engine, copy):
        start = np.zeros(int(0.3 * SR))
        start_copy = np.concatenate([over_the_loop(start), copy])
        whole = np.concatenate([start, engine])
        alignment = SimpleNamespace(located=True, corr=0.999, stream_lost_ms=0.0, clock="test", lag_frames=lambda: 0)
        with tempfile.TemporaryDirectory() as folder, patch.object(path_scoring, "WAV_DIR", Path(folder)), \
                patch.object(path_scoring, "load_ur22_segment", return_value=(start_copy, start_copy, SR)), \
                patch.object(path_scoring, "get_ur22_alignment", return_value=alignment):
            np.repeat(whole.astype("<f4"), 2).tofile(Path(folder) / "take.f32raw")
            offset = 20.0 * np.log10(0.5)
            return path_scoring.score_ur22_recording("take", {
                "ur22_level_offset": offset, "ur22_noise_floor_db": -99.0, "ur22_noise_floor_l_db": -99.0, "ur22_noise_floor_r_db": -99.0})

    def test_edges_cost_nothing_thirty_clicks_do_and_a_single_one_is_said(self):
        engine = edges()
        clean = over_the_loop(engine)
        good = self.judge(engine, clean)
        self.assertEqual((good["score"], good["ur22_clicks"]), (10.0, 0), good["detail"])
        one, thirty = clean.copy(), clean.copy()
        one[70000] += 0.003
        thirty[6000 + 4000 * np.arange(30)] += 0.003
        found = self.judge(engine, one)
        self.assertEqual(found["score"], 10.0, found["detail"])
        self.assertIn(found["ur22_clicks"], (1, 2))  # the detector may count one twice
        self.assertIn("the engine did not make", found["detail"])
        found = self.judge(engine, thirty)
        self.assertEqual(found["score"], 5.0, found["detail"])
        self.assertGreaterEqual(found["ur22_clicks"], 30)

    def test_a_lost_block_is_called_a_dropout(self):
        engine = edges(hz=97.0) + 0.01 * np.random.default_rng(7).standard_normal(3 * SR)
        short = np.concatenate([np.delete(engine, slice(SR, SR + 128)), np.zeros(128)])
        found = self.judge(engine, over_the_loop(short))
        self.assertLessEqual(found["score"], 5.0)
        self.assertIn("a dropout: from somewhere on the copy goes on 128 samples early", found["detail"])


if __name__ == "__main__":
    unittest.main()
