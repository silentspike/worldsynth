#!/usr/bin/env python3
"""The measures of the suite for the order of the effects, on tones made for them,
and the number of an order as the suite, the UI and the engine count it.

Run: python3 -m unittest test_fx_order_suite
"""
import itertools
import json
import subprocess
import tempfile
import unittest
from pathlib import Path

import numpy as np

import ui_bundle
from audio_ears.suites import fx_order as F

ROOT = Path(__file__).parent
UI = ROOT / "ui"
SR = 48000
N = int(F.RECORD_S * SR)
T = np.arange(N) / SR
F1, F2 = F.note_hz(F.FIRST_NOTE), F.note_hz(F.SECOND_NOTE)
# What the engine tells of its order around the number that is none, when it refuses it.
KEPT = (F.order_number(F.REVERB_FIRST), F.order_number(F.REVERB_FIRST))


def two_notes(together: bool) -> np.ndarray:
    """The first note, a pause, the second. `together`: a distortion gets the second note and the ring of the first at once."""
    second_at = F.MOVE_AT_S + F.PAUSE_S
    first = np.sin(2 * np.pi * F1 * T) * np.where(T < F.MOVE_AT_S, 1.0, np.exp(-(T - F.MOVE_AT_S) / 0.4))
    second = np.sin(2 * np.pi * F2 * T) * (T >= second_at)
    if together:
        return 0.3 * np.tanh(4.0 * (0.5 * first + 0.5 * second))
    # Each note distorted by itself, then added (what a room behind the distortion does).
    return 0.3 * (0.5 * np.tanh(4.0 * first) + 0.5 * np.tanh(4.0 * second))


def held(gap: bool = False, cut: bool = False, step_in_echo: bool = False) -> np.ndarray:
    """A held tone. `gap`: gone for a moment as in a change of the order (5 ms out, 12 ms of nothing, 5 ms in)."""
    tone = 0.3 * np.tanh(1.5 * np.sin(2 * np.pi * F1 * T))
    at = F.MOVE_AT_S + 0.004
    if gap:
        down = np.clip((T - at) / 0.005, 0.0, 1.0)
        up = np.clip((T - at - 0.017) / 0.005, 0.0, 1.0)
        tone = tone * np.where(T < at + 0.017, 0.5 + 0.5 * np.cos(np.pi * down), 0.5 - 0.5 * np.cos(np.pi * up))
    if cut:
        # Gone and back from one sample to the next, without a fade.
        tone = tone.copy()
        tone[int(at * SR): int((at + 0.017) * SR)] = 0.0
    if step_in_echo:
        # What a delay does with a step it was given at the change: it plays it back, one delay later.
        tone = tone.copy()
        tone[int((at + 0.010 + F.SWITCH_DELAY_S) * SR):] += 0.06
    return tone


def room_floor(level_db: float, distorted: bool = False) -> np.ndarray:
    """The two notes with something between them that is no distortion of both (what a room leaves there)."""
    rng = np.random.default_rng(3)
    base = two_notes(False) if distorted else 0.3 * 0.5 * (np.sin(2 * np.pi * F1 * T) * np.where(T < F.MOVE_AT_S, 1.0, np.exp(-(T - F.MOVE_AT_S) / 0.4))
                                                        + np.sin(2 * np.pi * F2 * T) * (T >= F.MOVE_AT_S + F.PAUSE_S))
    between = sum(np.sin(2 * np.pi * hz * T + rng.uniform(0, 6.28)) for hz in (2 * F1 - F2, F2 - F1))
    return base + 0.15 * 10.0 ** (level_db / 20.0) * between * (T >= F.MOVE_AT_S)


