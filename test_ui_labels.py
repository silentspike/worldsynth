#!/usr/bin/env python3
"""Controls that say what they are: the neural engine and the screen keyboard.

End-to-end: needs the engine and one UI window with the test harness.

1. The neural engine stays selectable and says it is not connected yet:
   the oscillator's list names it "Neural (not connected)" with a title, and
   its pad says "not connected".
2. Every control of the screen keyboard says in its title what it does: a key
   its note and what its height plays, the wheels, the octave buttons.

Run: WORLDSYNTH_WS_HOST=127.0.0.1 python3 -m unittest test_ui_labels -v
"""
import time
import unittest

from ui_test import TestError, UITestClient


class Labels(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.client = UITestClient()

    @classmethod
    def tearDownClass(cls):
        try:
            cls.client.select(testid="select-osc-1-engine", value="Subtractive")
            cls.client.click(testid="btn-header-osc-view")
        finally:
            cls.client.close()

    def has(self, selector: str) -> bool:
        try:
            self.client.assert_state("element_exists", True, selector=selector)
            return True
        except TestError:
            return False

    def test_the_neural_engine_is_selectable_and_says_it_is_not_connected(self):
        self.assertTrue(self.has('[data-testid="select-osc-1-engine"] option[value="Neural"][title^="Not connected yet"]'),
                        "the option says in its title that it is not connected")
        self.client.select(testid="select-osc-1-engine", value="Neural")
        time.sleep(0.5)
        shown = self.client.control_state(["select-osc-1-engine"])["select-osc-1-engine"] or {}
        self.assertEqual("Neural (not connected)", shown.get("text"), shown)
        self.client.click(testid="btn-header-neural-view")
        time.sleep(0.5)
        pad = self.client.control_state(["label-neural-not-connected"])["label-neural-not-connected"] or {}
        self.assertEqual("not connected", pad.get("text"), pad)
        self.assertTrue(self.has('[data-testid="label-neural-not-connected"][title*="no model yet"]'))
        self.client.screenshot("neural-not-connected")

    def test_the_screen_keyboard_says_what_each_control_does(self):
        # The bottom row shows one thing at a time, and another test may have left the chord there.
        self.client.click(testid="btn-header-keys")
        time.sleep(0.3)
        for selector in (
            '[data-testid="slider-kbd-pitch"][title^="Pitch wheel"]',
            '[data-testid="slider-kbd-mod"][title^="Mod wheel"]',
            '[data-testid="select-kbd-bend-range"][title^="Pitch wheel"]',
            '[data-testid="btn-kbd-octave-up"][title*="octave higher"]',
            '[data-testid="btn-kbd-octave-down"][title*="octave lower"]',
            '[data-testid="key-c4"][title^="C4: hold it and move up or down"]',
            '[data-testid="key-cs4"][title^="C#4: hold it and move up or down"]',
        ):
            self.assertTrue(self.has(selector), selector)


if __name__ == "__main__":
    unittest.main()
