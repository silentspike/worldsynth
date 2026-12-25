#!/usr/bin/env python3
"""What the player has open stays open when the engine tells its whole state, and when another layer is shown.

End-to-end: needs the engine and one UI window with the test harness.

The sections are made anew then. Each kept its open tab itself, so the
envelope went back to AMP, the filter to 1, the EQ to its first band and the
MSEG to 1, without a sign: a knob turned next went to another place than the
one that had been opened. The LFO section did this before and has its test in
test_ui_lfo.py.

Run: WORLDSYNTH_WS_HOST=127.0.0.1 python3 -m unittest test_ui_view_stays -v
"""
import time
import unittest

from ui_test import UITestClient


class ViewStays(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.client = UITestClient()

    @classmethod
    def tearDownClass(cls):
        try:
            for first in ("radio-layer-a", "btn-header-keys", "tab-env-amp", "tab-filter-1", "tab-lfo-lfo", "radio-lfo-1", "radio-eq-band-1", "btn-mseg-tab-1"):
                cls.client.click(testid=first)
            cls.client.init()
        finally:
            cls.client.close()

    def setUp(self):
        self.layer("a")  # a test that stopped early may have left B shown, and the next one began there

    def is_on(self, *names):
        return {n: (s or {}).get("on") for n, s in self.client.control_state(list(names)).items()}

    def wait_on(self, name):
        end = time.monotonic() + 5
        while time.monotonic() < end:
            if self.is_on(name)[name]:
                return
            time.sleep(0.1)
        self.fail(f"{name} did not open on a click: this says nothing of what stays")

    def stays(self, opened, first):
        """`opened` is clicked open and stays through INIT and through a look at layer B; `first` is where it went back to."""
        self.client.click(testid=opened)
        self.wait_on(opened)
        for what, act in (("INIT", self.init), ("layer B", lambda: self.layer("b")), ("layer A", lambda: self.layer("a"))):
            act()
            self.assertEqual({opened: True, first: False}, self.is_on(opened, first), f"after {what}")

    def init(self):
        self.client.init()
        time.sleep(0.5)  # the shapes and patterns come after the values

    def text(self, name):
        return (self.client.control_state([name])[name] or {}).get("text")

    def layer(self, name):
        self.client.click(testid=f"radio-layer-{name}")
        self.wait_on(f"radio-layer-{name}")
        time.sleep(0.5)

    def test_the_envelope(self):
        self.stays("tab-env-mod", "tab-env-amp")

    def test_the_tab_and_the_number_of_the_lfo(self):
        self.stays("tab-lfo-step", "tab-lfo-lfo")
        self.client.click(testid="tab-lfo-lfo")
        self.stays("radio-lfo-2", "radio-lfo-1")

    def test_the_filter(self):
        self.stays("tab-filter-2", "tab-filter-1")

    def test_the_band_of_the_eq(self):
        self.stays("radio-eq-band-6", "radio-eq-band-1")

    def test_the_mseg(self):
        self.stays("btn-mseg-tab-2", "btn-mseg-tab-1")

    def test_the_point_of_the_mseg_falls_back_to_the_last_one(self):
        self.init()
        self.client.click(testid="btn-mseg-tab-3")
        self.wait_on("btn-mseg-tab-3")
        self.client.click(testid="btn-mseg-node-add")  # four points now
        self.client.key("ArrowUp", testid="handle-mseg-node-3")
        time.sleep(0.3)
        self.assertEqual("P4", self.text("label-mseg-node"))
        self.layer("b")  # its MSEG 3 has three points
        self.assertEqual("P3", self.text("label-mseg-node"), "the fourth point is not there: the last one")
        self.init()
        self.assertEqual("P3", self.text("label-mseg-node"), "after INIT")
        self.layer("a")
        self.assertEqual("P3", self.text("label-mseg-node"), "layer A after INIT")

    def test_the_route_of_the_matrix(self):
        """Each layer has its own routes: A's waits while B is shown. Closed with the route that INIT takes away, and not opened by the next in its slot."""
        self.init()
        for _ in range(2):  # makes the route, then opens it; not one a new sound has, INIT would put it back
            self.client.click(testid="cell-mod-lfo-1-pitch")
            time.sleep(0.3)
        amount = lambda: self.client.control_state(["input-mod-amount"])["input-mod-amount"]
        self.assertIsNotNone(amount(), "a click on the route opens its amount")
        self.layer("b")
        self.assertIsNone(amount(), "layer B has no route")
        self.client.click(testid="cell-mod-vel-level")
        time.sleep(0.3)
        self.assertIsNone(amount(), "a route of layer B in the same slot was not opened by anyone")
        self.layer("a")
        self.assertIsNotNone(amount(), "layer A again: its route is open as it was")
        self.init()
        self.assertIsNone(amount(), "the route is gone")
        self.client.click(testid="cell-mod-vel-level")
        time.sleep(0.3)
        self.assertIsNone(amount(), "another route in the same slot was not opened by anyone")

    def test_the_key_frame_of_the_wavetable(self):
        self.init()
        self.client.select(testid="select-osc-1-engine", value="Wavetable")
        time.sleep(0.5)
        self.client.click(testid="btn-wavetable-key-2")
        self.wait_on("btn-wavetable-key-2")
        self.layer("b")
        self.layer("a")
        self.assertEqual({"btn-wavetable-key-2": True, "btn-wavetable-key-1": False},
                         self.is_on("btn-wavetable-key-2", "btn-wavetable-key-1"))

    def test_the_step_of_the_sequencer(self):
        """It was lost when the keyboard was shown in between, not on a whole state."""
        self.client.click(testid="btn-header-seq")
        time.sleep(0.5)
        self.client.key("ArrowRight", testid="cell-seq-step-4")
        time.sleep(0.2)
        self.assertEqual("S6", self.text("label-seq-step"))
        self.init()
        self.assertEqual("S6", self.text("label-seq-step"), "after INIT")
        self.client.click(testid="btn-header-keys")
        time.sleep(0.3)
        self.client.click(testid="btn-header-seq")
        time.sleep(0.5)
        self.assertEqual("S6", self.text("label-seq-step"), "after a look at the keyboard")
        self.client.click(testid="btn-header-keys")

    def test_how_the_breeder_breeds(self):
        """Its mode and its rate. What it bred starts over, and the rate is there only beside bred sounds: SEED first."""
        self.client.click(testid="btn-mod-breed")
        time.sleep(0.3)
        try:
            self.client.click(testid="radio-breed-mode-deep")
            self.client.click(testid="btn-breed-seed")
            self.client.fill("input-breed-mutation", "0.6")
            time.sleep(0.2)
            self.assertEqual((True, 0.6), self.breeds())
            for what, act in (("INIT", self.init), ("layer B", lambda: self.layer("b")), ("layer A", lambda: self.layer("a"))):
                act()
                self.assertIsNotNone(self.client.control_state(["btn-breed-seed"])["btn-breed-seed"], f"the breeder is closed after {what}")
                self.client.click(testid="btn-breed-seed")
                time.sleep(0.2)
                self.assertEqual((True, 0.6), self.breeds(), f"after {what}")
            self.client.click(testid="radio-breed-mode-quick")
            self.client.fill("input-breed-mutation", "0.3")
        finally:
            # Left open it stands where the matrix of the next test is.
            if self.client.control_state(["btn-breed-to-mod"])["btn-breed-to-mod"]:
                self.client.click(testid="btn-breed-to-mod")

    def breeds(self):
        rate = self.client.control_state(["input-breed-mutation"])["input-breed-mutation"] or {}
        return self.is_on("radio-breed-mode-deep")["radio-breed-mode-deep"], rate.get("value")


if __name__ == "__main__":
    unittest.main()