class Notes(unittest.TestCase):
    def test_a_distortion_that_has_one_note_at_a_time_leaves_nothing_between_them(self):
        result = F.judge_one("Dist-Reverb", two_notes(False), SR)
        self.assertLess(result["between_db"], -60.0)
        self.assertEqual(result["objective_score"], 10, result["detail"])

    def test_a_distortion_that_has_both_makes_tones_between_them(self):
        for name in ("Reverb-Dist", "No-Order"):
            result = F.judge_one(name, two_notes(True), SR)
            self.assertGreater(result["between_db"], -35.0)
            self.assertTrue(result["passed"], result["detail"])

    def test_each_order_fails_on_the_sound_of_the_other(self):
        self.assertFalse(F.judge_one("Dist-Reverb", two_notes(True), SR)["passed"])
        self.assertFalse(F.judge_one("No-Order", two_notes(False), SR)["passed"])
        self.assertFalse(F.judge_one("Reverb-Dist", two_notes(False), SR)["passed"])

    def judged(self, front: bool, behind: bool) -> dict:
        sounds = {"fxo_dist_reverb": two_notes(front), "fxo_reverb_dist": two_notes(behind), "fxo_no_order": two_notes(behind),
                  F.REFERENCE: room_floor(-52.0)}

        def load(recording):
            sound = sounds.get(recording)
            return None if sound is None else (sound, sound, SR)

        return {result["name"]: result for result in F.judge(load, KEPT)}

    def test_the_two_orders_are_told_apart_by_how_far_apart_they_are(self):
        results = self.judged(front=False, behind=True)
        self.assertTrue(results["Dist-Reverb"]["passed"])
        self.assertTrue(results["Reverb-Dist"]["passed"], results["Reverb-Dist"]["detail"])
        self.assertGreater(results["Reverb-Dist"]["apart_db"], F.ORDERS_APART_DB)

    def test_what_the_room_leaves_between_the_notes_is_not_held_against_the_distortion(self):
        # -52 dB lie between the notes with no distortion at all; in front of the room the distortion adds nothing.
        sounds = {"fxo_dist_reverb": room_floor(-52.0, distorted=True), "fxo_reverb_dist": two_notes(True),
                  "fxo_no_order": two_notes(True), F.REFERENCE: room_floor(-52.0)}
        results = {r["name"]: r for r in F.judge(lambda name: None if name not in sounds else (sounds[name], sounds[name], SR), KEPT)}
        self.assertEqual(results["Dist-Reverb"]["objective_score"], 10, results["Dist-Reverb"]["detail"])
        self.assertLess(abs(results["Dist-Reverb"]["above_floor_db"]), 3.0)
        # The reverb in front is held against that order by one rule, asked for or kept: here they lie less than 20 dB apart.
        for name in ("Reverb-Dist", "No-Order"):
            self.assertLess(results[name]["apart_db"], F.ORDERS_APART_DB)
            self.assertFalse(results[name]["passed"], results[name]["detail"])
        # 12 dB more than the room leaves: the distortion had both notes.
        sounds["fxo_dist_reverb"] = room_floor(-40.0, distorted=True)
        results = {r["name"]: r for r in F.judge(lambda name: None if name not in sounds else (sounds[name], sounds[name], SR), KEPT)}
        self.assertFalse(results["Dist-Reverb"]["passed"], results["Dist-Reverb"]["detail"])

    def test_without_the_notes_that_had_no_distortion_there_is_no_verdict_on_what_it_adds(self):
        sounds = {"fxo_dist_reverb": two_notes(False), "fxo_reverb_dist": two_notes(True), "fxo_no_order": two_notes(True)}
        results = {r["name"]: r for r in F.judge(lambda name: None if name not in sounds else (sounds[name], sounds[name], SR), KEPT)}
        front = results["Dist-Reverb"]
        self.assertEqual((front["objective_score"], front["passed"]), (0, False), front["detail"])
        self.assertTrue(front["detail"].startswith(f"no verdict, no recording of: {F.REFERENCE}"), front["detail"])
        # The other order is held against this one, which was recorded.
        for name in ("Reverb-Dist", "No-Order"):
            self.assertTrue(results[name]["passed"], results[name]["detail"])

    def test_an_engine_that_knows_one_order_only_fails(self):
        # The same sound whatever is asked for.
        results = self.judged(front=True, behind=True)
        self.assertFalse(results["Dist-Reverb"]["passed"])
        self.assertFalse(results["Reverb-Dist"]["passed"], results["Reverb-Dist"]["detail"])
        self.assertIn("the order is not heard", results["Reverb-Dist"]["detail"])
        results = self.judged(front=False, behind=False)
        self.assertFalse(results["Reverb-Dist"]["passed"])


