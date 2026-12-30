#!/usr/bin/env python3
"""The arpeggiator suite judges a model of the arpeggiator right, and wrong ones wrong.

Run: python3 -m unittest test_arp_suite
"""
import unittest
from unittest import mock

import numpy as np

from audio_ears.suites import arp

SR = 48000
BLOCK = 128


def drawn(steps, probability=1.0, state=0x12345678, random=False):
    """The chance of src/dsp/arpeggiator.zig: whether each step plays, and the state the random order draws its key from."""
    def after(state):
        state ^= (state << 13) & 0xFFFFFFFF
        state ^= state >> 17
        return state ^ (state << 5) & 0xFFFFFFFF

    out = []
    for _ in range(steps):
        if probability < 1.0:
            state = after(state)
        out.append((probability >= 1.0 or (state >> 1) / 2 ** 31 < probability, state))
        if random:
            state = after(state)
    return out


def played(spec, tempo=arp.BPM, order=None, as_chord=False, seconds=None, offset_s=0.137, plays=None):
    """What an arpeggiator with these settings puts out: a sine per note, begun and ended on blocks of the engine."""
    settings = {**arp.DEFAULTS, **spec["set"]}
    seconds = seconds or spec.get("seconds", arp.RECORD_S) + 0.2
    out = np.zeros(int(seconds * SR))
    t = np.arange(len(out)) / SR
    if settings["on"] < 0.5 or as_chord:
        for note in arp.CHORD:
            out += 0.2 * np.sin(2 * np.pi * arp.note_hz(note) * t)
        return out
    if settings["chance"] <= 0.0:
        return out
    beat_s = 60.0 / tempo
    step_s = arp.STEP_BEATS[round(settings["rate"] * 6)] * beat_s
    ratchets = 1 + round(settings["ratchet"] * 3)
    octaves = max(1, round(settings["octaves"] * 3))
    mode = round(settings["mode"] * 3)
    notes = [n + 12 * o for o in range(octaves) for n in arp.CHORD]
    if order is None:
        if mode == arp.DOWN:
            order = notes[::-1]
        elif mode == arp.UP_DOWN:
            order = notes + notes[-2:0:-1]
        elif mode == arp.RANDOM:
            order = [notes[state % len(notes)] for _, state in drawn(100, random=True)]
        else:
            order = notes
    if plays is None:
        plays = [step for step, _ in drawn(100, settings["chance"])]
    at = -offset_s  # the recording starts somewhere inside the pattern
    step = 0
    phase = 0.0
    while at < seconds:
        length = step_s * (1 + 0.5 * settings["swing"] if step % 2 == 0 else 1 - 0.5 * settings["swing"])
        note = order[step % len(order)]
        for sub in range(ratchets if plays[step % len(plays)] else 0):
            begins = at + sub * length / ratchets
            ends = begins + settings["gate"] * length / ratchets
            # Notes begin and end at the start of a block.
            a = int(np.ceil(max(begins, 0.0) * SR / BLOCK)) * BLOCK
            b = int(np.ceil(max(ends, 0.0) * SR / BLOCK)) * BLOCK
            if b > a and a < len(out):
                b = min(b, len(out))
                n = np.arange(b - a)
                env = np.minimum(1.0, n / 48.0) * np.minimum(1.0, (b - a - n) / 48.0)  # 1 ms in and out
                out[a:b] += 0.2 * env * np.sin(2 * np.pi * arp.note_hz(note) * n / SR + phase)
        at += length
        step += 1
    return out


