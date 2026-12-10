#!/usr/bin/env python3
"""Controls that say what they are: the engines that make no sound yet and the screen keyboard.

End-to-end: needs the engine and one UI window with the test harness.

1. The engines Neural and Genetic stay selectable and say that they are not
   connected yet: the oscillator's list names them so, with a title, and so
   does the pad of the neural engine.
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
            cls.client.select(testid="select-osc-1-engine", value="Subtraktiv")
            cls.client.click(testid="btn-header-osc-view")
        finally:
            cls.client.close()

    def has(self, selector: str) -> bool:
        try:
            self.client.assert_state("element_exists", True, selector=selector)
            return True
        except TestError:
            return False

    def test_a_silent_engine_is_selectable_and_says_it_is_not_connected(self):
        for engine in ("Neural", "Genetic"):
            with self.subTest(engine=engine):
                self.assertTrue(self.has(f'[data-testid="select-osc-1-engine"] option[value="{engine}"][title^="Not connected yet"]'))
                self.client.select(testid="select-osc-1-engine", value=engine)
                time.sleep(0.5)
                shown = self.client.control_state(["select-osc-1-engine"])["select-osc-1-engine"] or {}
                self.assertEqual(f"{engine} (not connected)", shown.get("text"), shown)
        self.client.click(testid="btn-header-neural-view")
        time.sleep(0.5)
        pad = self.client.control_state(["label-neural-not-connected"])["label-neural-not-connected"] or {}
        self.assertEqual("not connected", pad.get("text"), pad)
        self.assertTrue(self.has('[data-testid="label-neural-not-connected"][title*="no model yet"]'))
        self.client.screenshot("wp539-neural-not-connected")

    def test_the_screen_keyboard_says_what_each_control_does(self):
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
