#!/usr/bin/env python3
"""The measures of the wavetable morph suite, on tones made from its own model and from the table as it was.

Run: python3 -m unittest test_wt_morph_suite
"""
import contextlib
import io
import json
import unittest
from types import SimpleNamespace
from unittest import mock

import numpy as np

from audio_ears.core.take_events import TakeTimingError
from audio_ears.suites import wt_morph as W

SR = 48000
HZ = W.note_hz(W.NOTE)


def tone(sizes_at_place, gain=0.2, early=0.0):
    """A recording as the suite makes it: the position goes through its places while a note is held.
    `early`: the part of the time by which the engine fell behind the clock (its places lie earlier)."""
    total = int((W.LEAD_S + W.PLACES * W.PLACE_S + 0.2) * SR)
    t = np.arange(total) / SR
    out = np.zeros(total)
    for place in range(W.PLACES):
        sizes = sizes_at_place(place)
        start = int((W.LEAD_S + place * W.PLACE_S) * (1.0 - early) * SR)
        end = int((W.LEAD_S + (place + 1) * W.PLACE_S) * (1.0 - early) * SR)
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


def marks(places, early=0.0, **other):
    """What the engine writes beside the recording: the end of key `place` where each begins, then those of the keys
    `places` + `place`, each sent before the control moved there."""
    ends = [{"kind": "note_off", "note": first + place, "velocity": 0,
             "frame": int((W.LEAD_S + place * W.PLACE_S) * (1.0 - early) * SR)} for first in (0, places) for place in range(places)]
    return {"sample_rate": SR, "lag_frames": 64, "dropped": 0, "events": ends, **other}


class PlacesOfTheEngine(unittest.TestCase):
    SECONDS = W.LEAD_S + W.PLACES * W.PLACE_S + 0.2

    def test_a_sound_without_fault_passes_where_the_engine_fell_behind_the_clock(self):
        # 5 % of the time lost: the last place begins 0.32 s before the clock of the suite says so.
        behind = tone(lambda place: W.model("travel", place), early=0.05)
        starts = W.places_of("wtm_travel", marks(W.PLACES, early=0.05), W.PLACES, self.SECONDS)
        self.assertAlmostEqual(starts[-1] - W.planned(W.PLACES)[-1], -0.32, places=3)
        for result in W.judge_way("travel", behind, SR, HZ, starts):
            self.assertEqual(result["objective_score"], 10, result)
        by_the_clock = by_name(W.judge_way("travel", behind, SR, HZ))
        self.assertLess(by_the_clock["Travel-Spectrum"]["objective_score"], 8, by_the_clock)

    def test_a_wrong_sound_fails_at_the_places_of_the_engine_too(self):
        faded = tone(lambda place: W.model("fade", place), early=0.05)
        starts = W.places_of("wtm_travel", marks(W.PLACES, early=0.05), W.PLACES, self.SECONDS)
        self.assertLess(by_name(W.judge_way("travel", faded, SR, HZ, starts))["Travel-Spectrum"]["objective_score"], 8)

    def test_without_the_file_the_clock_of_the_suite_counts(self):
        self.assertEqual(W.places_of("wtm_fade", None, W.PLACES, self.SECONDS), W.planned(W.PLACES))

    def test_a_recording_whose_places_are_not_known_is_no_measurement(self):
        lost = marks(W.PLACES); del lost["events"][7]
        unmoved = marks(W.PLACES); del unmoved["events"][W.PLACES + 9]
        short = marks(W.PLACES); short["events"][5]["frame"] += int(0.1 * SR)
        for events, why in ((lost, r"\[7\]"), (unmoved, r"\[9\]"), (short, "place 5 lasts 300 ms"), (marks(W.PLACES, dropped=2), "dropped 2")):
            with self.assertRaisesRegex(TakeTimingError, why):
                W.places_of("wtm_fade", events, W.PLACES, self.SECONDS)
        with self.assertRaisesRegex(TakeTimingError, "place 15 lasts"):
            W.places_of("wtm_fade", marks(W.PLACES), W.PLACES, W.planned(W.PLACES)[-1] + 0.3)

    def test_a_window_that_reaches_into_the_next_move_is_no_measurement(self):
        """Through the window every mark waits for the engine's answer: all 60 ms late, they lie 400 ms apart as they
        should, and the last 10 ms of each window hold the next place."""
        late = marks(W.PLACES)
        for event in late["events"][:W.PLACES]:
            event["frame"] += int(0.06 * SR)
        with self.assertRaisesRegex(TakeTimingError, "place 0 lasts 340 ms"):
            W.places_of("wtm_fade", late, W.PLACES, self.SECONDS)
        in_time = marks(W.PLACES)
        for event in in_time["events"][:W.PLACES]:
            event["frame"] += int(0.04 * SR)
        self.assertAlmostEqual(W.places_of("wtm_fade", in_time, W.PLACES, self.SECONDS)[3], W.planned(W.PLACES)[3] + 0.04, places=3)

    def test_a_control_that_takes_too_long_is_no_measurement_and_the_log_says_what_each_place_lasted(self):
        def slow(seconds):
            events = marks(W.PLACES)
            events["events"][3]["frame"] += int(seconds * SR)
            for event in (*events["events"][4:W.PLACES], *events["events"][W.PLACES + 4:]):
                event["frame"] += int(0.3 * SR)  # the places after it still last long enough
            return events
        said = io.StringIO()
        with contextlib.redirect_stdout(said):
            W.places_of("wtm_fade", slow(0.19), W.PLACES, self.SECONDS + 0.3)
        self.assertIn("ms until the engine held each place: 0 0 0 190 0 ", said.getvalue())
        self.assertIn("ms each place lasted from there:     400 400 400 510 400 ", said.getvalue())
        with self.assertRaisesRegex(TakeTimingError, "held place 3 only after 210 ms, 200 ms are allowed"):
            W.places_of("wtm_fade", slow(0.21), W.PLACES, self.SECONDS + 0.3)


