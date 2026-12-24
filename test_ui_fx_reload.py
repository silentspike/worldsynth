#!/usr/bin/env python3
"""After a reload of the page the eight effect cards show what the engine holds: every knob, choice and switch, on two layers.

End-to-end: needs the engine and one UI window with the test harness. Every parameter of the cards is set over a second
connection, the page is made anew, and then both are held against what was set: what each control SHOWS and what the
engine says it holds. A page that wrote its own values into the engine as it was made would agree with it. No value is the
one a page that heard nothing would show: each of the parameters is off its default on a layer that shows it.

Run: WORLDSYNTH_WS_HOST=127.0.0.1 python3 -m unittest test_ui_fx_reload -v
"""
import json
import time
import unittest

from audio_ears.core.ws import engine_param_values, start_drain, ws_connect, ws_send_text
from ui_test import UITestClient

# The mix of every effect by the name of its card: its switch is on where that is not zero.
MIX = {"reverb": 61, "delay": 65, "chorus": 68, "distortion": 72, "stereo": 74, "phaser": 153, "formant": 81, "vocoder": 79}
TIME_L, TIME_R, LINK, SYNC, DIVISION, RESONATOR = 66, 84, 85, 87, 108, 111

# Layer A: every effect on, the delay in milliseconds, its two times apart.
ON = {
    61: 0.42, 62: 0.81, 63: 0.23, 64: 0.71, 83: 3,  # reverb
    65: 0.37, TIME_L: 180, TIME_R: 310, 67: 0.62, LINK: 0, 86: 1, SYNC: 0, 96: 3400, 97: 240, 98: 2, 99: 0.55, 101: 0.45,  # delay
    102: 0.35, 103: 0.65, 104: 1, 105: -5, 106: 2.5, 107: 0.28, DIVISION: 4, 109: 0.33, 110: 7, RESONATOR: 0,
    68: 0.64, 69: 3.1, 70: 0.83,  # chorus
    71: 0.27, 72: 0.77, 73: 0.16, 82: 5,  # distortion
    74: -0.4,  # stereo
    75: 1.7, 76: 0.88, 77: 7.5, 153: 0.58, 154: -0.6,  # phaser
    78: 31, 79: 0.69, 297: 1, 298: -4, 299: 60, 370: 0.18, 371: 0.36,  # vocoder
    80: 0.57, 81: 0.34, 213: -0.7, 214: 0.45,  # formant
}
# Layer B: every effect off, the delay in note values and as a resonator, its times linked. No value is the one of A.
OFF = {
    **{mix: 0.0 for mix in MIX.values()},
    62: 0.14, 63: 0.77, 64: 0.12, 83: 1,  # reverb
    TIME_L: 20, TIME_R: 20, 67: 0.21, LINK: 1, 86: 3, SYNC: 1, 96: 9100, 97: 1300, 98: 3, 99: 0.26, 101: 0.83,  # delay
    102: 0.72, 103: 0.17, 104: 0, 105: 4, 106: 6.4, 107: 0.74, DIVISION: 5, 109: 0.61, 110: -3, RESONATOR: 1,
    69: 0.35, 70: 0.24,  # chorus
    71: 0.91, 73: 0.88, 82: 2,  # distortion
    75: 0.08, 76: 0.31, 77: 10.5, 154: 0.45,  # phaser
    78: 12, 297: 0, 298: 9, 299: 150, 370: 0.93, 371: 0.64,  # vocoder
    80: 0.22, 213: 0.6, 214: -0.3,  # formant
}
SET = {"A": ON, "B": OFF}
# What a card does not show while another of its controls stands so: the times in note values, the note values in milliseconds.
HIDDEN = {"A": {DIVISION}, "B": {TIME_L, TIME_R}}


