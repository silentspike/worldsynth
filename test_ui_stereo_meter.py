#!/usr/bin/env python3
"""The stereo meter of the quality meter shows the stereo image the engine measured.

End-to-end: needs the engine and one UI window with the test harness.
The engine's metering frame carries the correlation of the two channels and
the side against mid in dB at its end (stereo_meter.zig); the test reads it on a connection of its own and compares what the meter
shows: silence, a note in the centre (the same in both channels), and the
note panned hard left (nothing in common, side as loud as mid).

Run: WORLDSYNTH_WS_HOST=127.0.0.1 WORLDSYNTH_WS_PORT=9190 python3 -m unittest test_ui_stereo_meter -v
"""
import json
import math
import struct
import time
import unittest

from audio_ears.core.ws import start_drain, ws_connect, ws_send_text
from ui_test import UITestClient

OSC1_PAN = 14
# ws_server.zig METERING_STEREO_AT: after the grains (count + 64 grains of four f32).
STEREO_AT = 4160 + 3 * 128 * 4 + 8 * 4 + 4 + 64 * 4 * 4


def frame_stereo(seconds: float = 3.0):
    """(correlation, width dB) of the metering now; NaN when the interval was silent.

    On a connection of its own: one that stays open holds the frames sent
    since the last look, and the next one read from it is older than the note.
    """
    sock = ws_connect()
    try:
        return next_stereo(sock, seconds)
    finally:
        sock.close()


def next_stereo(sock, seconds: float):
    def exactly(n):
        buf = b""
        while len(buf) < n:
            chunk = sock.recv(n - len(buf))
            if not chunk:
                raise OSError("closed")
            buf += chunk
        return buf
    deadline = time.time() + seconds
    sock.settimeout(seconds)
    while time.time() < deadline:
        head = exactly(2)
        length = head[1] & 0x7F
        if length == 126:
            length = struct.unpack(">H", exactly(2))[0]
        elif length == 127:
            length = struct.unpack(">Q", exactly(8))[0]
        data = exactly(length)
        if head[0] & 0x0F == 2 and len(data) >= STEREO_AT + 8:
            return struct.unpack_from("<2f", data, STEREO_AT)
    raise AssertionError("no metering frame with the stereo image")


def shown(client):
    states = client.control_state(["label-stereo-correlation", "label-stereo-width"])
    return ((states.get("label-stereo-correlation") or {}).get("text", "").strip(),
            (states.get("label-stereo-width") or {}).get("text", "").strip())


class StereoMeter(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.client = UITestClient()
        cls.sock = ws_connect()
        start_drain(cls.sock)

    @classmethod
    def tearDownClass(cls):
        try:
            cls.client.note_off(60)
            ws_send_text(cls.sock, json.dumps({"cmd": "reset"}))
            cls.sock.close()
        finally:
            cls.client.close()

    def settle(self):
        time.sleep(0.9)  # the half second the figures are taken over, the UI's next frames
        corr, width = frame_stereo()
        self.assert_inside_its_strip()
        return corr, width, shown(self.client)

    def assert_inside_its_strip(self):
        """The text of a figure is there when the window cuts it off: every part has to lie inside the panel."""
        layout = self.client.get_layout()
        strip = layout["strip-buffer"]
        for part in ("meter-stereo", "label-stereo-correlation", "label-stereo-width"):
            box = layout.get(part)
            self.assertIsNotNone(box, f"{part} is not in the window")
            self.assertGreaterEqual(box["x"], strip["x"], f"{part} begins left of its panel")
            self.assertLessEqual(box["x"] + box["w"], strip["x"] + strip["w"], f"{part} ends right of its panel: {box} in {strip}")

    def test_silence_centre_and_hard_left(self):
        ws_send_text(self.sock, json.dumps({"cmd": "reset"}))
        time.sleep(0.5)
        corr, width, (text, wtext) = self.settle()
        self.assertTrue(math.isnan(corr) and math.isnan(width), f"silence measured as {corr}, {width}")
        self.assertEqual(("–", "W –"), (text, wtext))

        self.client.note_on(60, 100)
        corr, width, (text, wtext) = self.settle()
        self.assertGreater(corr, 0.99, "a centred note is the same in both channels")
        self.assertEqual(-60.0, width, "and has no side")
        self.assertAlmostEqual(corr, float(text), delta=0.02, msg=f"the meter shows {text}")
        self.assertEqual("W mono", wtext)

        ws_send_text(self.sock, json.dumps({"cmd": "set_param", "id": OSC1_PAN, "val": -1.0}))
        corr, width, (text, wtext) = self.settle()
        self.assertLess(abs(corr), 0.05, f"hard left: nothing in common, measured {corr}")
        self.assertLess(abs(width), 1.0, f"hard left: side as loud as mid, measured {width} dB")
        self.assertAlmostEqual(corr, float(text), delta=0.02, msg=f"the meter shows {text}")
        self.assertEqual(f"W {round(width):+d}" if round(width) != 0 else "W 0", wtext)


if __name__ == "__main__":
    unittest.main()
