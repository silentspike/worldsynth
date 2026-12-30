#!/usr/bin/env python3
"""Do SYNC and CLK OUT in the header switch the engine's MIDI clock, and show it when another client does?

End-to-end: needs the standalone and one UI window with the test harness (WORLDSYNTH_WS_HOST). The switches are
kept in the settings file of the engine; they are put back as they were found.

Run: WORLDSYNTH_WS_HOST=127.0.0.1 python3 -m unittest test_ui_clock -v
"""
import json
import time
import unittest

from audio_ears.core.ws import ws_connect, ws_recv, ws_send_text
from ui_test import UITestClient

SWITCHES = {"follow": "btn-clock-sync", "send": "btn-clock-out"}


def engine_says(*commands: dict) -> dict:
    """The engine's own `clock_state` after `commands`, over a connection of its own: an open one holds older answers."""
    sock = ws_connect()
    try:
        for command in (*commands, {"cmd": "clock_get"}):
            ws_send_text(sock, json.dumps(command))
        # Each command is answered with the state; the last answer is the one after all of them.
        said, until = None, time.monotonic() + 3.0
        while time.monotonic() < until:
            data = ws_recv(sock, timeout=0.3)
            if data and b"clock_state" in data:
                said = json.loads(data)
                until = min(until, time.monotonic() + 0.3)
    finally:
        sock.close()
    if said is None:
        raise AssertionError("the engine does not answer clock_get")
    return said


class ClockInTheUi(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        found = engine_says()
        cls.addClassCleanup(lambda: engine_says({"cmd": "clock_set", **{name: found[name] for name in SWITCHES}}))
        cls.c = UITestClient()
        cls.addClassCleanup(cls.c.close)

    def setUp(self):
        engine_says({"cmd": "clock_set", "follow": False, "send": False, "save": False})
        time.sleep(0.3)

    def shown(self) -> dict:
        states = self.c.control_state(list(SWITCHES.values()))
        return {name: states[testid]["on"] for name, testid in SWITCHES.items()}

    def test_a_click_switches_the_engine_and_only_what_it_stands_for(self):
        for name, testid in SWITCHES.items():
            for on in (True, False):
                with self.subTest(switch=testid, on=on):
                    self.c.click(testid=testid)
                    time.sleep(0.3)
                    want = {**dict.fromkeys(SWITCHES, False), name: on}
                    said = engine_says()
                    self.assertEqual(want, {n: said[n] for n in SWITCHES})
                    self.assertEqual(want, self.shown())

    def test_what_another_client_switches_is_shown(self):
        for name in SWITCHES:
            for on in (True, False):
                with self.subTest(switch=name, on=on):
                    engine_says({"cmd": "clock_set", name: on, "save": False})
                    time.sleep(0.3)
                    self.assertEqual({**dict.fromkeys(SWITCHES, False), name: on}, self.shown())


if __name__ == "__main__":
    unittest.main()