class ArpSuiteJudgement(unittest.TestCase):
    def test_a_right_arpeggiator_passes_every_test(self):
        for name, spec in arp.TESTS.items():
            result = arp.judge_one(name, played(spec), SR)
            self.assertTrue(result["passed"], f"{name}: {result['detail']}")
            self.assertGreaterEqual(result["objective_score"], 9, f"{name}: {result['detail']}")

    def test_wherever_the_recording_starts(self):
        for offset in (0.0, 0.031, 0.2, 0.249):
            result = arp.judge_one("Swing", played(arp.TESTS["Swing"], offset_s=offset), SR)
            self.assertTrue(result["passed"], f"offset {offset}: {result['detail']}")

    def test_a_wrong_order_fails(self):
        result = arp.judge_one("Up", played(arp.TESTS["Up"], order=[60, 67, 64]), SR)
        self.assertFalse(result["passed"])
        self.assertEqual(result["objective_score"], 0)

    def test_a_wrong_tempo_fails(self):
        result = arp.judge_one("Up", played(arp.TESTS["Up"], tempo=114.0), SR)
        self.assertFalse(result["passed"], result["detail"])

    def test_a_chord_where_a_pattern_should_be_fails(self):
        result = arp.judge_one("Up", played(arp.TESTS["Up"], as_chord=True), SR)
        self.assertFalse(result["passed"])

    def test_a_pattern_where_the_chord_should_be_fails(self):
        result = arp.judge_one("Off-Chord", played(arp.TESTS["Up"]), SR)
        self.assertFalse(result["passed"], result["detail"])

    def test_sound_where_silence_should_be_fails(self):
        result = arp.judge_one("Chance-0", played(arp.TESTS["Up"]), SR)
        self.assertFalse(result["passed"])

    def test_no_ratchets_where_three_should_be_fails(self):
        result = arp.judge_one("Ratchet-3", played(arp.TESTS["Up"]), SR)
        self.assertFalse(result["passed"], result["detail"])

    def test_a_long_gate_where_a_short_one_should_be_fails(self):
        result = arp.judge_one("Gate-Short", played(arp.TESTS["Up"]), SR)
        self.assertFalse(result["passed"], result["detail"])

    def test_chance_is_heard_wherever_its_sequence_stands(self):
        for start in (0x9E3779B9, 0xDEADBEEF, 7):
            order = [arp.CHORD[state % 3] for _, state in drawn(100, state=start, random=True)]
            plays = [play for play, _ in drawn(100, 0.5, state=start)]
            for name, how in (("Random", {"order": order}), ("Chance-50", {"plays": plays})):
                result = arp.judge_one(name, played(arp.TESTS[name], **how), SR)
                self.assertGreaterEqual(result["objective_score"], 9, f"{name}, {start:#x}: {result['detail']}")

    def test_a_random_order_that_is_none_fails(self):
        # The lowest key alone is what a new engine played before its chance had a start.
        two = [(60, 67)[state % 2] for _, state in drawn(100, random=True)]
        for order in ([60], two, [60, 64, 67], [60, 64, 67, 64], [67, 64, 60]):
            result = arp.judge_one("Random", played(arp.TESTS["Random"], order=order), SR)
            self.assertEqual((result["objective_score"], result["passed"]), (0, False), f"{order[:8]}: {result['detail']}")

    def test_a_random_order_with_steps_left_out_fails(self):
        plays = [play for play, _ in drawn(100, 0.8, state=7)]
        result = arp.judge_one("Random", played(arp.TESTS["Random"], plays=plays), SR)
        self.assertFalse(result["passed"], result["detail"])

    def test_a_chance_of_a_half_that_is_none_fails(self):
        # Nothing left out, nothing played, a tenth, nine tenths; and a pattern that waits for a step that was left out.
        half = [play for play, _ in drawn(100, 0.5)]
        waits, at = [], 0
        for play in half:
            waits.append(arp.CHORD[at % 3])
            at += play
        faults = {"all": {"plays": [True]}, "none": {"plays": [False]}, "waits": {"order": waits, "plays": half},
                  "a tenth": {"plays": [play for play, _ in drawn(100, 0.1)]}, "nine tenths": {"plays": [play for play, _ in drawn(100, 0.9)]}}
        for fault, how in faults.items():
            result = arp.judge_one("Chance-50", played(arp.TESTS["Chance-50"], **how), SR)
            self.assertEqual((result["objective_score"], result["passed"]), (0, False), f"{fault}: {result['detail']}")

    def run_suite(self, refused):
        """The suite on an engine that is not there: what it asks for, in order."""
        did = []

        class Adapter:
            fixture = {}
            ws_send = "the engine before"

            def __getattr__(self, name):
                return lambda *args: did.append((name, *args))

        def record(send, name, seconds):
            did.append(("record", name, seconds))
            did.append(("sent to", send))
            return name

        def restart(adapter):
            did.append(("restart",))
            # The connection to the engine that was stopped is closed, this is the new one's.
            adapter.ws_send = "the new engine"

        def load(path):
            signal = played(next(arp.TESTS[name] for name, files in arp.RECORDINGS.items() if path in files))
            return signal, signal, SR

        with mock.patch.object(arp, "record_raw", record), mock.patch.object(arp, "load_capture", load), \
             mock.patch.object(arp.time, "sleep"), mock.patch("builtins.print"), \
             mock.patch("audio_ears.suites.oscillators._why_no_engine_restart", lambda: refused), \
             mock.patch("audio_ears.suites.oscillators._restart_remote_engine", restart):
            return arp.run_arp_suite(Adapter(), {}), did

    def test_the_first_notes_are_those_of_a_new_engine(self):
        results, did = self.run_suite(None)
        order = [what[0] if what[0] != "record" else what[1] for what in did if what[0] in ("restart", "reset", "record")]
        self.assertEqual(order[:4], ["restart", "arp_random", "arp_chance_50", "reset"])
        self.assertEqual(sorted(order[4:-1]), sorted(files[0] for name, files in arp.RECORDINGS.items() if name not in arp.FIRST))
        self.assertTrue(all(result["passed"] for result in results), results)
        self.assertEqual([r["name"] for r in results if "a new engine, before any reset" in r["detail"]], list(arp.FIRST))

    def test_what_is_recorded_after_the_restart_is_the_new_engine(self):
        for refused, engine in [(None, "the new engine"), ("not here", "the engine before")]:
            _, did = self.run_suite(refused)
            self.assertEqual({what[1] for what in did if what[0] == "sent to"}, {engine})

    def test_where_no_engine_is_started_again_the_result_says_so(self):
        results, did = self.run_suite("the engine of an instance is not restarted by the suite")
        self.assertNotIn(("restart",), did)
        self.assertEqual([what[0] for what in did if what[0] in ("reset", "record")][:2], ["reset", "record"])
        for result in results:
            self.assertEqual("a new engine was not asked" in result["detail"], result["name"] in arp.FIRST, result["detail"])


if __name__ == "__main__":
    unittest.main()
