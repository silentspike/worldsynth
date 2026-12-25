#!/usr/bin/env python3
"""The number fields and handles that set one parameter each, at the running window: the notes of the chord, the routes of
the FM matrix, the order of the effects, the beats of a gesture, the place in the morph space.

By hand: python3 -m unittest test_ui_number_fields -v (the engine and the window have to run).
"""
import json
import time
import unittest

from ui_test import UITestClient

from audio_ears.core.fixtures import load_fixture
from audio_ears.core.fx_order import order_number
from audio_ears.core.transport import TransportAdapter
from audio_ears.core.ws import engine_param_values, start_drain, ws_connect, ws_send_text

FM, OSC1_ENGINE, BEATS, CHORD_ON = 6, 10, 127, 258
FM_ROUTES, CHORD, ORDER, MORPH_X, MORPH_Y, MORPH_ON = range(181, 190), range(259, 264), 264, 210, 211, 212


class NumberFields(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.client = UITestClient()
        cls.addClassCleanup(cls.client.close)
        cls.ws = ws_connect()
        start_drain(cls.ws)
        cls.addClassCleanup(cls.ws.close)
        cls.addClassCleanup(lambda: ws_send_text(cls.ws, json.dumps({"cmd": "reset"})))

    def setUp(self):
        ws_send_text(self.ws, json.dumps({"cmd": "reset"}))
        time.sleep(0.6)

    def send(self, number, value):
        ws_send_text(self.ws, json.dumps({"cmd": "set_param", "id": number, "val": value}))

    def held(self, numbers):
        time.sleep(0.3)
        values = engine_param_values(list(numbers))
        return [round(values[number], 4) for number in numbers]

    def test_each_note_of_the_chord_goes_two_octaves_up_and_down(self):
        if self.client.control_state(["field-chord-note-2"])["field-chord-note-2"] is None:
            self.client.click(testid="btn-header-chord")
        for n, interval in enumerate((3, 7, 10, 14, -12)):
            self.client.set_knob(testid=f"field-chord-note-{n + 2}", value=interval)
        self.assertEqual([3, 7, 10, 14, -12], self.held(CHORD))
        self.client.screenshot("chord-number-fields")
        self.client.dblclick(testid="field-chord-note-6")
        self.client.fill("field-chord-note-6-typed", "-24")
        self.client.key("Enter", testid="field-chord-note-6-typed")
        self.assertEqual([3, 7, 10, 14, -24], self.held(CHORD))
        # A gap stays where it is when the chord is turned off and on, and without a note the memory shows none.
        self.client.set_knob(testid="field-chord-note-2", value=0)
        for on in (1.0, 0.0, 1.0):
            self.client.click(testid="btn-chord-on")
            self.assertEqual([on, 0, 7, 10, 14, -24], self.held([CHORD_ON, *CHORD]))
        for n in range(5):
            self.client.set_knob(testid=f"field-chord-note-{n + 2}", value=0)
        self.assertEqual([1.0, 0, 0, 0, 0, 0], self.held([CHORD_ON, *CHORD]))
        self.assertFalse(self.client.control_state(["radio-chord-type-maj"])["radio-chord-type-maj"]["on"])

    def test_each_route_of_the_fm_matrix_is_set_and_taken_out(self):
        self.send(OSC1_ENGINE, FM)
        time.sleep(0.4)
        names = [f"handle-fm-{a}-{b}" for a in "abc" for b in "abc"]
        for n, name in enumerate(names):
            self.client.set_knob(testid=name, value=1.25 + n / 2)
        self.assertEqual([1.25 + n / 2 for n in range(9)], self.held(FM_ROUTES))
        self.client.key("Home", testid=names[0])
        self.client.dblclick(testid=names[8])
        self.assertEqual([0.0, *(1.25 + n / 2 for n in range(1, 8)), 0.0], self.held(FM_ROUTES))
        self.client.screenshot("fm-routes-set")

    def test_the_chips_of_the_effects_are_dragged_to_an_order(self):
        adapter = TransportAdapter(lambda text: ws_send_text(self.ws, text), client=self.client, fixture=load_fixture())
        for order in ((0, 6, 2, 3, 4, 5, 1, 7), (7, 6, 5, 4, 3, 2, 1, 0), tuple(range(8))):
            adapter.set_param(ORDER, order_number(order))
            adapter.flush_ui()
            self.assertEqual([], adapter.ledger.errors)
            self.assertEqual([order_number(order)], self.held([ORDER]))
        self.send(ORDER, 50000)  # the number of no order: shown as the fixed one, whose number is 0
        time.sleep(0.3)
        adapter.set_param(ORDER, 0)
        adapter.flush_ui()
        self.assertEqual(([], [0]), (adapter.ledger.errors, self.held([ORDER])))

    def test_the_gesture_lasts_the_beats_that_are_set(self):
        self.client.set_knob(testid="field-mod-beats", value=6)
        self.assertEqual([6], self.held([BEATS]))
        self.assertTrue(self.client.control_state(["btn-mod-sync"])["btn-mod-sync"]["on"])
        self.client.screenshot("gesture-beats")
        self.client.click(testid="btn-mod-sync")  # nothing is recorded: off all the same
        self.assertEqual([0], self.held([BEATS]))
        self.assertFalse(self.client.control_state(["btn-mod-sync"])["btn-mod-sync"]["on"])

    def test_the_place_in_the_morph_space_is_typed_once_its_scenes_are_there(self):
        for scene in range(4):
            ws_send_text(self.ws, json.dumps({"cmd": "scene_save", "idx": scene}))
        time.sleep(0.4)
        self.send(MORPH_ON, 1)
        self.client.click(testid="btn-header-morph")
        try:
            time.sleep(0.3)
            self.client.set_knob(testid="field-scene-morph-x", value=0.234)
            self.client.set_knob(testid="field-scene-morph-y", value=0.765)
            self.assertEqual([0.234, 0.765], self.held([MORPH_X, MORPH_Y]))
            self.client.screenshot("morph-number-fields")
            # Led one after the other while the morph still glides, each is where it was led: the engine tells its values
            # while it glides, and one from before does not stand in for what is asked for.
            for n in range(20):
                self.client.set_knob(testid="field-scene-morph-x", value=(n + 1) % 2)
                self.client.set_knob(testid="field-scene-morph-y", value=0.1)
                deadline = time.monotonic() + 1.0
                while engine_param_values([MORPH_Y])[MORPH_Y] != 0.1 and time.monotonic() < deadline:
                    pass
                self.client.set_knob(testid="field-scene-morph-y", value=0)
                self.assertEqual([(n + 1) % 2, 0], self.held([MORPH_X, MORPH_Y]), f"round {n}")
        finally:
            self.client.click(testid="btn-morph-close")
            self.send(MORPH_ON, 0)


if __name__ == "__main__":
    unittest.main()
