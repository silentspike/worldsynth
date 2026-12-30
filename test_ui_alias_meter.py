#!/usr/bin/env python3
"""The alias meter in the spectrum shows what the measured map gives for what plays.

End-to-end: needs the engine and one UI window with the test harness. Oscillator 1 a saw with a fold (warp 1), at the
amount and the note where the map has Eco furthest above Ultra: the meter has to show the map's figure for that cell at Eco, and a lower one
at Ultra; with no note it shows nothing; with FM on oscillator 2 it names
what is not measured.

Run: WORLDSYNTH_WS_HOST=127.0.0.1 WORLDSYNTH_WS_PORT=9190 python3 -m unittest test_ui_alias_meter -v
"""
import json
import math
import pathlib
import time
import unittest

from audio_ears.core.ws import start_drain, ws_connect, ws_send_text
from ui_test import UITestClient

OSC1_ENGINE, OSC2_ENGINE, OSC2_LEVEL = 10, 15, 18
WARP1_MODE, WARP1_AMOUNT, TIER = 140, 141, 195
SAW, FM, FOLD = 1, 6, 7
MAP = json.loads((pathlib.Path(__file__).parent / "ui" / "src" / "lib" / "data" / "alias-map.json").read_text())["map"]
# The cell of the map where Eco folds back most above Ultra: a whole fold (1.0)
# has no jump at the wrap and folds nothing back at any tier.
FOLDS = MAP["warp_fold"]
AMOUNT, NOTE = max(((float(a), int(n)) for a in FOLDS for n in FOLDS[a]["eco"]
                    if FOLDS[a]["eco"][n] is not None and FOLDS[a]["ultra"][n] is not None),
                   key=lambda c: FOLDS[f"{c[0]:g}"]["eco"][str(c[1])] - FOLDS[f"{c[0]:g}"]["ultra"][str(c[1])])


def js_round(x: float) -> int:
    """As the UI rounds (Math.round: .5 up), not Python's round to even."""
    return int(math.floor(x + 0.5))


def shown(client) -> tuple[str, bool]:
    states = client.control_state(["label-alias-db", "label-alias-unmeasured"])
    return ((states.get("label-alias-db") or {}).get("text", "").strip(), states.get("label-alias-unmeasured") is not None)


class AliasMeter(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.client = UITestClient()
        cls.sock = ws_connect()
        start_drain(cls.sock)

    @classmethod
    def tearDownClass(cls):
        try:
            cls.client.note_off(NOTE)
            ws_send_text(cls.sock, json.dumps({"cmd": "reset"}))
            cls.sock.close()
        finally:
            cls.client.close()

    def engine(self, *pairs):
        for pid, val in pairs:
            ws_send_text(self.sock, json.dumps({"cmd": "set_param", "id": pid, "val": val}))
        time.sleep(0.6)

    def test_the_map_for_what_plays(self):
        ws_send_text(self.sock, json.dumps({"cmd": "reset"}))
        time.sleep(0.4)
        self.engine((OSC1_ENGINE, SAW), (WARP1_MODE, FOLD), (WARP1_AMOUNT, AMOUNT), (TIER, 0))
        self.assertEqual("–", shown(self.client)[0], "no note: nothing to judge")
        self.client.note_on(NOTE, 100)
        time.sleep(0.6)
        eco, _ = shown(self.client)
        self.assertEqual(str(js_round(MAP["warp_fold"][f"{AMOUNT:g}"]["eco"][str(NOTE)])), eco)
        self.client.note_off(NOTE)
        # A note keeps the tier it starts with: the tier first, then the key.
        self.engine((TIER, 2))
        self.client.note_on(NOTE, 100)
        time.sleep(0.6)
        ultra, unmeasured = shown(self.client)
        self.assertEqual(str(js_round(MAP["warp_fold"][f"{AMOUNT:g}"]["ultra"][str(NOTE)])), ultra)
        self.assertLess(int(ultra), int(eco), "Ultra folds back less than Eco, as measured")
        self.assertFalse(unmeasured)
        self.engine((OSC2_ENGINE, FM), (OSC2_LEVEL, 1.0))
        self.assertTrue(shown(self.client)[1], "FM on oscillator 2 is named as not measured")
        # At its widest, with the mark of what is not measured, it lies inside its panel and clear of the frame rate.
        names = ("panel-spectrum", "meter-alias", "fps-spectrum")
        states = self.client.control_state(list(names), reach=True)
        panel, meter, fps = ((states[k]["left"], states[k]["left"] + states[k]["width"]) for k in names)
        self.assertGreaterEqual(meter[0], panel[0])
        self.assertLessEqual(meter[1], fps[0], f"the meter {meter} runs into the frame rate {fps}")
        self.assertLessEqual(fps[1], panel[1])


if __name__ == "__main__":
    unittest.main()