def shown_by(controls: list[dict], first: int) -> tuple[dict[int, float], dict[str, bool]]:
    """What the cards show of the layer whose numbers begin at `first`: the value of every parameter, and every switch."""
    values: dict[int, float] = {}
    switches = {c["testid"].split("-")[2]: c["pressed"] for c in controls if (c["testid"] or "").startswith("btn-fx-") and c["testid"].endswith("-bypass")}
    for control in controls:
        numbers = [number - first for number in control["params"]]
        if len(numbers) != 1 or numbers[0] not in ON or (control["testid"] or "").endswith("-bypass"):
            continue
        if control["kind"] in ("value", "select"):
            values[numbers[0]] = control["shows"][0]
        elif control["kind"] == "toggle":
            values[numbers[0]] = (control["sets"] if control["pressed"] else control["off"])[0]
        elif control["kind"] == "choice" and control["pressed"]:
            values[numbers[0]] = control["sets"][0]
    return values, switches


class EffectCardsAfterAReload(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.client = UITestClient()
        cls.addClassCleanup(cls.client.close)
        sock = ws_connect()
        cls.addClassCleanup(sock.close)
        start_drain(sock)
        cls.addClassCleanup(cls.client.init)
        for _ in range(3):
            cls.client.init()
        cls.default = engine_param_values(list(ON))
        for index, state in enumerate(SET.values()):
            for number, value in state.items():
                ws_send_text(sock, json.dumps({"cmd": "set_param", "id": 1000 * index + number, "val": value}))
                time.sleep(0.01)
        time.sleep(0.5)
        cls.before = cls.client.get_state()["full_sync_epoch"]
        cls.client.reload()
        deadline = time.monotonic() + 15
        while (epoch := cls.client.get_state().get("full_sync_epoch", 0)) < 1 and time.monotonic() < deadline:
            time.sleep(0.1)
        cls.after = epoch
        time.sleep(1.0)
        cls.held, cls.shown, cls.switches = {}, {}, {}
        for index, layer in enumerate("AB"):
            cls.client.click(testid=f"radio-layer-{layer.lower()}", instant=True)
            time.sleep(0.5)
            cls.held[layer] = engine_param_values(list(ON), layer=index)
            cls.shown[layer], cls.switches[layer] = shown_by(cls.client.controls(), 1000 * index)

    def test_the_page_was_made_anew_and_wrote_nothing_into_the_engine(self):
        self.assertTrue(1 <= self.after < self.before, (self.before, self.after))
        for layer, state in SET.items():
            wrong = {number: (self.held[layer].get(number), value) for number, value in state.items()
                     if abs(self.held[layer].get(number, 1e9) - value) > 1e-4 * max(1.0, abs(value))}
            self.assertEqual({}, wrong, f"layer {layer}: held, set")

    def test_every_control_of_every_card_shows_what_was_set(self):
        for layer, state in SET.items():
            self.assertEqual(set(state) - HIDDEN[layer], set(self.shown[layer]), f"layer {layer}: the parameters the cards show")
            wrong = {number: (shown, state[number]) for number, shown in self.shown[layer].items()
                     if abs(shown - state[number]) > 1e-3 * max(1.0, abs(state[number]))}
            self.assertEqual({}, wrong, f"layer {layer}: shown, set")

    def test_no_parameter_stands_at_its_default_wherever_it_is_shown(self):
        self.assertEqual(set(ON), set(self.default))
        told_apart = {number for layer, state in SET.items() for number, value in state.items()
                      if number not in HIDDEN[layer] and abs(value - self.default[number]) > 0.04}
        self.assertEqual(set(ON), told_apart)
        # Nor is the value of one layer the one of the other: a page that shows A's cards for B would pass.
        self.assertEqual(set(ON), set(OFF))
        self.assertEqual({}, {number: value for number, value in ON.items() if abs(value - OFF[number]) <= 0.04})

    def test_every_switch_is_on_where_the_engine_has_a_mix_and_off_where_it_has_none(self):
        self.assertEqual({"A": dict.fromkeys(MIX, True), "B": dict.fromkeys(MIX, False)}, self.switches)


if __name__ == "__main__":
    unittest.main()