class Recorded(unittest.TestCase):
    def record(self, events, holds=lambda number, value, near: True):
        sent = []
        adapter = mock.Mock()
        adapter.set_param.side_effect = lambda number, value: sent.append(("set", number, value))
        adapter.ws_send.side_effect = lambda text: sent.append(("end", json.loads(text)))
        adapter.engine_holds.side_effect = holds
        silence = np.zeros(int((W.LEAD_S + W.USER_PLACES * W.PLACE_S + 0.2) * SR))
        W._STARTS.clear()
        W._UNKNOWN.clear()
        self.addCleanup(W._UNKNOWN.clear)
        self.addCleanup(W._STARTS.clear)
        with mock.patch.object(W, "record_raw", return_value="a.raw"), \
                mock.patch.object(W, "load_capture", return_value=(silence, silence, SR)), \
                mock.patch.object(W.take_events, "fetch", return_value=events), \
                mock.patch.object(W.time, "sleep"):
            W.record_places(adapter, W.USER_RECORDING, W.USER_PLACES)
        return sent

    def test_each_place_is_set_and_then_marked_and_the_marks_are_read(self):
        sent = self.record(marks(W.USER_PLACES, early=0.02))
        expected = []
        for place in range(W.USER_PLACES):
            expected += [("end", {"cmd": "note_off", "id": W.USER_PLACES + place}), ("set", W.PARAM_FRAME, place / (W.USER_PLACES - 1)),
                         ("end", {"cmd": "note_off", "id": place})]
        self.assertEqual(sent, expected)
        self.assertAlmostEqual(W._STARTS[W.USER_RECORDING][0], W.LEAD_S * 0.98, places=3)
        self.assertNotIn(W.NOTE, range(2 * W.PLACES))

    def test_a_place_the_engine_does_not_hold_gets_no_mark(self):
        sent = self.record(marks(W.USER_PLACES), holds=lambda number, value, near: value != 0.5)
        self.assertEqual([what["id"] for kind, what, *_ in sent if kind == "end" and what["id"] < W.USER_PLACES], [0, 1, 3, 4])

    def test_the_next_move_comes_a_whole_place_after_the_engine_held_the_last(self):
        """Through the window the engine's word came 52 ms after each move, once 144 ms, and the next move by the
        clock: the place was 348 ms long, or 256, and its window ends after 350."""
        now, takes = [100.0], iter([0.021, 0.052, 0.144, 0.2, 0.052])
        moves, held, asked = [], [], []

        def passes(seconds):
            now[0] += seconds

        def holds(number, value, near):
            passes(next(takes))
            return True
        adapter = mock.Mock()
        adapter.engine_holds.side_effect = holds
        adapter.ws_send.side_effect = lambda text: (held if json.loads(text)["id"] < W.USER_PLACES else moves).append(now[0])
        silence = np.zeros(SR)
        self.addCleanup(W._UNKNOWN.clear)
        self.addCleanup(W._STARTS.clear)
        with mock.patch.object(W, "record_raw", side_effect=lambda send, name, seconds: asked.append(seconds) or "a.raw"), \
                mock.patch.object(W, "load_capture", return_value=(silence, silence, SR)), \
                mock.patch.object(W.take_events, "fetch", return_value=None), \
                mock.patch.object(W, "time", SimpleNamespace(time=lambda: now[0], sleep=passes)):
            W.record_places(adapter, W.USER_RECORDING, W.USER_PLACES)
        begun = moves[0] - W.LEAD_S
        for place in range(1, W.USER_PLACES):
            self.assertAlmostEqual(moves[place] - held[place - 1], W.PLACE_S, places=6)
        # The slowest take that still counts has its last window in the recording.
        self.assertGreaterEqual(asked[0], held[-1] - begun + W.WINDOW[1])
        self.assertGreaterEqual(W.recorded_s(W.PLACES), W.LEAD_S + W.PLACES * W.ARRIVES_S + (W.PLACES - 1) * W.PLACE_S + W.WINDOW[1])
        # Without the engine's file the places are where the suite saw them held, not evenly spaced.
        for start, at in zip(W._STARTS[W.USER_RECORDING], held):
            self.assertAlmostEqual(start, at - begun, places=6)

    def test_places_that_are_not_known_count_as_not_passed_and_say_so(self):
        lost = marks(W.USER_PLACES); del lost["events"][2]
        self.record(lost)
        sound = np.ones(SR)
        result = by_name(W.judge(lambda recording: (sound, sound, SR) if recording == W.USER_RECORDING else None))["User-Travel"]
        self.assertFalse(result["passed"])
        self.assertEqual(result["objective_score"], 0)
        self.assertRegex(result["detail"], r"^NOT MEASURED: .*\[2\]")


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
