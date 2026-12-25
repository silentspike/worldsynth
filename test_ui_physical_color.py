#!/usr/bin/env python3
"""The physical string's pluck colour has its knob on the oscillator card (WP-530).

End-to-end: needs the engine and one UI window with the test harness. The
knob stands with the first oscillator that plays the Physical engine, one a
layer; its ends are named under it, Noise (0, the white burst it was) and
Pluck (1, partials falling as 1/k). What it sets reaches the engine, and
what another client sets, it shows.

Run: WORLDSYNTH_WS_HOST=127.0.0.1 python3 -m unittest test_ui_physical_color -v
"""
import json
import re
import time
import unittest
from pathlib import Path

from audio_ears.core.ws import engine_param_values, ws_connect, ws_send_text
from ui_test import TestError, UITestClient

KNOB = "knob-physical-pluck-color"
ENDS = "label-physical-pluck-ends"


def param_id(name: str) -> int:
    text = (Path(__file__).parent / "ui/src/lib/params/engine.ts").read_text()
    return int(re.search(rf"^\s*{name}:\s*(\d+),", text, re.M).group(1))


def engine_send(messages):
    sock = ws_connect()
    try:
        for message in messages:
            ws_send_text(sock, json.dumps(message))
            time.sleep(0.02)
    finally:
        sock.close()


class PhysicalPluckColor(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.client = UITestClient()
        cls.color = param_id("phys_excite_color")
        cls.engines = [param_id(f"osc{i}_engine") for i in (1, 2, 3)]
        cls.before = engine_param_values([cls.color, *cls.engines])

    @classmethod
    def tearDownClass(cls):
        try:
            engine_send([{"cmd": "set_param", "id": pid, "val": value} for pid, value in cls.before.items()])
        finally:
            cls.client.close()

    def engine_of(self, osc: int, name: str):
        self.client.select(testid=f"select-osc-{osc}-engine", value=name)
        time.sleep(0.4)

    def shown(self):
        return self.client.control_state([KNOB, ENDS])

    def test_only_with_a_physical_oscillator_and_once_a_layer(self):
        for osc in (1, 2, 3):
            self.engine_of(osc, "Subtractive")
        self.assertIsNone(self.shown()[KNOB], "no Physical oscillator, no pluck colour")
        self.engine_of(2, "Physical")
        self.engine_of(3, "Physical")
        # One knob a layer, with the first Physical oscillator (a second one
        # would carry the same paramId).
        def on_card(osc):
            try:
                self.client.assert_state("element_exists", True, selector=f'[aria-label="OSC {osc}"] [data-testid="{KNOB}"]')
                return True
            except TestError:
                return False
        self.assertEqual([False, True, False], [on_card(osc) for osc in (1, 2, 3)])
        state = self.shown()
        self.assertIsNotNone(state[KNOB])
        self.assertEqual("Noise · Pluck", (state[ENDS] or {}).get("text"))

    def test_what_it_sets_reaches_the_engine_and_what_the_engine_holds_it_shows(self):
        self.engine_of(1, "Physical")
        for value in (0.0, 0.35, 1.0):
            self.client.set_knob(testid=KNOB, value=value)
            time.sleep(0.4)
            got = engine_param_values([self.color])[self.color]
            self.assertAlmostEqual(value, got, places=2, msg=f"set {value} on the knob, engine holds {got}")
        # Another client sets it: the knob follows.
        engine_send([{"cmd": "set_param", "id": self.color, "val": 0.2}])
        time.sleep(0.6)
        self.assertAlmostEqual(0.2, self.shown()[KNOB]["value"], places=2)


if __name__ == "__main__":
    unittest.main()
