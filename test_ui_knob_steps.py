#!/usr/bin/env python3
"""A knob's smallest step is fine where the ear is (#539, Knob.svelte).

End-to-end: needs the engine and one UI window with the test harness. Each
knob is set to the low end of its range over a second, raw WebSocket, given
the keyboard and turned by one step (ArrowUp); the engine's value is read
back. Before #539 every knob had 100 linear steps: the cutoff went from
20 Hz to 219.8 Hz in one step, an attack from 1 ms to 101 ms. Now the
time and frequency knobs move by a ratio (a hundredth of their travel on a
log scale) and the FM ratio by 0.05.

Run: WORLDSYNTH_WS_HOST=127.0.0.1 python3 -m unittest test_ui_knob_steps -v
"""
import json
import time
import unittest

from audio_ears.core.ws import engine_param_values, ws_connect, ws_send_text
from ui_test import UITestClient

OSC1_ENGINE, ENGINE_FM = 10, 6

# testid, parameter, low end, range (min, max) of the knob, kind
KNOBS = [
    ("knob-filter-cutoff", 31, 20.0, (20.0, 20000.0), "log"),
    ("knob-env-attack", 40, 0.001, (0.001, 10.0), "log"),
    ("knob-lfo-rate", 51, 0.01, (0.01, 20.0), "log"),
    ("knob-delay-time-l", 66, 1.0, (1.0, 2700.0), "log"),
    ("knob-fm-ratio-1", 175, 1.0, (0.5, 16.0), 0.05),
]


def engine_send(messages):
    sock = ws_connect()
    try:
        for message in messages:
            ws_send_text(sock, json.dumps(message))
            time.sleep(0.02)
    finally:
        sock.close()


class KnobSteps(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.client = UITestClient()
        for tab in ("tab-env-amp", "tab-filter-1", "tab-lfo-lfo"):  # a reset leaves open what is open
            cls.client.click(testid=tab)
        engine_send([{"cmd": "reset"}])
        time.sleep(1.0)
        engine_send([{"cmd": "set_param", "id": OSC1_ENGINE, "val": ENGINE_FM}])  # the FM ratios show
        time.sleep(1.0)

    @classmethod
    def tearDownClass(cls):
        try:
            engine_send([{"cmd": "reset"}])
        finally:
            cls.client.close()

    def one_step(self, testid, pid, low):
        engine_send([{"cmd": "set_param", "id": pid, "val": low}])
        time.sleep(0.5)
        before = engine_param_values([pid]).get(pid)
        self.client.key("ArrowUp", testid=testid)
        time.sleep(0.5)
        after = engine_param_values([pid]).get(pid)
        return before, after

    def test_one_step_up_from_the_low_end(self):
        for testid, pid, low, (lo, hi), kind in KNOBS:
            with self.subTest(testid):
                before, after = self.one_step(testid, pid, low)
                self.assertIsNotNone(after, f"{testid}: no value from the engine")
                self.assertAlmostEqual(low, before, delta=abs(low) * 1e-3)
                self.assertGreater(after, before, f"{testid}: the step did not reach the engine")
                if kind == "log":
                    # A hundredth of the travel on a log scale: the ratio (hi/lo)^(1/100).
                    want = low * (hi / lo) ** 0.01
                    self.assertAlmostEqual(want, after, delta=want * 0.01,
                                           msg=f"{testid}: {before} -> {after}, wanted {want:.5g}")
                else:
                    self.assertAlmostEqual(low + kind, after, delta=1e-4, msg=f"{testid}: {before} -> {after}")
                # What the step was before #539: 100 linear steps of the range.
                linear = low + (hi - lo) / 100
                self.assertLess(after, linear, f"{testid}: as coarse as 100 linear steps ({linear:.5g})")

    def test_the_delay_times_reach_the_engines_longest(self):
        """The knobs ended at 2000 ms, the engine takes 2700: a longer time stood at 2000, and turning began from there."""
        self.addCleanup(engine_send, [{"cmd": "reset"}])
        engine_send([{"cmd": "set_param", "id": 85, "val": 0}])  # not linked: the right time has its own knob
        for testid, pid in (("knob-delay-time-l", 66), ("knob-delay-time-r", 84)):
            with self.subTest(testid):
                engine_send([{"cmd": "set_param", "id": pid, "val": 2500.0}])
                time.sleep(0.5)
                shown = next(c for c in self.client.controls() if c["testid"] == testid)
                self.assertAlmostEqual(2500.0, shown["shows"][0], delta=1.0)
                self.client.drag(testid, "btn-header-undo", capture=True)  # up, further than the knob goes
                time.sleep(0.5)
                self.assertAlmostEqual(2700.0, engine_param_values([pid]).get(pid), delta=0.5)


if __name__ == "__main__":
    unittest.main()
