#!/usr/bin/env python3
"""The switches of the eight effect cards against the engine: OFF is a mix of zero, ON the mix that card had on that layer.

End-to-end: needs the engine and one UI window with the test harness. The mixes are set over a second connection, as
another window would, the switches are clicked, and what they set is read back from the engine.

Run: WORLDSYNTH_WS_HOST=127.0.0.1 python3 -m unittest test_ui_fx_switch -v
"""
import json
import time
import unittest

from audio_ears.core.ws import engine_param_values, start_drain, ws_connect, ws_send_text
from ui_test import UITestClient

# The mix of every effect by the name of its card, and what it comes on with when none is known of it.
MIX = {"reverb": 61, "delay": 65, "chorus": 68, "distortion": 72, "stereo": 74, "phaser": 153, "formant": 81, "vocoder": 79}
FIRST = {"reverb": 0.3, "delay": 0.25, "chorus": 0.5, "distortion": 0.5, "stereo": 0.5, "phaser": 1.0, "formant": 0.7, "vocoder": 1.0}
LAYERS = {"a": 0, "b": 1}


def mix_id(card: str, layer: str) -> int:
    return MIX[card] + 1000 * LAYERS[layer]


def own_mix(card: str, layer: str) -> float:
    """A mix of its own for every card of both layers; the stereo image is made narrower."""
    value = 0.15 + 0.1 * list(MIX).index(card) + 0.04 * LAYERS[layer]
    return round(-value if card == "stereo" else value, 2)


class EffectSwitches(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.client = UITestClient()
        cls.addClassCleanup(cls.client.close)
        cls.sock = ws_connect()
        cls.addClassCleanup(cls.sock.close)
        start_drain(cls.sock)

    def setUp(self):
        self.addCleanup(self.client.init)
        self.client.init()
        self.show("a")

    def show(self, layer: str) -> None:
        self.client.click(testid=f"radio-layer-{layer}", instant=True)

    def switch(self, card: str) -> None:
        self.client.click(testid=f"btn-fx-{card}-bypass", instant=True)

    def set_mix(self, card: str, layer: str, value: float) -> None:
        ws_send_text(self.sock, json.dumps({"cmd": "set_param", "id": mix_id(card, layer), "val": value}))

    def mixes(self, layers=("a", "b")) -> dict:
        time.sleep(0.5)
        ids = {(card, layer): mix_id(card, layer) for layer in layers for card in MIX}
        got = engine_param_values(list(ids.values()))
        return {key: round(got.get(pid, 99.0), 3) for key, pid in ids.items()}

    def test_every_card_comes_back_with_the_mix_of_its_layer(self):
        own = {(card, layer): own_mix(card, layer) for layer in LAYERS for card in MIX}
        for (card, layer), value in own.items():
            self.set_mix(card, layer, value)
        self.assertEqual(own, self.mixes())
        # Off on A, off on B, and only then on again on A.
        for wanted in (dict.fromkeys(own, 0.0), own):
            for layer in LAYERS:
                self.show(layer)
                for card in MIX:
                    self.switch(card)
            self.assertEqual(wanted, self.mixes())

    def test_a_card_switched_off_comes_back_after_a_reload_and_from_another_window(self):
        """The engine keeps what each effect stood at (last_mix.zig); the page alone forgot it with the reload."""
        own = {(card, layer): own_mix(card, layer) for layer in LAYERS for card in MIX}
        for (card, layer), value in own.items():
            self.set_mix(card, layer, value)
        self.assertEqual(own, self.mixes())
        for layer in LAYERS:
            self.show(layer)
            for card in MIX:
                self.switch(card)
        self.assertEqual(dict.fromkeys(own, 0.0), self.mixes())
        self.client.reload()
        deadline = time.monotonic() + 15
        while self.client.get_state().get("full_sync_epoch", 0) < 1 and time.monotonic() < deadline:
            time.sleep(0.1)
        # Another window has the reverb of A on meanwhile, and switches it off at a mix of its own.
        for command, value in (("set_param", 0.77), ("last_mix", 0.77), ("set_param", 0.0)):
            ws_send_text(self.sock, json.dumps({"cmd": command, "id": mix_id("reverb", "a"), "val": value}))
        time.sleep(0.5)
        for layer in LAYERS:
            self.show(layer)
            for card in MIX:
                self.switch(card)
        self.assertEqual({**own, ("reverb", "a"): 0.77}, self.mixes())

    def test_after_init_a_card_does_not_bring_back_the_last_sound(self):
        for card in MIX:
            self.set_mix(card, "a", own_mix(card, "a"))
        time.sleep(0.5)
        for card in MIX:
            self.switch(card)
        self.client.init()
        for card in MIX:
            self.switch(card)
        self.assertEqual({(card, "a"): FIRST[card] for card in MIX}, self.mixes(("a",)))

    def test_undo_and_redo_of_the_switch_keep_the_mix(self):
        def step(testid):
            self.client.click(testid=testid)
            time.sleep(0.5)  # longer than the pause that ends a step of the history
            return self.mixes(("a",))[("reverb", "a")]
        for value in (0.3, 0.8):
            self.set_mix("reverb", "a", value)
            time.sleep(0.6)
            self.assertEqual(0.0, step("btn-fx-reverb-bypass"))
            if value == 0.3:
                self.assertEqual(0.3, step("btn-fx-reverb-bypass"))
        # Off at 0.8, back to 0.8, 0.3, the first off; and there on again.
        self.assertEqual([0.8, 0.3, 0.0], [step("btn-header-undo") for _ in range(3)])
        self.assertEqual(0.3, step("btn-fx-reverb-bypass"))


if __name__ == "__main__":
    unittest.main()
