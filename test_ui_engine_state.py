#!/usr/bin/env python3
"""Do the selects, radios and switches of the UI show what the engine holds?

End-to-end: needs the engine and one UI window with the test harness (the
appliance's engine, or one on the machine of the UI: WORLDSYNTH_WS_HOST,
or both on this machine). Each case sets parameters in the engine
over a second, raw WebSocket. The UI hears of them as another client's
values (`param_values` without `full`, #537), as of a second UI, a suite,
MIDI or the scene morph; `sync_params` answers only the raw client. Then the
test reads what each control shows. Before #539 only the knobs followed:
29 selects, switches and pills kept the choice they were made with.

Run: WORLDSYNTH_WS_HOST=127.0.0.1 python3 -m unittest test_ui_engine_state -v
"""
import json
import time
import unittest

from audio_ears.core.ws import ws_connect, ws_send_text
from ui_test import UITestClient

# (what, engine parameters, test id of the control, what it has to show)
CASES = [
    ("osc 1 waveform", [(10, 3)], "select-osc-1-waveform", {"text": "Triangle"}),
    ("osc 2 waveform", [(15, 1)], "select-osc-2-waveform", {"text": "Saw"}),
    ("osc 3 engine", [(20, 6)], "select-osc-3-engine", {"text": "FM"}),
    ("osc 1 phase mode", [(7, 1)], "radio-osc-1-phase-random", {"on": True}),
    ("osc 2 phase mode", [(8, 2)], "radio-osc-2-phase-free", {"on": True}),
    ("osc 2 sync", [(34, 1)], "btn-osc-2-sync", {"on": True}),
    ("osc 3 ring", [(37, 1)], "btn-osc-3-ring", {"on": True}),
    ("osc 1 unison curve", [(158, 2)], "select-osc-1-uni-curve", {"index": 2}),
    ("osc 1 warp 1", [(140, 3)], "select-osc-1-warp-1", {"text": "Mirror"}),
    ("osc 2 warp 2", [(198, 7)], "select-osc-2-warp-2", {"text": "Fold"}),
    ("osc 2 cross modulation", [(146, 1)], "select-osc-2-xmod-mode", {"text": "PM"}),
    ("sub shape", [(26, 2)], "select-osc-sub-shape", {"text": "Triangle"}),
    ("sub octave", [(194, 2)], "select-osc-sub-octave", {"text": "-3"}),
    ("filter type", [(30, 6)], "select-filter-1-type", {"text": "K35"}),
    ("filter power off", [(28, 1)], "btn-filter-power", {"on": False}),
    ("LFO waveform", [(50, 3)], "select-lfo-waveform", {"text": "Triangle"}),
    ("LFO retrigger", [(55, 1)], "radio-lfo-retrig-sync", {"on": True}),
    ("LFO polarity", [(57, 1)], "radio-lfo-polar-uni", {"on": True}),
    ("LFO sync", [(53, 1)], "btn-lfo-sync", {"on": True}),
    ("LFO destination cutoff off", [(220, -1), (222, 0.0)], "btn-lfo-dest-cut", {"on": False}),
    ("LFO destination pitch on", [(226, 0), (227, 2), (228, 1.0)], "btn-lfo-dest-pit", {"on": True}),
    ("LFO destination resonance on, its route in the sixth slot", [(235, 0), (236, 1), (237, 0.5)], "btn-lfo-dest-res", {"on": True}),
    ("LFO ratio", [(54, 2)], "select-lfo-ratio", {"index": 2}),
    ("LFO bus", [(122, 1)], "select-lfo-bus", {"index": 1}),  # lfo_bus; 130 is the second LFO's waveform
    ("matrix cell LFO 1 to pitch", [], "cell-mod-lfo-1-pitch", {"on": True}),
    ("matrix cell velocity to level", [(235, 4), (236, 3), (237, 0.5)], "cell-mod-vel-level", {"on": True}),
    ("matrix cell LFO 1 to cutoff", [], "cell-mod-lfo-1-cutoff", {"on": False}),
    ("envelope attack", [(40, 0.25)], "knob-env-attack", {"value": 0.25}),
    ("quality tier", [(195, 1)], "btn-quality-high", {"on": True}),
    ("reverb type", [(83, 2)], "select-fx-reverb-type", {"text": "PLATE"}),
    ("reverb switch", [(61, 0.4)], "btn-fx-reverb-bypass", {"on": True}),
    ("delay switch", [(65, 0.3)], "btn-fx-delay-bypass", {"on": True}),
    ("chorus switch", [(68, 0.5)], "btn-fx-chorus-bypass", {"on": True}),
    ("stereo switch, narrowed", [(74, -0.5)], "btn-fx-stereo-bypass", {"on": True}),
    ("stereo width", [], "knob-stereo-width", {"value": -0.5}),
    ("phaser switch", [(153, 0.8)], "btn-fx-phaser-bypass", {"on": True}),
    ("phaser mix", [], "knob-phaser-mix", {"value": 0.8}),
    ("phaser rate", [(75, 2.5)], "knob-phaser-rate", {"value": 2.5}),
    # The vocoder (WP-451): its card sets the engine's vocoder, not two free numbers.
    ("vocoder mode", [(297, 1)], "select-fx-vocoder-mode", {"text": "CLEAR"}),
    ("vocoder switch", [(79, 0.6)], "btn-fx-vocoder-bypass", {"on": True}),
    ("vocoder mix", [], "knob-vocoder-mix", {"value": 0.6}),
    ("vocoder bands", [(78, 32)], "knob-vocoder-bands", {"value": 32}),
    ("vocoder formant", [(298, -5)], "knob-vocoder-formant", {"value": -5}),
    ("vocoder response", [(299, 40)], "knob-vocoder-response", {"value": 40}),
    ("phaser stages", [(77, 7.5)], "knob-phaser-stages", {"value": 7.5}),
    ("phaser feedback", [(154, -0.5)], "knob-phaser-feedback", {"value": -0.5}),
    ("distortion switch", [(72, 0.5)], "btn-fx-distortion-bypass", {"on": True}),
    ("delay mode", [(86, 1)], "pill-fx-delay-mode-p-pong", {"on": True}),
    ("delay character", [(98, 1)], "pill-fx-delay-char-tape", {"on": True}),
    ("delay freeze", [(104, 1)], "pill-fx-delay-freeze", {"on": True}),
    ("delay link off", [(85, 0)], "pill-fx-delay-link", {"on": False}),
    ("delay sync", [(87, 1)], "pill-fx-delay-sync", {"on": True}),
    ("delay resonator", [(111, 1)], "pill-fx-delay-resonator", {"on": True}),
    ("distortion mode", [(82, 2)], "select-fx-distortion-mode", {"text": "FUZZ"}),
]


