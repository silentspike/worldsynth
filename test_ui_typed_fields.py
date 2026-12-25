#!/usr/bin/env python3
"""A field sets what was typed into it and nothing else, and a chord is learned with the octaves of its notes.

End-to-end: needs the engine and one UI window with the test harness. A field
is opened, its parameter is set from another connection (as a host, a preset
or a second window does), and the field is left with Enter: the engine has to
hold the newer value. Then a number is typed, and the engine has to hold that.
A field that is only opened and closed leaves the engine's value as it is, to
the last bit: the value of a knob has more digits than the field shows. So
is one that is pressed and let go without being pulled.

Run: WORLDSYNTH_WS_HOST=127.0.0.1 WORLDSYNTH_WS_PORT=9190 python3 -m unittest test_ui_typed_fields -v
"""
import json
import time
import unittest

from audio_ears.core.ws import engine_param_values, start_drain, ws_connect, ws_send_text
from ui_test import UITestClient

TEMPO, SEQ_GATE = 126, 351  # engine.ts: tempo, seq_gate
LOWEST_VELOCITY = 269       # engine.ts: layer_vel_low
CHORD = range(259, 264)     # engine.ts: chord_interval_1 to _5
CUTOFF = 31                 # engine.ts: filter_cutoff


class TypedFields(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.client = UITestClient()
        cls.sock = ws_connect()
        start_drain(cls.sock)
        cls.found = engine_param_values([TEMPO, SEQ_GATE, LOWEST_VELOCITY, CUTOFF, *CHORD])

    @classmethod
    def tearDownClass(cls):
        try:
            for param_id, value in cls.found.items():
                ws_send_text(cls.sock, json.dumps({"cmd": "set_param", "id": param_id, "val": value}))
            cls.client.click(testid="btn-header-keys")
        finally:
            cls.sock.close()
            cls.client.close()

    def held(self, param_id):
        time.sleep(0.3)
        return engine_param_values([param_id])[param_id]

    def from_elsewhere(self, param_id, value):
        ws_send_text(self.sock, json.dumps({"cmd": "set_param", "id": param_id, "val": value}))
        time.sleep(0.3)

    def left_and_typed(self, testid, param_id, before, meanwhile, text, typed):
        self.from_elsewhere(param_id, before)
        self.client.dblclick(testid=testid)
        time.sleep(0.3)
        self.from_elsewhere(param_id, meanwhile)
        self.client.key("Enter", testid=f"{testid}-typed")
        self.assertAlmostEqual(meanwhile, self.held(param_id), places=4, msg=f"{testid} was left without typing")
        self.client.dblclick(testid=testid)
        time.sleep(0.3)
        self.client.fill(f"{testid}-typed", text)
        self.client.key("Enter", testid=f"{testid}-typed")
        self.assertAlmostEqual(typed, self.held(param_id), places=4, msg=f"{testid} was typed into")

    def only_opened(self, param_id, value, opened, field, elsewhere, pulled=True):
        """What the engine holds before and after the field is touched, each way by itself: opened and left by Enter, opened
        and left by the focus going `elsewhere`, and pressed with the pointer moved by nothing (a field that is `pulled`)."""
        def left_by(leave):
            self.client.dblclick(testid=opened)
            time.sleep(0.3)
            self.assertIsNotNone(self.client.control_state([field])[field], f"{field} did not open")
            leave()
            time.sleep(0.3)
            self.assertIsNone(self.client.control_state([field])[field], f"{field} did not close")

        ways = {"Enter": lambda: left_by(lambda: self.client.key("Enter", testid=field)),
                "the focus elsewhere": lambda: left_by(lambda: self.client.key("Shift", testid=elsewhere))}
        if pulled:
            ways["a press that moves by nothing"] = lambda: self.client.drag(opened, opened, capture=True)
        for way, touch in ways.items():
            with self.subTest(way=way):
                self.from_elsewhere(param_id, value)
                before = self.held(param_id)
                self.assertAlmostEqual(value, before, delta=1e-4 * value)
                touch()
                self.assertEqual(before, self.held(param_id), f"{opened}: {way}")

    def test_a_field_that_is_only_opened_leaves_the_value_to_the_last_bit(self):
        with self.subTest(field="tempo"):
            self.only_opened(TEMPO, 93.4567, "field-tempo", "field-tempo-typed", "btn-header-keys")
        self.client.click(testid="btn-header-seq")
        time.sleep(0.4)
        with self.subTest(field="gate of the sequencer"):
            self.only_opened(SEQ_GATE, 0.51234, "field-seq-gate", "field-seq-gate-typed", "btn-header-keys")
        self.client.click(testid="btn-header-params")
        time.sleep(0.4)
        try:
            self.client.fill("input-param-table-search", "Cutoff")
            time.sleep(0.3)
            with self.subTest(field="parameter table"):
                self.only_opened(CUTOFF, 1503.3712, f"cell-param-value-{CUTOFF}", "input-param-value", "btn-param-table-close", pulled=False)
        finally:
            self.client.click(testid="btn-param-table-close")

    def test_the_tempo(self):
        self.left_and_typed("field-tempo", TEMPO, 120.0, 93.5, "141", 141.0)

    def test_the_lowest_velocity_of_a_layer(self):
        self.left_and_typed("field-layer-vel-low", LOWEST_VELOCITY, 1.0, 20.0, "33", 33.0)

    def test_the_gate_of_the_sequencer(self):
        self.client.click(testid="btn-header-seq")
        time.sleep(0.4)
        self.left_and_typed("field-seq-gate", SEQ_GATE, 1.0, 0.5, "80", 0.8)  # in per cent

    def learn(self, *keys):
        self.client.click(testid="btn-chord-learn")
        for key in keys:
            self.client.click(testid=f"key-chord-{key}")
        self.client.click(testid="btn-chord-learn")
        time.sleep(0.3)
        values = engine_param_values(list(CHORD))
        return [values[number] for number in CHORD]

    def test_a_chord_is_learned_with_its_octaves(self):
        self.client.click(testid="btn-header-chord")
        time.sleep(0.4)
        self.assertEqual([4, 7, 14, 0, 0], self.learn("c", "e", "g", "d-2"))
        self.assertTrue(self.client.control_state(["radio-chord-type-add9"])["radio-chord-type-add9"]["on"])
        self.assertEqual([12, 0, 0, 0, 0], self.learn("c", "c-2"))


if __name__ == "__main__":
    unittest.main()