class Switch(unittest.TestCase):
    def test_gone_for_a_moment_and_back_without_a_click_passes(self):
        result = F.judge_one("Switch-Heard", held(gap=True), SR)
        self.assertEqual(result["objective_score"], 10, result["detail"])
        self.assertLess(result["lowest"], 0.01)

    def test_a_change_that_is_not_silent_fails(self):
        result = F.judge_one("Switch-Heard", held(), SR)
        self.assertFalse(result["passed"], result["detail"])

    def test_a_click_at_the_change_fails(self):
        result = F.judge_one("Switch-Heard", held(cut=True), SR)
        self.assertFalse(result["passed"], result["detail"])
        self.assertGreater(result["bend_change"], 1.6)

    def test_a_step_the_delay_plays_back_fails(self):
        result = F.judge_one("Switch-Heard", held(gap=True, step_in_echo=True), SR)
        self.assertFalse(result["passed"], result["detail"])
        self.assertGreater(result["bend_echo"], 1.6)
        self.assertLess(result["bend_change"], 1.1)

    def test_nothing_heard_means_no_dip(self):
        self.assertEqual(F.judge_one("Switch-Unheard", held(), SR)["objective_score"], 10)
        dipped = F.judge_one("Switch-Unheard", held(gap=True), SR)
        self.assertFalse(dipped["passed"], dipped["detail"])


class Silence(unittest.TestCase):
    def test_no_tone_is_no_pass(self):
        for name in F.TESTS:
            self.assertFalse(F.judge_one(name, np.zeros(N), SR)["passed"])


SCRIPT = r"""
const f = require(process.argv[2]);
const numbers = [];
for (let n = 0; n < f.FX_ORDERS; n++) numbers.push(f.fxOrderOf(n));
const back = numbers.map((order) => f.fxOrderNumber(order));
const odd = [NaN, Infinity, -Infinity, -1, -0.5, -0.4, 1.4, 40319.4, 40319.5, 40320, 50000].map((v) => f.fxOrderOf(v));
console.log(JSON.stringify({ count: f.FX_ORDERS, numbers, back, odd }));
"""


class Number(unittest.TestCase):
    """One number names the whole order. The suite, the UI and the engine have to count alike."""

    def test_the_orders_are_counted_as_a_dictionary_lists_them(self):
        self.assertEqual(F.order_number(F.FIXED), 0)
        self.assertEqual(F.order_number((0, 1, 2, 3, 4, 5, 7, 6)), 1)  # as in the engine's test
        self.assertEqual(F.order_number((7, 6, 5, 4, 3, 2, 1, 0)), F.FX_ORDERS - 1)
        for number, order in enumerate(itertools.permutations(range(8))):
            self.assertEqual(F.order_number(order), number)
        with self.assertRaises(ValueError):
            F.order_number((0, 1, 2, 3, 4, 5, 6, 6))
        # The vocoder (WP-451) is kind 0: the orders of the seven before it, the
        # vocoder first, keep their numbers (0 to 5039).
        for number, order in enumerate(itertools.permutations(range(1, 8))):
            self.assertEqual(F.order_number((0,) + order), number)

    def test_the_ui_counts_as_the_suite_does(self):
        with tempfile.TemporaryDirectory() as tmp:
            bundle = Path(tmp) / "fxOrder.cjs"
            ui_bundle.bundle("src/lib/utils/fxOrder.ts", bundle)
            script = Path(tmp) / "run.cjs"
            script.write_text(SCRIPT)
            out = json.loads(subprocess.run(["node", str(script), str(bundle)], check=True, capture_output=True, text=True).stdout)
        self.assertEqual(out["count"], F.FX_ORDERS)
        orders = [list(order) for order in itertools.permutations(range(8))]
        self.assertEqual(out["numbers"], orders)
        self.assertEqual(out["back"], list(range(F.FX_ORDERS)))
        fixed, last = orders[0], orders[-1]
        # What is no number of an order is the order that was fixed; a number between two is the nearer one.
        self.assertEqual(out["odd"], [fixed, fixed, fixed, fixed, fixed, fixed, orders[1], last, fixed, fixed, fixed])


if __name__ == "__main__":
    unittest.main()
