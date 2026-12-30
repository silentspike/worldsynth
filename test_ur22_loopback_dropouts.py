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
from scipy.signal import butter, iirnotch, sosfilt

from audio_ears.analyzers.objective import detect_clicks
from audio_ears.core import path_scoring
from audio_ears.core.path_scoring import (
    clicks_by_side, clicks_of_the_loop, dropouts_the_loopback_adds, laid_over, only_sounding, samples_lost_between, sounding_frames,
    what_the_loop_adds,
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


def stepping():
    """A note at 110 Hz that steps between two waves: moved by a period (436 samples) the wave fits and the steps do not."""
    n = np.arange(3 * SR)
    return 0.2 * np.sin(2 * np.pi * 110.0 * n / SR) + 0.05 * (0.2 + 0.8 * ((n // (SR // 4)) % 2)) * np.sin(2 * np.pi * 330.0 * n / SR)


def apart(engine, loop, off):
    """Both as if the copy had been cut `off` samples late."""
    n = len(engine) - abs(off)
    return (engine[:n], loop[off:]) if off >= 0 else (engine[-off:], loop[:n])


def rough():
    """A sound that never repeats, in the range the interface hands on as it is."""
    return sosfilt(butter(2, [200.0, 6000.0], "bandpass", fs=SR, output="sos"), 0.3 * np.random.default_rng(7).standard_normal(3 * SR))


def over_the_loop(signal, seed=2, floor_db=-99.0):
    """The converters: a level, a high pass that turns the lows, a cut at the top, and their noise.

    12 Hz: what the interface does is measured at 12.3 Hz, and no two of them are the same to the last tenth.
    """
    out = sosfilt(butter(1, 12.0, "highpass", fs=SR, output="sos"), 0.5 * np.asarray(signal))
    out = sosfilt(butter(4, 21000.0, fs=SR, output="sos"), out)
    return out + 10.0 ** (floor_db / 20.0) * np.random.default_rng(seed).standard_normal(len(out))


def counted(signal):
    """The detector on one recording by itself."""
    return detect_clicks(only_sounding(signal, sounding_frames(signal, SR), SR), SR)["click_count"]


def old_count(engine, loop):
    return max(0, counted(loop) - counted(engine))


class LoopbackClicks(unittest.TestCase):
    def test_the_edges_of_a_wave_are_no_clicks_of_the_loop(self):
        # A note whose edges fall slowly through what the detector takes for a click, and a long soft bass that sets its
        # measure: the interface takes 4 % off the bass, and a hundred edges more of the copy are "clicks".
        soft, bright, level = 0.05 * np.sin(2 * np.pi * 41.2 * np.arange(6 * SR) / SR), edges(), 1.0
        for _ in range(6):  # the edges to 50 medians of the whole, where the detector begins
            engine = np.concatenate([bright * level * np.linspace(1.02, 0.98, len(bright)), soft])
            level = 50.0 * np.median(np.abs(np.diff(engine))) / np.abs(np.diff(bright)).max()
        loop = over_the_loop(engine)
        self.assertGreater(old_count(engine, loop), 50)  # what took five points from a faithful copy
        self.assertEqual(clicks_of_the_loop(engine, loop, SR), 0)

    def test_a_copy_one_period_off_is_laid_over_before_it_is_judged(self):
        engine = stepping()
        loop = over_the_loop(engine)
        for off in (-872, -436, 0, 436, 872):
            with self.subTest(off=off):
                e, u = apart(engine, loop, off)
                self.assertEqual(clicks_of_the_loop(e, u, SR), 0)
                self.assertLess(path_scoring._rms_db(what_the_loop_adds(*laid_over(e, u, SR), SR)[256:-256]), -90.0)

    def test_slow_lows_beside_small_steps_do_not_hide_the_place(self):
        # The interface turns the lows. Compared without that, they outweigh the steps that alone tell the periods of the
        # wave apart: the copy was laid one period off, and had 22 clicks (11 with lows of up to 40 Hz).
        slow = np.random.default_rng(11).standard_normal(3 * SR)
        for hz in (15.0, 40.0):
            low = sosfilt(butter(2, hz, fs=SR, output="sos"), slow)
            engine = stepping() + 0.1 * low / np.abs(low).max()
            late = apart(engine, over_the_loop(engine), 436)
            with self.subTest(hz=hz):
                self.assertEqual(clicks_of_the_loop(*late, SR), 0)
                # By itself: the question to the places beside would catch it as well, and so would the second look.
                with patch.object(path_scoring, "UR22_NEIGHBOURS", 0), patch.object(path_scoring, "UR22_CLICK_DB", 0.0), \
                        patch.object(path_scoring, "_through_the_high_pass", lambda signal, sr: np.asarray(signal, dtype=float)):
                    self.assertGreater(clicks_of_the_loop(*late, SR), 5)

    def test_a_step_in_the_copy_is_not_laid_over_away(self):
        # What only the copy has stays, wherever the two are laid: a level that jumps by a hundredth, a value that jumps
        # by 50 dB under full scale, and a period that is missing from the middle on, which the wave itself does not show.
        engine = stepping()
        loop = over_the_loop(engine)
        middle = int(1.4 * SR)  # inside a stretch without a step of the engine
        louder, higher = loop.copy(), loop.copy()
        louder[middle + 100:] *= 1.01
        higher[middle:] += 10.0 ** (-50.0 / 20.0)
        shorter = np.concatenate([loop[:middle], loop[middle + 436:], loop[-436:]])
        for name, broken in (("louder", louder), ("higher", higher), ("shorter", shorter)):
            for off in (-436, 0, 436):
                with self.subTest(name, off=off):
                    self.assertGreaterEqual(clicks_of_the_loop(*apart(engine, broken, off), SR), 1)

    def test_a_wide_sound_through_two_sides_of_different_level_leaves_nothing(self):
        # Something of its own on each side, and an interface whose right side is 0.2 dB lower.
        engine = 0.1 * np.random.default_rng(5).standard_normal((2, 3 * SR))
        loop = np.stack([over_the_loop(engine[0], seed=2), 10.0 ** (-0.2 / 20.0) * over_the_loop(engine[1], seed=3)])
        mean = what_the_loop_adds(engine.mean(axis=0), loop.mean(axis=0), SR)[256:-256]
        sides = np.mean([what_the_loop_adds(e, u, SR)[256:-256] for e, u in zip(engine, loop)], axis=0)
        self.assertGreater(path_scoring._rms_db(mean), -75.0)
        self.assertLess(path_scoring._rms_db(sides), -90.0)
        self.assertEqual(clicks_of_the_loop(engine, loop, SR), 0)

    def test_two_sides_with_edges_of_their_own_are_judged_each_by_itself(self):
        # Another saw on each side, the right one 0.2 dB lower: what the mean leaves of them has their edges.
        engine = np.stack([edges(55.0, partials=360), edges(82.4, partials=240)])
        loop = np.stack([over_the_loop(engine[0], seed=2), 10.0 ** (-0.2 / 20.0) * over_the_loop(engine[1], seed=3)])
        self.assertGreater(clicks_of_the_loop(engine.mean(axis=0), loop.mean(axis=0), SR), 100)
        self.assertEqual(clicks_of_the_loop(engine, loop, SR), 0)
        loop[:, [30000, 70000, 110000]] += 10.0 ** (-50.0 / 20.0)
        self.assertEqual(clicks_of_the_loop(engine, loop, SR), 3)

    def test_a_click_on_one_side_or_upside_down_on_the_other_is_found(self):
        engine = np.stack([edges(110.0), edges(164.8)])
        loop = np.stack([over_the_loop(engine[0], seed=2), over_the_loop(engine[1], seed=3)])
        self.assertEqual(clicks_by_side(engine, loop, SR), [0, 0])
        click = np.zeros(engine.shape[1])
        click[np.linspace(3000, engine.shape[1] - 3000, 30).astype(int)] = 10.0 ** (-60.0 / 20.0)
        for name, sides, found in (("left", [1, 0], [30, 0]), ("right", [0, 1], [0, 30]), ("upside down", [1, -1], [30, 30])):
            with self.subTest(name):
                struck = loop + np.outer(sides, click)
                self.assertEqual(clicks_by_side(engine, struck, SR), found)
                self.assertEqual(clicks_of_the_loop(engine, struck, SR), 30)

    def test_too_short_to_look_is_said_and_not_passed(self):
        engine = edges()[:9000]
        with self.assertRaisesRegex(ValueError, "samples laid over each other are too few"):
            clicks_of_the_loop(engine, over_the_loop(engine), SR)

    def test_a_high_pass_of_two_corners_leaves_no_step_where_a_note_ends(self):
        # The interface's is not the one capacitor we take out. What of it lasts longer than the filter reaches was cut
        # off there: a step 256 samples before and after the end of each note.
        n = np.arange(3 * SR)
        engine = np.zeros(len(n))
        for on in range(0, len(n), int(0.3 * SR)):
            here = slice(on, on + int(0.15 * SR))
            engine[here] = 0.2 * np.sin(2 * np.pi * 110.0 * (n[here] - on) / SR) * np.minimum(1.0, (here.stop - n[here]) / 50.0)
        loop = sosfilt(butter(1, 3.0, "highpass", fs=SR, output="sos"), over_the_loop(engine))
        self.assertEqual(clicks_of_the_loop(engine, loop, SR), 0)
        with patch.object(path_scoring, "UR22_LOWS_HZ", ()), patch.object(path_scoring, "UR22_NEIGHBOURS", 0):
            self.assertGreater(clicks_of_the_loop(engine, loop, SR), 20)
        loop[[4000, 47000, 105000]] += 10.0 ** (-60.0 / 20.0)
        self.assertEqual(clicks_of_the_loop(engine, loop, SR), 3)

    def test_a_chord_that_stands_still_is_laid_by_its_beginning(self):
        # Four sines from 0.07 s on, others before: over the middle a place 4096 samples on fits as well as the right one.
        t = np.arange(2 * SR) / SR
        held, before = ((0.05 * np.sin(2 * np.pi * np.outer(hz, t))).sum(axis=0) for hz in ((261.6, 784.0, 1046.5, 1318.5), (261.6, 329.6, 392.0, 523.3)))
        into = np.clip((t - 0.07) / 0.003, 0.0, 1.0)
        engine = before * (1.0 - into) + held * into
        loop = over_the_loop(engine)
        for late in (0, 3000, -3000):
            with self.subTest(late=late):
                e, u = (engine[: len(engine) - late], loop[late:]) if late >= 0 else (engine[-late:], loop[:late])
                self.assertLess(abs(path_scoring.moved_against(e, u, SR) + late), 200)
                self.assertEqual(clicks_of_the_loop(e, u, SR), 0)

    def test_short_bursts_are_counted_once_each(self):
        # Twelve bursts of half a millisecond, 70 dB under full scale. The search for the beginnings of notes, which the
        # detector has for recordings, finds more of them than there are.
        engine = stepping()
        loop = over_the_loop(engine)
        for at in range(20000, 120000, 9000):
            loop[at: at + 24] += 10.0 ** (-70.0 / 20.0) * np.random.default_rng(at).choice([-1.0, 1.0], 24)
        self.assertGreater(detect_clicks(what_the_loop_adds(engine, loop, SR)[256:-256], SR)["click_count"], 12)
        self.assertEqual(clicks_of_the_loop(engine, loop, SR), 12)

    def test_without_the_switch_the_detector_is_what_it_was(self):
        # Every other check of a recording calls it without the switch and has the beginnings of notes looked for. What
        # the switch leaves out is that search alone.
        engine = stepping()
        loop = over_the_loop(engine)
        for at in range(20000, 120000, 9000):
            loop[at: at + 24] += 10.0 ** (-70.0 / 20.0) * np.random.default_rng(at).choice([-1.0, 1.0], 24)
        rest = what_the_loop_adds(engine, loop, SR)[256:-256]
        found, asked, without = detect_clicks(rest, SR), detect_clicks(rest, SR, notes=True), detect_clicks(rest, SR, notes=False)
        self.assertEqual(found, asked)
        self.assertIn("onset_unexpected", [click["type"] for click in found["clicks"]])
        self.assertEqual(without["clicks"], [click for click in found["clicks"] if click["type"] != "onset_unexpected"])

    def test_what_is_there_at_one_place_only_is_no_click(self):
        # As measured on the interface: what the filter could not take along at the place taken is gone half a reach on.
        engine = stepping()
        loop = over_the_loop(engine)
        struck = loop.copy()
        struck[[40000, 70000, 100000]] += 10.0 ** (-50.0 / 20.0)
        place = path_scoring.moved_against(engine, loop, SR)
        at_a_place = path_scoring._left_of_the_copy
        kept = 0.11  # the most that was left of one in 880 takes
        before = []

        def misfit(sent, came, moved, sr, reach):
            left = at_a_place(sent, came, moved, sr, reach)
            left[[55000, 85000, *before]] += 10.0 ** (-50.0 / 20.0) * (1.0 if moved == place else kept)
            return left

        with patch.object(path_scoring, "_left_of_the_copy", misfit):
            self.assertEqual(clicks_of_the_loop(engine, loop, SR), 0)
            self.assertEqual(clicks_of_the_loop(engine, struck, SR), 3)
            before = [39900, 69850, 99800]  # the detector tells of these, and not of the clicks up to 5 ms after them
            self.assertEqual(clicks_of_the_loop(engine, struck, SR), 3)
            before = []
            with patch.object(path_scoring, "UR22_NEIGHBOURS", 0):
                self.assertEqual(clicks_of_the_loop(engine, loop, SR), 2)
                self.assertEqual(clicks_of_the_loop(engine, struck, SR), 5)

    def test_a_click_that_a_louder_rest_beside_hides_from_the_detector_stays(self):
        # A place beside that fits may leave up to 3 dB more. The detector finds nothing there, and the click is there all
        # the same: asked by the detector, ten of ten were lost in ten takes of a vocoder and of noise.
        engine = stepping()
        struck = over_the_loop(engine)
        height = 90.0 * np.median(np.abs(np.diff(what_the_loop_adds(engine, struck, SR)[256:-256])))
        struck[[40000, 70000, 100000]] += height
        place = path_scoring.moved_against(engine, struck, SR)
        at_a_place, noise = path_scoring._left_of_the_copy, 10.0 ** (-99.0 / 20.0) * np.random.default_rng(4).standard_normal(3 * SR)

        def louder_beside(sent, came, moved, sr, reach):
            return at_a_place(sent, came, moved, sr, reach) + (0.0 if moved == place else 0.95 * noise)

        with patch.object(path_scoring, "_left_of_the_copy", louder_beside):
            self.assertEqual(clicks_of_the_loop(engine, struck, SR), 3)

    def test_a_click_at_either_end_counts(self):
        # Laid further on, the first samples are in the part that says nothing; the places on the other side look at them.
        engine = np.pad(stepping(), (0, 600))
        loop = over_the_loop(engine)
        for at in (300, 140000):
            with self.subTest(at=at):
                struck = loop.copy()
                struck[at] += 10.0 ** (-50.0 / 20.0)
                self.assertEqual(clicks_of_the_loop(engine, struck, SR), 1)

    def test_clicks_in_a_sound_with_rests_are_the_same_ones_beside(self):
        # The rests are cut out before the detector, and laid elsewhere other samples are cut out.
        engine = gated()
        struck = over_the_loop(engine)
        struck[[int((i * 0.25 + 0.03) * SR) for i in range(2, 9)]] += 10.0 ** (-50.0 / 20.0)
        self.assertEqual(clicks_of_the_loop(engine, struck, SR), 7)

    def test_a_place_beside_has_a_say_only_where_it_fits_and_looks(self):
        at, n = 30000, 40000
        noise = np.random.default_rng(6).standard_normal(n)

        def told(height, level, until):
            """One click at the place taken, and what the places beside say of it: how high, over which noise, looking how far."""
            here, beside = noise.copy(), level * noise
            here[at] += 100.0
            beside[at] += height
            beside[until:] = np.nan
            with patch.object(path_scoring, "_left_of_the_copy", lambda *_: beside):
                return path_scoring._there_beside_as_well([at], here, np.zeros(n), np.zeros(n), 0, SR)

        for what, height, level, until, stays in (
                ("there as well", 100.0, 1.0, n, True), ("half of it", 60.0, 1.0, n, True), ("a tenth of it", 10.0, 1.0, n, False),
                ("not there", 0.0, 1.0, n, False), ("fits worse", 0.0, 2.0, n, True), ("nobody looks there", 100.0, 1.0, at - 100, False)):
            with self.subTest(what):
                self.assertEqual(told(height, level, until), [at] if stays else [])

    def test_a_sound_against_itself_on_the_two_sides_is_laid_over_as_well(self):
        engine = np.stack([stepping(), -stepping()])
        loop = np.stack([over_the_loop(side) for side in engine])
        self.assertEqual(clicks_of_the_loop(engine[:, 436:], loop[:, :-436], SR), 0)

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
        np.testing.assert_array_equal(what_the_loop_adds(np.zeros(SR), loop, SR), loop)

    def test_a_sound_without_rests_is_left_as_it_is(self):
        tone = 0.2 * np.sin(2 * np.pi * 440.0 * np.arange(SR) / SR)
        self.assertIs(only_sounding(tone, sounding_frames(tone, SR), SR), tone)


class LostBlocks(unittest.TestCase):
    def test_a_block_that_went_missing_is_named_with_its_side(self):
        engine = edges(hz=97.0) + rough()
        for sign, moved in ((1, -128), (-1, 128)):
            with self.subTest(moved=moved):
                a, b = np.delete(engine, slice(SR, SR + 128)), engine
                copy, own = (a, b) if sign > 0 else (b, a)
                self.assertEqual(samples_lost_between(own, over_the_loop(copy), SR), (moved, True))

    def test_how_much_a_wave_that_repeats_has_lost_is_not_claimed(self):
        engine = edges(hz=220.0)  # a turn is 218 samples: 128 too few lie as near as 90 too many
        moved, sure = samples_lost_between(engine, over_the_loop(np.delete(engine, slice(SR, SR + 128))), SR)
        self.assertNotEqual(moved, 0)
        self.assertFalse(sure)

    def test_a_whole_copy_and_another_sound_have_lost_none(self):
        engine = edges(hz=97.0)
        self.assertEqual(samples_lost_between(engine, over_the_loop(engine), SR)[0], 0)
        self.assertEqual(samples_lost_between(engine, np.random.default_rng(8).standard_normal(len(engine)), SR)[0], 0)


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

    def test_edges_cost_nothing_and_one_click_does(self):
        engine = edges()
        clean = over_the_loop(engine)
        good = self.judge(engine, clean)
        self.assertEqual((good["score"], good["ur22_clicks"]), (10.0, 0), good["detail"])
        one, thirty = clean.copy(), clean.copy()
        one[70000] += 0.003
        thirty[6000 + 4000 * np.arange(30)] += 0.003
        found = self.judge(engine, one)
        self.assertEqual(found["score"], 7.0, found["detail"])
        self.assertIn(found["ur22_clicks"], (1, 2))  # the detector may count one twice
        self.assertIn("the engine did not make", found["detail"])
        found = self.judge(engine, thirty)
        self.assertEqual(found["score"], 5.0, found["detail"])
        self.assertGreaterEqual(found["ur22_clicks"], 30)

    def test_a_copy_too_loud_to_hear_a_click_in_is_said_and_not_passed(self):
        engine = edges()
        clean = over_the_loop(engine)
        clicks, noise = np.zeros(len(clean)), np.random.default_rng(5).standard_normal(len(clean))
        clicks[6000 + 12000 * np.arange(10)] = 10.0 ** (-50.0 / 20.0)
        # 50 times the median step of white noise is 33.6 dB over its level: -52.4 and -46.4 dBFS here.
        for level, from_db in ((5e-5, -52.4), (1e-4, -46.4)):
            with self.subTest(level=level):
                heard = from_db < -50.0
                found = self.judge(engine, clean + level * noise)
                self.assertAlmostEqual(found["click_seen_from_db"], from_db, delta=0.6)
                self.assertEqual((found["score"], found["ur22_clicks"]), (10.0 if heard else 5.0, 0), found["detail"])
                self.assertEqual("clicks not checkable" in found["detail"], not heard, found["detail"])
                struck = self.judge(engine, clean + level * noise + clicks)
                self.assertEqual(struck["ur22_clicks"] >= 10, heard, struck["detail"])

    def test_a_loop_that_bends_a_tone_at_full_scale_is_looked_at_again(self):
        # The third harmonic 76 dB down, as the interface makes it at full scale: alone it hides a click of -50 dBFS.
        t = np.arange(2 * SR) / SR
        engine = 0.93 * np.sin(2 * np.pi * 4434.9 * t)
        copy = over_the_loop(engine)
        copy -= 4.0 * 10.0 ** (-76.0 / 20.0) * copy.max() * (copy / copy.max()) ** 3
        self.look_again(engine, copy)

    def test_the_second_look_counts_from_half_the_height_it_is_there_for(self):
        # Steps of -58 dBFS are left where a tone at full scale changes for a moment: over the 50 times the median, and
        # no click of -50 dBFS.
        t = np.arange(2 * SR) / SR
        engine = 0.93 * np.sin(2 * np.pi * 4434.9 * t)
        copy = over_the_loop(engine)
        copy -= 4.0 * 10.0 ** (-76.0 / 20.0) * copy.max() * (copy / copy.max()) ** 3
        at = 9000 + 7000 * np.arange(10)
        for height_db, counted in ((-58.0, 0), (-50.0, 10)):
            with self.subTest(height_db=height_db):
                struck = copy.copy()
                struck[at] += 10.0 ** (height_db / 20.0)
                found = self.judge(engine, struck)
                self.assertEqual(found["ur22_clicks"], counted, found["detail"])
                self.assertAlmostEqual(found["click_seen_from_db"], -56.0, delta=0.1)

    def test_a_loop_that_rings_beside_a_whistle_is_looked_at_again(self):
        # A filter that whistles at 20 kHz, a band of 120 Hz that comes in within 0.2 s, and a path with a line of 40 Hz
        # in it: that one rings for longer than the first look reaches.
        t = np.arange(3 * SR) / SR
        slow = [sosfilt(butter(2, 120.0, fs=SR, output="sos"), np.random.default_rng(seed).standard_normal(3 * SR)) for seed in (1, 2)]
        whistle = slow[0] * np.cos(2 * np.pi * 20015.0 * t) - slow[1] * np.sin(2 * np.pi * 20015.0 * t)
        engine = 0.3 * np.minimum(1.0, t / 0.2) * whistle / np.abs(whistle).max()
        copy = over_the_loop(engine)
        self.look_again(engine, 0.95 * copy + 0.05 * sosfilt(np.atleast_2d(np.concatenate(iirnotch(20015.0, 500.0, fs=SR))), copy))

    def look_again(self, engine, copy):
        first = path_scoring._looked_at(np.atleast_2d(engine), np.atleast_2d(copy), 0, SR, path_scoring.UR22_PATH_REACH)
        self.assertGreater(first[1], path_scoring.UR22_CLICK_DB)
        good = self.judge(engine, copy)
        self.assertEqual((good["score"], good["ur22_clicks"]), (10.0, 0), good["detail"])
        self.assertLess(good["click_seen_from_db"], -52.0)
        # On the crests of the wave, where the loop bends it most, and on its way through zero.
        near = 9000 + 7000 * np.arange(10)
        for name, height in (("crest", np.abs(copy)), ("zero", -np.abs(copy))):
            with self.subTest(name):
                struck = copy.copy()
                at = np.array([i + int(np.argmax(height[i: i + 24])) for i in near])
                struck[at] += 10.0 ** (-50.0 / 20.0) * np.where(copy[at] < 0.0, -1.0, 1.0)
                self.assertGreaterEqual(self.judge(engine, struck)["ur22_clicks"], 10)

    def test_a_lost_block_is_called_a_dropout(self):
        engine = edges(hz=97.0) + rough()
        short = np.concatenate([np.delete(engine, slice(SR, SR + 128)), np.zeros(128)])
        found = self.judge(engine, over_the_loop(short))
        self.assertLessEqual(found["score"], 5.0)
        self.assertIn("a dropout: from somewhere on the copy goes on 128 samples early", found["detail"])
        engine = edges(hz=220.0)
        found = self.judge(engine, over_the_loop(np.concatenate([np.delete(engine, slice(SR, SR + 128)), np.zeros(128)])))
        self.assertIn("a dropout: from somewhere on the copy lies elsewhere", found["detail"])


if __name__ == "__main__":
    unittest.main()
