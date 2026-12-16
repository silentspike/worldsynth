#!/usr/bin/env python3
"""The 24 controls of the voice (parameters 273 to 296) against the engine, both ways.

End-to-end: needs the engine and one UI window with the test
harness. Each control is
  - shown: the engine sets a value over a second, raw WebSocket, the control has to show it;
  - worked: the control is worked as a user does (knob dragged to a value, button
    clicked, envelope handle moved by its arrow keys), the engine has to hold
    the change.
Parameters 273 to 296: the filter envelope (amount, ADSR, velocity, curves),
the mod envelope (ADSR, curves), velocity (curve, level), voice mode and
priority, glide (time, legato, rate, curve), MPE (on, bend range).

Run: WORLDSYNTH_WS_HOST=127.0.0.1 WORLDSYNTH_WS_PORT=9190 python3 -m unittest test_ui_voice_controls -v
"""
import json
import math
import time
import unittest

from audio_ears.core.engine_defaults import engine_defaults
from audio_ears.core.fixtures import load_fixture
from audio_ears.core.transport import TransportAdapter
from audio_ears.core.ws import engine_param_values, start_drain, ws_connect, ws_send_text
from ui_test import UITestClient

# knob test id, parameter, a value to show, a value to turn to (tolerance as a share of the range)
KNOBS = [
    ("knob-f-env-amount", 273, 3.0, -2.0, 16.0),
    ("knob-velocity-to-filter-env", 278, 0.7, 0.3, 1.0),
    ("knob-velocity-curve", 285, 0.5, -0.4, 2.0),
    ("knob-velocity-to-level", 286, 0.4, 0.8, 1.0),
    ("knob-glide-time", 289, 0.5, 1.2, 10.0),
    ("knob-glide-curve", 292, 0.6, 0.2, 1.0),
    ("knob-mpe-bend-range", 294, 24.0, 12.0, 96.0),
]
# button test id, parameter, the value it stands for (a click sets it, the engine's value lights it)
BUTTONS = [
    ("btn-voice-mono", 287, 1), ("btn-voice-legato", 287, 2), ("btn-voice-poly", 287, 0),
    ("btn-priority-high", 288, 2), ("btn-priority-low", 288, 1), ("btn-priority-last", 288, 0),
    ("btn-glide-legato", 290, 1), ("btn-glide-always", 290, 0),
    ("btn-glide-rate", 291, 1), ("btn-glide-time", 291, 0),
]
# envelope tab, handle test id, parameter, key, the direction the key moves the value
HANDLES = [
    ("flt", "handle-fenv-attack", 274, "ArrowRight", +1), ("flt", "handle-fenv-decay", 275, "ArrowRight", +1),
    ("flt", "handle-fenv-sustain", 276, "ArrowDown", -1), ("flt", "handle-fenv-release", 277, "ArrowRight", +1),
    ("flt", "handle-fenv-curve", 279, "ArrowUp", +1), ("flt", "handle-fenv-attack-curve", 295, "ArrowUp", +1),
    ("mod", "handle-menv-attack", 280, "ArrowRight", +1), ("mod", "handle-menv-decay", 281, "ArrowRight", +1),
    ("mod", "handle-menv-sustain", 282, "ArrowDown", -1), ("mod", "handle-menv-release", 283, "ArrowRight", +1),
    ("mod", "handle-menv-curve", 284, "ArrowUp", +1), ("mod", "handle-menv-attack-curve", 296, "ArrowUp", +1),
]
LEVELS, BENDS = (276, 282), (279, 284, 295, 296)  # the sustains; the bends of the segments
MPE_ON = 293


def engine_value(pid: int) -> float:
    got = engine_param_values([pid]).get(pid)
    if got is None:
        raise AssertionError(f"the engine did not answer for parameter {pid}")
    return got


