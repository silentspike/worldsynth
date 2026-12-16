#!/usr/bin/env python3
"""The height on a held key of the screen keyboard reaches the engine (#541).

End-to-end: needs the engine and one UI window with the test harness. A key
is held and the pointer moves up over it; what the UI sends is logged by the
harness (ws_log, raw MIDI included). Without MPE the height is the note's
own pressure (poly aftertouch 0xA0, read per voice by the engine); with MPE
the key gets a member channel of its own and the height is its slide
(CC 74 on that channel). Before #541 the overlay showed a slide and the
strike's velocity as pressure, and nothing of it was sent.

Run: WORLDSYNTH_WS_HOST=127.0.0.1 python3 -m unittest test_ui_keyboard_expression -v
"""
import json
import time
import unittest

from audio_ears.core.ws import ws_connect, ws_send_text
from ui_test import UITestClient

def mpe_on_id() -> int:
    from pathlib import Path
    import re
    text = (Path(__file__).parent / "ui/src/lib/params/engine.ts").read_text()
    return int(re.search(r"^\s*mpe_on:\s*(\d+),", text, re.M).group(1))


def engine_send(messages):
    sock = ws_connect()
    try:
        for message in messages:
            ws_send_text(sock, json.dumps(message))
            time.sleep(0.02)
    finally:
        sock.close()


class KeyboardExpression(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.client = UITestClient()
        cls.mpe = mpe_on_id()
        # The keys share their place with the sequencer, the arpeggiator and others; drawn anew they stand at octave 4.
        cls.client.click(testid="btn-header-keys")
        time.sleep(0.3)

    @classmethod
    def tearDownClass(cls):
        try:
            engine_send([{"cmd": "set_param", "id": cls.mpe, "val": 0}, {"cmd": "midi_panic"}])
        finally:
            cls.client.close()

    def gesture(self, mpe: bool):
        engine_send([{"cmd": "set_param", "id": self.mpe, "val": 1 if mpe else 0}])
        time.sleep(0.6)
        self.client._send_and_wait("ws_log_start", filter="midi")
        self.client._send_and_wait("key_gesture", note_name="C4", heights=[0.1, 0.5, 0.9], timeout=10.0)
        log = self.client._send_and_wait("ws_log_stop").get("log", [])
        label = (self.client.control_state(["label-kbd-expression"])["label-kbd-expression"] or {}).get("text")
        return [e["bytes"] for e in log if e.get("type") == "midi"], label

    def test_without_mpe_the_height_is_the_notes_pressure(self):
        midi, label = self.gesture(mpe=False)
        # What reaches the engine first, then what the overlay says.
        pressure = [b for b in midi if b[0] == 0xA0]
        self.assertTrue(pressure, midi)
        self.assertTrue(all(b[1] == 60 for b in pressure), pressure)
        values = [b[2] for b in pressure]
        self.assertEqual(sorted(values), values)  # up the key, up the pressure
        self.assertGreaterEqual(values[-1], 100)
        self.assertFalse([b for b in midi if (b[0] & 0xF0) == 0xB0], "no CC 74 without MPE")
        self.assertEqual("Y: PRESS", label)

    def test_with_mpe_the_key_has_a_channel_and_the_height_is_its_slide(self):
        midi, label = self.gesture(mpe=True)
        ons = [b for b in midi if (b[0] & 0xF0) == 0x90 and b[1] == 60]
        self.assertEqual(1, len(ons), midi)
        channel = ons[0][0] & 0x0F
        self.assertGreaterEqual(channel, 1)  # a member channel, not the master
        slides = [b for b in midi if b[0] == (0xB0 | channel) and b[1] == 74]
        self.assertTrue(slides, midi)
        self.assertGreaterEqual(slides[-1][2], 100)
        self.assertTrue([b for b in midi if b[0] == (0x80 | channel) and b[1] == 60], "the note ends on its channel")
        self.assertEqual("Y: SLIDE", label)


if __name__ == "__main__":
    unittest.main()
