#!/usr/bin/env python3
"""Macro names, the parameter table and the arpeggiator's display (#539 A22).

End-to-end: needs the engine and one UI window with the test harness.

Before #539 a macro's name was lost when its popover closed and the knobs
started at 0 whatever the engine had; the parameter table wrote by the row
it showed (a sorted or filtered table wrote into another parameter); and
the arpeggiator's rate and ratchet read 0.00 to 1.00 instead of the notes
and counts the engine plays.

Run: WORLDSYNTH_WS_HOST=127.0.0.1 python3 -m unittest test_ui_a22 -v
"""
import json
import time
import unittest

from audio_ears.core.ws import engine_param_values, start_drain, ws_connect, ws_send_text
from ui_test import UITestClient

ARP_RATE, ARP_RATCHET = 114, 116
RATE_NOTES = ["1/1", "1/2", "1/4", "1/8", "1/8T", "1/16", "1/32"]
CUTOFF = 31


def sent(log):
    return [(int(e["id"]), float(e["value"])) for e in log.get("log", []) if e.get("type") == "set_param"]


class A22(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.client = UITestClient()
        cls.sock = ws_connect()
        start_drain(cls.sock)

    @classmethod
    def tearDownClass(cls):
        try:
            ws_send_text(cls.sock, json.dumps({"cmd": "reset"}))
            cls.sock.close()
        finally:
            cls.client.close()

    def engine(self, *pairs):
        for pid, val in pairs:
            ws_send_text(self.sock, json.dumps({"cmd": "set_param", "id": pid, "val": val}))
        ws_send_text(self.sock, json.dumps({"cmd": "sync_params"}))
        time.sleep(0.8)

    def test_a_macro_keeps_its_name_when_its_popover_closes(self):
        self.client.click(testid="btn-header-macros")
        time.sleep(0.3)
        try:
            self.client.dblclick(testid="label-macro-0")
            time.sleep(0.2)
            self.client.fill("input-macro-name-0", "Bite")
            self.client.key("Enter", testid="input-macro-name-0")
            time.sleep(0.2)
        finally:
            self.client.click(testid="btn-header-macros")  # closed
        time.sleep(0.3)
        self.client.click(testid="btn-header-macros")  # and open again
        time.sleep(0.3)
        try:
            label = (self.client.control_state(["label-macro-0"])["label-macro-0"] or {}).get("text")
            self.assertEqual("Bite", label)
        finally:
            self.client.click(testid="btn-header-macros")

    def test_the_parameter_table_writes_the_parameter_of_its_row(self):
        self.client.click(testid="btn-header-params")
        time.sleep(0.4)
        try:
            # Filtered to one row: by the row's index this was parameter 0.
            self.client.fill("input-param-table-search", "Cutoff")
            time.sleep(0.3)
            self.client.dblclick(testid=f"cell-param-value-{CUTOFF}")
            time.sleep(0.2)
            self.client.ws_log_start("set_param")
            self.client.fill("input-param-value", "2500")
            self.client.key("Enter", testid="input-param-value")  # Enter takes the value
            time.sleep(0.4)
            writes = sent(self.client.ws_log_stop())
            self.assertIn((CUTOFF, 2500.0), writes, f"the table sent {writes}")
            self.assertEqual([], [w for w in writes if w[0] != CUTOFF], "it wrote another parameter")
            self.assertAlmostEqual(2500.0, engine_param_values([CUTOFF]).get(CUTOFF), delta=0.5)
        finally:
            self.client.click(testid="btn-param-table-close")

    def test_the_parameter_table_is_worked_by_keys_alone(self):
        # Escape in an open field closed the whole table, Enter in it opened the field again.
        def focused(key, testid):
            return self.client.key(key, testid=testid).get("focused")

        self.client.click(testid="btn-header-params")
        time.sleep(0.4)
        there = lambda: self.client.control_state(["panel-param-table", "input-param-value"])  # noqa: E731
        try:
            self.client.fill("input-param-table-search", "Cutoff")
            time.sleep(0.3)
            before = engine_param_values([CUTOFF])[CUTOFF]
            self.assertEqual("grid-param-table", focused("ArrowDown", "input-param-table-search"))
            self.client.key("ArrowRight", testid="grid-param-table")
            self.assertEqual("input-param-value", focused("Enter", "grid-param-table"), "the field opened without the keyboard")
            self.client.fill("input-param-value", "2500")
            self.assertEqual("grid-param-table", focused("Escape", "input-param-value"))
            now = there()
            self.assertIsNotNone(now["panel-param-table"], "Escape in the field closed the table")
            self.assertIsNone(now["input-param-value"])
            self.assertEqual(before, engine_param_values([CUTOFF])[CUTOFF])
            self.client.key("Enter", testid="grid-param-table")
            self.client.fill("input-param-value", "2500")
            self.assertEqual("grid-param-table", focused("Enter", "input-param-value"))
            self.assertIsNone(there()["input-param-value"], "Enter opened the field again")
            time.sleep(0.4)
            self.assertAlmostEqual(2500.0, engine_param_values([CUTOFF])[CUTOFF], delta=0.5)
            self.client.key("Escape", testid="grid-param-table")
            self.assertIsNone(there()["panel-param-table"])
        finally:
            if there()["panel-param-table"] is not None:
                self.client.click(testid="btn-param-table-close")

    def test_the_arpeggiator_says_the_notes_and_counts_the_engine_plays(self):
        self.client.click(testid="btn-header-arp")  # the arpeggiator in the bottom row
        time.sleep(0.4)
        self.addCleanup(self.client.click, testid="btn-header-keys")
        for index, note in enumerate(RATE_NOTES):
            with self.subTest(note=note):
                self.engine((ARP_RATE, index / (len(RATE_NOTES) - 1)))
                said = (self.client.control_state(["knob-rate"], valuetext=True)["knob-rate"] or {}).get("valuetext", "")
                self.assertEqual(note, said.strip())
        for count in range(4):
            with self.subTest(ratchet=count + 1):
                self.engine((ARP_RATCHET, count / 3))
                said = (self.client.control_state(["knob-ratch"], valuetext=True)["knob-ratch"] or {}).get("valuetext", "")
                self.assertEqual(f"{count + 1}x", said.strip())


if __name__ == "__main__":
    unittest.main()