class VoiceControls(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.client = UITestClient()
        cls.sock = ws_connect()
        start_drain(cls.sock)
        ws_send_text(cls.sock, json.dumps({"cmd": "reset"}))
        time.sleep(0.5)

    @classmethod
    def tearDownClass(cls):
        try:
            ws_send_text(cls.sock, json.dumps({"cmd": "reset"}))
            cls.sock.close()
        finally:
            cls.client.close()

    def engine_set(self, pid: int, value: float) -> None:
        ws_send_text(self.sock, json.dumps({"cmd": "set_param", "id": pid, "val": value}))
        time.sleep(0.5)

    def state(self, testid: str) -> dict:
        got = self.client.control_state([testid]).get(testid)
        self.assertIsNotNone(got, f"{testid}: no such control")
        return got

    def setUp(self):
        # Where a player finds them: the panel of the voice, and the tab of the filter envelope.
        self.client.click(testid="btn-header-voice")
        self.client.click(testid="tab-env-flt")
        time.sleep(0.3)

    def test_knobs_show_and_turn(self):
        for testid, pid, shown, turned, span in KNOBS:
            with self.subTest(control=testid):
                self.engine_set(pid, shown)
                self.assertAlmostEqual(shown, float(self.state(testid).get("value")), delta=0.02 * span, msg=f"{testid} shows the engine's value")
                self.client.set_knob(testid=testid, value=turned)
                time.sleep(0.4)
                self.assertAlmostEqual(turned, engine_value(pid), delta=0.02 * span, msg=f"{testid} turned reaches the engine")

    def test_buttons_show_and_set(self):
        for testid, pid, value in BUTTONS:
            with self.subTest(control=testid):
                self.client.click(testid=testid)
                time.sleep(0.4)
                self.assertEqual(value, round(engine_value(pid)), f"{testid} clicked sets {pid}")
                self.assertTrue(self.state(testid).get("on"), f"{testid} lights for the value it set")
        # The engine's value lights the button (another client set it).
        for testid, pid, value in (("btn-voice-mono", 287, 1), ("btn-priority-high", 288, 2), ("btn-glide-rate", 291, 1)):
            with self.subTest(shown=testid):
                self.engine_set(pid, 0)
                self.engine_set(pid, value)
                self.assertTrue(self.state(testid).get("on"), f"{testid} lights for the engine's {value}")

    def test_mpe_switch(self):
        self.engine_set(MPE_ON, 0)
        self.client.click(testid="btn-mpe-on")
        time.sleep(0.4)
        self.assertEqual(1, round(engine_value(MPE_ON)))
        self.assertTrue(self.state("btn-mpe-on").get("on"))
        self.engine_set(MPE_ON, 0)
        self.assertFalse(self.state("btn-mpe-on").get("on"), "the engine's off shows")

    def test_envelope_handles_move_by_key_and_follow_the_engine(self):
        for tab, testid, pid, key, direction in HANDLES:
            with self.subTest(handle=testid):
                self.client.click(testid=f"tab-env-{tab}")
                time.sleep(0.3)
                # From the middle of its way: at an end a key one way has nothing to move.
                self.engine_set(pid, 0.5 if pid in LEVELS else 0.0 if pid in BENDS else 0.2)
                before = engine_value(pid)
                for _ in range(3):
                    self.client.key(key, testid=testid)
                time.sleep(0.4)
                after = engine_value(pid)
                self.assertGreater(direction * (after - before), 0.0, f"{testid}: {key} moved {before} to {after}")
                # Back to its default by Home, and the handle shows what the engine holds.
                self.client.key("Home", testid=testid)
                time.sleep(0.4)
                self.assertAlmostEqual(engine_defaults()[pid], engine_value(pid), places=6, msg=f"{testid}: Home")
                if testid not in ("handle-fenv-decay", "handle-menv-decay"):  # these two say the sustain, which they set as well
                    self.assertAlmostEqual(engine_value(pid), float(self.state(testid)["value"]), places=4, msg=f"{testid} shows it")


class HandlesByPointer(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.client = UITestClient()
        cls.addClassCleanup(cls.client.close)
        cls.ws = ws_connect()
        start_drain(cls.ws)
        cls.adapter = TransportAdapter(lambda text: ws_send_text(cls.ws, text), client=cls.client, fixture=load_fixture("worldsynth"))
        cls.adapter.build_param_map()

    def test_each_bend_goes_where_the_suites_need_it(self):
        fixture = self.adapter.fixture["ui_points"]
        for number in (279, 284, 295, 296):
            step = None
            for wanted in (0.0, fixture[number]["home"], -0.6, 0.5, -1.0, 1.0, fixture[number]["home"]):
                with self.subTest(number=number, wanted=wanted):
                    self.adapter.set_param(number, wanted)
                    self.adapter.flush_ui()
                    held = self.adapter._read_layer(0)[number]
                    step = step or 1.0 / abs(self.client.control_state([fixture[number]["testid"]], reach=True)[fixture[number]["testid"]]["unit"])
                    print(f"  parameter {number}: asked for {wanted:.6f}, the engine holds {held:.6f}, off by {held - wanted:+.6f} (a pixel is {step:.4f})")
                    exact = wanted in (0.0, fixture[number]["home"])
                    self.assertAlmostEqual(held, wanted, delta=1e-6 if exact else step + 1e-6)
        self.assertEqual(self.adapter.ledger.errors, [])

    def test_a_handle_stays_under_the_pointer(self):
        """The decay handle of two envelopes is taken to the right and down: where the engine's decay and sustain put
        it on the screen against where the pointer is. The window stands at its own size here, close to the shape of
        the drawing; fields of other shapes are in ui/tests/drawing.test.ts."""
        def width(seconds):
            return math.log(1 + seconds / 0.01) / math.log(1 + 10 / 0.01) * 70.0

        self.client.click(testid="tab-env-flt")
        unit = self.client.control_state(["handle-fenv-curve"], reach=True)["handle-fenv-curve"]["unit"]
        scale = abs(unit) / 30.0  # pixels for a unit of the drawing; the two drawings have one size
        for tab, testid, decay, sustain in (("flt", "handle-fenv-decay", 275, 276), ("amp", "handle-env-decay", 41, 42)):
            with self.subTest(handle=testid):
                self.client.click(testid=f"tab-env-{tab}")
                for number, value in ((decay, 0.1), (sustain, 0.8)):
                    ws_send_text(self.ws, json.dumps({"cmd": "set_param", "id": number, "val": value}))
                time.sleep(0.5)
                size = self.client.control_state([testid], reach=True)[testid]["height"]
                across, down = 34.0, 12.0
                self.client.draw([[0.5, 0.5], [0.5 + across / size, 0.5 + down / size]], testid=testid)
                time.sleep(0.4)
                x = (width(engine_value(decay)) - width(0.1)) * scale
                y = (0.8 - engine_value(sustain)) * 63.0 * scale
                print(f"  {testid}: the pointer moved {across:.0f} across and {down:.0f} down, the handle {x:.2f} and {y:.2f} pixels")
                self.assertAlmostEqual(x, across, delta=1.01)
                self.assertAlmostEqual(y, down, delta=1.01)


if __name__ == "__main__":
    unittest.main()