def engine_send(commands):
    sock = ws_connect()
    try:
        for command in commands:
            ws_send_text(sock, json.dumps(command))
            time.sleep(0.02)
        time.sleep(0.2)
    finally:
        sock.close()


class UiShowsEngineState(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.client = UITestClient()
        for tab in ("tab-env-amp", "tab-filter-1", "tab-lfo-lfo"):  # a reset leaves open what is open
            cls.client.click(testid=tab)
        engine_send([{"cmd": "reset"}])
        time.sleep(2.0)
        params = [{"cmd": "set_param", "id": pid, "val": val} for _, pairs, _, _ in CASES for pid, val in pairs]
        params.append({"cmd": "set_param", "id": 49, "val": 1})  # filter routing: parallel
        params.append({"cmd": "set_param", "id": 44, "val": 2})  # filter 2 type
        params.append({"cmd": "set_param", "id": 112, "val": 1 / 3})  # arpeggiator mode: down
        params.append({"cmd": "set_param", "id": 113, "val": 2 / 3})  # arpeggiator octaves: 2
        params.append({"cmd": "set_param", "id": 120, "val": 2})  # chaos type
        engine_send(params + [{"cmd": "sync_params"}])
        time.sleep(3.0)
        cls.states = cls.client.control_state([tid for _, _, tid, _ in CASES])
        # The routing buttons only exist on the second filter tab.
        cls.client.click(testid="tab-filter-2")
        time.sleep(0.5)
        cls.routing = cls.client.control_state(["radio-filter-routing-ser", "radio-filter-routing-par"])
        cls.filter2 = cls.client.control_state(["select-filter-2-type"])
        cls.client.click(testid="tab-filter-1")
        # The arpeggiator lives in the bottom view.
        cls.client.click(testid="btn-header-arp")
        time.sleep(0.6)
        cls.arp = cls.client.control_state(["radio-arp-mode-down", "radio-arp-mode-up", "radio-arp-octave-2"])
        cls.client.click(testid="btn-header-keys")
        # Another view of the LFO section; opening it routes nothing (since the tabs change no parameter).
        cls.client.click(testid="tab-lfo-chaos")
        time.sleep(0.6)
        cls.chaos = cls.client.control_state(["select-chaos-type"])
        cls.client.click(testid="tab-lfo-lfo")

    @classmethod
    def tearDownClass(cls):
        try:
            engine_send([{"cmd": "reset"}])
        finally:
            cls.client.close()

    def test_every_control_shows_the_engine_state(self):
        wrong = []
        for what, _, testid, expected in CASES:
            shown = self.states.get(testid)
            if shown is None:
                wrong.append(f"{what}: control {testid} is not in the UI")
                continue
            for key, value in expected.items():
                if shown.get(key) != value:
                    wrong.append(f"{what}: {testid} shows {key}={shown.get(key)!r}, engine says {value!r}")
        self.assertEqual([], wrong, "\n" + "\n".join(wrong))

    def test_filter_routing_shows_the_engine_state(self):
        self.assertIs(True, (self.routing.get("radio-filter-routing-par") or {}).get("on"))
        self.assertIs(False, (self.routing.get("radio-filter-routing-ser") or {}).get("on"))
        self.assertEqual(2, (self.filter2.get("select-filter-2-type") or {}).get("index"))

    def test_arpeggiator_shows_the_engine_state(self):
        self.assertIs(True, (self.arp.get("radio-arp-mode-down") or {}).get("on"))
        self.assertIs(False, (self.arp.get("radio-arp-mode-up") or {}).get("on"))
        self.assertIs(True, (self.arp.get("radio-arp-octave-2") or {}).get("on"))

    def test_chaos_type_shows_the_engine_state(self):
        self.assertEqual(2, (self.chaos.get("select-chaos-type") or {}).get("index"))


if __name__ == "__main__":
    unittest.main()
