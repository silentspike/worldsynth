#!/usr/bin/env python3
"""The suite that hears whether notes sound at their sample (#537).

Run: python3 -m unittest test_midi_timing_suite
"""
import unittest

import numpy as np

from audio_ears.suites import midi_timing as mt

SR = 48000


def bursts(starts_s, length_s: float = mt.RECORD_S) -> np.ndarray:
    """A sine of 880 Hz, 40 ms from each start, silence between."""
    x = np.zeros(int(length_s * SR))
    t = np.arange(int(mt.HOLD_S * SR)) / SR
    tone = 0.5 * np.sin(2 * np.pi * 880.0 * t)
    for s in starts_s:
        i = int(round(s * SR))
        x[i:i + tone.size] = tone[: max(0, min(tone.size, x.size - i))]
    return x


def sent(jitter_s=None):
    starts = mt.LEAD_S + np.arange(mt.COUNT) * mt.INTERVAL_S
    return starts if jitter_s is None else starts + jitter_s


def judged(signal):
    return mt.judge(lambda name: (signal, signal, SR))



class FakeClock:
    """perf_counter advancing by `tick` a call (a spin's step), sleep by
    what was asked plus `late` (a sleep wakes late on a loaded machine,
    never early)."""

    def __init__(self, tick=1e-6, late=0.0):
        self.now, self.tick, self.late = 100.0, tick, late
        self.slept = 0.0
        self.polls = 0

    def perf_counter(self):
        self.now += self.tick
        self.polls += 1
        return self.now

    def sleep(self, seconds):
        self.slept += seconds
        self.now += seconds + self.late


def wait_problems(wait_until) -> list[str]:
    """What is wrong with a wait_until, on a fake clock: it has to sleep
    until shortly before the target (at most SPIN_S awake), spin the rest,
    never return before the target, and return as soon as it is there."""
    from unittest import mock

    problems = []
    for wait, late in ((0.0005, 0.0), (0.02, 0.0), (0.02, 0.0008), (0.02, 0.005), (0.2, 0.0)):
        clock = FakeClock(late=late)
        with mock.patch.object(mt.time, "perf_counter", clock.perf_counter), \
             mock.patch.object(mt.time, "sleep", clock.sleep):
            target = clock.now + wait
            wait_until(target)
            ended = clock.now
        case = f"wait {wait * 1000:g} ms, sleep {late * 1000:g} ms late"
        if ended < target:
            problems.append(f"{case}: back {(target - ended) * 1000:.3f} ms before the target")
        # As soon as the target is reached: a few clock reads, or the sleep's lateness past it.
        overshoot_allowed = max(10 * clock.tick, late - mt.SPIN_S + 10 * clock.tick)
        if ended - target > overshoot_allowed:
            problems.append(f"{case}: {(ended - target) * 1000:.3f} ms past the target")
        awake = wait - clock.slept
        if wait > mt.SPIN_S and awake > mt.SPIN_S + 10 * clock.tick:
            problems.append(f"{case}: awake {awake * 1000:.3f} ms of the wait (spin at most {mt.SPIN_S * 1000:g} ms)")
        if wait > mt.SPIN_S and late == 0.0 and clock.now < target:
            problems.append(f"{case}: did not reach the target")
    return problems

class MidiTiming(unittest.TestCase):
    def test_notes_at_their_sample_pass(self):
        result = judged(bursts(sent()))
        self.assertTrue(result["passed"], result["detail"])
        self.assertEqual(result["objective_score"], 10)

    def test_notes_moved_to_the_start_of_their_block_fail(self):
        # Every note at the start of the block of 128 at 48 kHz it came in.
        period = 128 / SR
        starts = np.floor(sent() / period) * period + period
        result = judged(bursts(starts))
        self.assertFalse(result["passed"], result["detail"])

    def test_a_tenth_of_a_millisecond_of_jitter_passes(self):
        rng = np.random.default_rng(7)
        result = judged(bursts(sent(rng.uniform(-0.0001, 0.0001, mt.COUNT))))
        self.assertTrue(result["passed"], result["detail"])

    def test_onsets_are_found_to_the_sample(self):
        starts = sent()
        found = mt.onsets(bursts(starts), SR)
        self.assertEqual(len(found), mt.COUNT)
        self.assertLess(max(abs(f - s) for f, s in zip(found, starts)), 2.0 / SR)

    def test_a_late_sender_is_not_counted_against_the_engine(self):
        # Every other note left the sender 2 ms late and sounded 2 ms late.
        actual = sent()
        actual[1::2] += 0.002
        self.assertFalse(judged(bursts(actual))["passed"])
        result = mt.judge(lambda name: (bursts(actual), bursts(actual), SR), list(actual))
        self.assertTrue(result["passed"], result["detail"])

    def test_a_single_late_interval_of_a_busy_host_is_counted_but_passes(self):
        actual = sent()
        actual[5] += 0.004
        result = judged(bursts(actual))
        self.assertTrue(result["passed"], result["detail"])
        self.assertIn("+4.0", result["detail"])

    def test_a_missing_note_is_no_pass(self):
        starts = list(sent())
        del starts[7]
        self.assertFalse(judged(bursts(starts))["passed"])

    def test_the_sender_sleeps_until_shortly_before_spins_the_rest_and_never_ends_early(self):
        # The logic of wait_until on a clock of its own: how exactly a sleep
        # wakes is the scheduler's, and a loaded runner woke 3.6 ms late
        # (PR #617). The real precision is midi_timing's on the appliance.
        self.assertEqual([], wait_problems(mt.wait_until))

    def test_a_wrong_wait_is_caught(self):
        # Counter-check: each way of getting it wrong fails the same checks.
        def sleeps_through(t, spin_s=mt.SPIN_S):  # no spin: as late as the sleep wakes
            remaining = t - mt.time.perf_counter()
            if remaining > 0:
                mt.time.sleep(remaining)

        def spins_through(t, spin_s=mt.SPIN_S):  # a core busy for the whole wait
            while mt.time.perf_counter() < t:
                pass

        def ends_early(t, spin_s=mt.SPIN_S):  # back before the target
            remaining = t - mt.time.perf_counter() - spin_s
            if remaining > 0:
                mt.time.sleep(remaining)

        for wrong in (sleeps_through, spins_through, ends_early):
            self.assertNotEqual([], wait_problems(wrong), wrong.__name__)

    def test_no_recording_is_no_pass(self):
        result = mt.judge(lambda name: None)
        self.assertFalse(result["passed"])


if __name__ == "__main__":
    unittest.main()
