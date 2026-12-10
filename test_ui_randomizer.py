#!/usr/bin/env python3
"""The randomizer and the breeder move only what they are asked to, within its range, on the layer shown (#539).

End-to-end: needs the engine and one UI window with the test harness. What
the UI sends is logged by the harness (ws_log). The groups come from the
registry (`entry(P.x, label, group, colour)`), the ranges from the engine's
table in engine.ts (`[P.x]: { min, max, ... }`).

Before #539 the randomizer clamped every value to 0..1 (a cutoff of 0.7 Hz),
its group "Mod" moved the EQ bands, and it moved layer A whichever layer
was shown.

Run: WORLDSYNTH_WS_HOST=127.0.0.1 python3 -m unittest test_ui_randomizer -v
"""
import re
import time
import unittest
from pathlib import Path

from ui_test import UITestClient

PARAMS = Path(__file__).parent / "ui/src/lib/params"
STRIDE = 1000


def tables():
    engine = (PARAMS / "engine.ts").read_text()
    ids = {m.group(1): int(m.group(2)) for m in re.finditer(r"^\s+(\w+): (\d+),", engine, re.M)}
    ranges = {ids[m.group(1)]: (float(m.group(2)), float(m.group(3)))
              for m in re.finditer(r"\[P\.(\w+)\]: \{ min: ([-\d.e]+), max: ([-\d.e]+)", engine) if m.group(1) in ids}
    groups = {ids[m.group(1)]: m.group(2)
              for m in re.finditer(r"entry\(P\.(\w+), '[^']*', '(\w+)'", (PARAMS / "registry.ts").read_text()) if m.group(1) in ids}
    return ids, ranges, groups


class Randomizer(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.client = UITestClient()
        cls.ids, cls.ranges, cls.groups = tables()

    @classmethod
    def tearDownClass(cls):
        try:
            cls.client.click(testid="radio-layer-a")
        finally:
            cls.client.close()

    def sent_by(self, testid):
        self.client.ws_log_start("set_param")
        self.client.click(testid=testid)
        time.sleep(0.5)
        log = self.client.ws_log_stop().get("log", [])
        return [(int(e["id"]), float(e["value"])) for e in log if e.get("type") == "set_param"]

    def check(self, sent, base, group=None):
        self.assertTrue(sent, "nothing was sent")
        wrong_layer = [i for i, _ in sent if not base <= i < base + STRIDE]
        self.assertEqual([], wrong_layer, "numbers outside the layer shown")
        if group:
            other = [i - base for i, _ in sent if self.groups.get(i - base) != group]
            self.assertEqual([], other, f"parameters outside the group {group}")
        outside = [(i - base, v) for i, v in sent if (i - base) in self.ranges
                   and not self.ranges[i - base][0] <= v <= self.ranges[i - base][1]]
        self.assertEqual([], outside, "values outside the engine's range")
        cut = [v for i, v in sent if i - base == self.ids["filter_cutoff"]]
        if cut:
            self.assertGreater(cut[0], 1.0, "the cutoff clamped to 0..1")

    def test_the_filter_group_alone_on_layers_a_and_b(self):
        self.client.click(testid="radio-layer-a")
        self.client.click(testid="btn-header-rand")
        time.sleep(0.4)
        groups = ("osc", "env", "lfo", "fx")
        for g in groups:
            self.client.click(testid=f"input-rand-{g}")  # off: the filter group stays
        try:
            for layer, base in (("a", 0), ("b", STRIDE)):
                with self.subTest(layer=layer):
                    self.client.click(testid=f"radio-layer-{layer}")
                    time.sleep(0.4)
                    self.check(self.sent_by("btn-rand-go"), base, group="Filter")
        finally:
            for g in groups:
                self.client.click(testid=f"input-rand-{g}")
            self.client.click(testid="radio-layer-a")
            self.client.click(testid="btn-header-rand")

    def test_a_child_of_the_breeder_on_layer_b(self):
        self.client.click(testid="radio-layer-b")
        self.client.click(testid="btn-mod-breed")
        time.sleep(0.4)
        try:
            self.client.click(testid="btn-breed-seed")
            time.sleep(0.3)
            self.client.click(testid="btn-breed-go")
            time.sleep(0.3)
            self.check(self.sent_by("btn-breed-play-0"), STRIDE)
        finally:
            self.client.click(testid="btn-breed-to-mod")
            self.client.click(testid="radio-layer-a")


if __name__ == "__main__":
    unittest.main()
