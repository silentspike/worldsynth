#!/usr/bin/env python3
"""The computer keyboard plays notes only where it is meant to (#539, Keyboard.svelte).

End-to-end: needs the engine and one UI window with the test harness. What
the engine plays is read from its metering frames (the 128-bit mask of the
notes, audio_ears.core.ws.notes_playing) on a second, raw WebSocket.

Before #539 typing in a text field played notes (the 'a' of a search was a
C4), and a key held across an octave change was never released: its
release went out an octave higher and the first note hung.

Run: WORLDSYNTH_WS_HOST=127.0.0.1 python3 -m unittest test_ui_keyboard_fields -v
"""
import json
import time
import unittest

from audio_ears.core.ws import notes_playing, start_drain, ws_connect, ws_recv_metering, ws_send_text
from ui_test import UITestClient


class KeyboardFields(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.client = UITestClient()
        cls.sock = ws_connect()
        start_drain(cls.sock)

    @classmethod
    def tearDownClass(cls):
        try:
            ws_send_text(cls.sock, json.dumps({"cmd": "midi_panic"}))
            cls.sock.close()
        finally:
            cls.client.close()

    def playing(self):
        time.sleep(0.3)
        listening = ws_connect()
        try:
            return notes_playing(ws_recv_metering(listening))
        finally:
            listening.close()

    def setUp(self):
        ws_send_text(self.sock, json.dumps({"cmd": "midi_panic"}))
        self.assertEqual([], self.playing(), "the engine plays notes before the test")

    def test_typing_in_a_field_plays_no_note(self):
        self.client.click(testid="btn-header-presets")
        time.sleep(0.4)
        try:
            self.client.key("a", testid="input-preset-search", phase="down")
            typed = self.playing()
            self.client.key("a", testid="input-preset-search", phase="up")
        finally:
            self.client.click(testid="btn-preset-close")
            time.sleep(0.3)
        self.assertEqual([], typed, f"'a' held in the preset search: the engine plays {typed}")

    def test_a_key_held_across_an_octave_change_is_released(self):
        self.client.key("a", phase="down")
        held = self.playing()
        self.client.key("x")  # octave up while 'a' is down
        self.client.key("a", phase="up")
        after = self.playing()
        self.client.key("z")  # octave back
        self.assertEqual([60], held, "'a' at octave 4 plays C4")
        self.assertEqual([], after, f"after the octave change and the release of 'a' the engine plays {after}")


if __name__ == "__main__":
    unittest.main()
