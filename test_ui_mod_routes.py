#!/usr/bin/env python3
"""Drawing an LFO and making a route send only what the hand did (#539: two drawing surfaces, the matrix's drag and its reach).

End-to-end: needs the engine and one UI window with the test harness. What
the UI sends is logged by the harness (ws_log).

Before #539 the two drawing surfaces each kept a table of their own and
sent all 64 points on every move of the pointer (65 messages a move), a
source dragged onto a destination made no route, and a route's amount
reached at most one octave of cutoff and no more than ±1 of pitch.

Run: WORLDSYNTH_WS_HOST=127.0.0.1 python3 -m unittest test_ui_mod_routes -v
"""
import json
import time
import unittest

from audio_ears.core.ws import engine_param_values, start_drain, ws_connect, ws_send_text
from ui_test import UITestClient

DRAW = 400       # LFO_DRAW_BASE: 64 points
LFO_WAVE, DRAWN = 50, 6.0
SLOT0, SLOTS = 220, 8
SRC_LFO1, DST_PITCH = 0, 2


def sent(log):
    return [(int(e["id"]), round(float(e["value"]), 3)) for e in log.get("log", []) if e.get("type") == "set_param"]


class ModRoutes(unittest.TestCase):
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
            cls.client.click(testid="tab-lfo-lfo")
        finally:
            cls.client.close()

    def engine(self, pairs):
        for pid, val in pairs:
            ws_send_text(self.sock, json.dumps({"cmd": "set_param", "id": pid, "val": val}))
        ws_send_text(self.sock, json.dumps({"cmd": "sync_params"}))
        time.sleep(1.0)

    def setUp(self):
        ws_send_text(self.sock, json.dumps({"cmd": "reset"}))
        time.sleep(1.0)
        self.client.click(testid="radio-layer-a")

    def test_both_surfaces_draw_one_table_and_send_only_their_stroke(self):
        self.engine([(DRAW + i, 0.25) for i in range(64)] + [(LFO_WAVE, 0.0)])
        self.client.click(testid="tab-lfo-draw")
        time.sleep(0.4)
        self.client.ws_log_start("set_param")
        self.client.draw([[0.30, 0.25], [0.32, 0.25], [0.34, 0.25], [0.36, 0.25]], testid="canvas-lfo-draw")
        time.sleep(0.4)
        a = sent(self.client.ws_log_stop())
        points_a = [(i - DRAW, v) for i, v in a if DRAW <= i < DRAW + 64]
        self.assertEqual([(LFO_WAVE, DRAWN)], a[:1], "the first stroke makes the LFO a drawn one, once")
        self.assertLessEqual(len(a), 8, f"{len(a)} messages for a short stroke: {a}")
        self.assertTrue(points_a and all(v == 0.5 for _, v in points_a), points_a)
        self.client.ws_log_start("set_param")
        self.client.draw([[0.60, 0.75], [0.62, 0.75], [0.64, 0.75]], testid="canvas-mod-draw")
        time.sleep(0.4)
        b = sent(self.client.ws_log_stop())
        points_b = {i - DRAW for i, _ in b if DRAW <= i < DRAW + 64}
        self.assertLessEqual(len(b), 6, f"{len(b)} messages: {b}")
        self.assertFalse(points_b & {i for i, _ in points_a}, "the large canvas sent the first stroke's points again")
        self.assertNotIn((LFO_WAVE, DRAWN), b, "the waveform again")

    def test_a_source_dragged_onto_a_destination_makes_the_route_and_pitch_reaches_an_octave(self):
        self.engine([(SLOT0 + 3 * s + 2, 0.0) for s in range(SLOTS)])  # an empty matrix
        # The target cell must be there and visible: the matrix takes the drop
        # from what lies under the pointer (elementFromPoint, ModMatrix onDragRelease).
        # Let go on the Pitch cell of LFO 1's own row, as a hand would: a row
        # further down (Vel) lies outside the matrix's scrolled box while
        # LFO 1 is in it, and nothing there takes the drop.
        before = self.client.control_state(["src-mod-lfo-1", "cell-mod-lfo-1-pitch"])
        self.assertTrue(all(before.values()), f"source and cell in the UI: {before}")
        self.client.ws_log_start("set_param")
        res = self.client.drag("src-mod-lfo-1", "cell-mod-lfo-1-pitch")  # LFO 1 let go in the Pitch column
        time.sleep(0.4)
        under = (res or {}).get("under", "not reported (harness before #539)")
        print("under the release point:", under)
        log = sent(self.client.ws_log_stop())
        routes = engine_param_values([SLOT0, SLOT0 + 1, SLOT0 + 2])
        self.assertEqual([(SLOT0, SRC_LFO1), (SLOT0 + 1, DST_PITCH), (SLOT0 + 2, 0.5)], log,
                         f"sent {log}; the engine's first slot {routes}; under the release point: {under}")
        self.client.click(testid="cell-mod-lfo-1-pitch")  # its amount
        time.sleep(0.3)
        amount = self.client.control_state(["input-mod-amount"])["input-mod-amount"] or {}
        self.assertEqual(12.0, float(amount.get("max", 0)), f"the amount of a pitch route: {amount}")

    def test_an_amount_passes_zero_and_the_route_and_its_slider_stay(self):
        """The engine takes an amount of 0 for an empty slot. The window did too: the route went, and the slider under the hand with it."""
        self.engine([(SLOT0 + 3 * s + 2, 0.0) for s in range(SLOTS)])  # an empty matrix
        for _ in range(2):  # makes the route, then opens it
            self.client.click(testid="cell-mod-lfo-1-pitch")
            time.sleep(0.3)
        shown = lambda: self.client.control_state(["input-mod-amount"])["input-mod-amount"]
        route = lambda: [round(v, 3) for _, v in sorted(engine_param_values([SLOT0, SLOT0 + 1, SLOT0 + 2]).items())]
        for amount in (0.1, 0.0, -0.1, 0.0, 3.0, 0.0):
            self.client.set_knob(testid="input-mod-amount", value=amount, instant=True)
            time.sleep(0.4)
            self.assertIsNotNone(shown(), f"the slider is gone at {amount}")
            self.assertAlmostEqual(amount, float(shown()["value"]), places=3)
            self.assertEqual([SRC_LFO1, DST_PITCH, amount], route())
        self.client.click(testid="btn-mod-delete")
        time.sleep(0.3)
        self.assertIsNone(shown(), "deleted at 0")
        self.client.click(testid="cell-mod-lfo-1-pitch")  # makes a new one: it was not there any more
        time.sleep(0.3)
        self.assertIsNone(shown(), "a click on an empty cell makes the route, it does not open it")
        self.assertEqual([SRC_LFO1, DST_PITCH, 0.5], route())


if __name__ == "__main__":
    unittest.main()
