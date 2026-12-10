#!/usr/bin/env python3
"""The arpeggiator suite judges a model of the arpeggiator right, and three wrong ones wrong.

Run: python3 -m unittest test_arp_suite
"""
import unittest

import numpy as np

from audio_ears.suites import arp

SR = 48000
BLOCK = 128


def played(spec, tempo=arp.BPM, order=None, as_chord=False, seconds=arp.RECORD_S + 0.2, offset_s=0.137):
    """What an arpeggiator with these settings puts out: a sine per note, begun and ended on blocks of the engine."""
    settings = {**arp.DEFAULTS, **spec["set"]}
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
        else:
            order = notes
    at = -offset_s  # the recording starts somewhere inside the pattern
    step = 0
    phase = 0.0
    while at < seconds:
        length = step_s * (1 + 0.5 * settings["swing"] if step % 2 == 0 else 1 - 0.5 * settings["swing"])
        note = order[step % len(order)]
        for sub in range(ratchets):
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


if __name__ == "__main__":
    unittest.main()
