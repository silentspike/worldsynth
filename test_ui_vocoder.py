#!/usr/bin/env python3
"""The vocoder's card against the engine (WP-451, WP-540).

End-to-end: needs the engine (with the vocoder and its modulator input) and
one UI window with the test harness. The engine reads the modulator file: on
another machine it gets a copy. The card is worked as a hand works it; what it sets
is read back from the engine over a second connection.

Run: WORLDSYNTH_WS_HOST=127.0.0.1 python3 -m unittest test_ui_vocoder -v
"""
import json
import tempfile
import time
import unittest
import wave
from pathlib import Path

from audio_ears.core.capture import for_the_engine, remove_for_the_engine
from audio_ears.core.ws import engine_param_values, ws_connect, ws_send_text
from ui_test import UITestClient

BANDS, MIX, MODE, FORMANT, RESPONSE, SIBILANCE, FLATTEN = 78, 79, 297, 298, 299, 370, 371
FX_ORDER = 264
RATE = 48000  # the engine's rate on the desktop instance; another is refused


def engine_send(messages):
    sock = ws_connect()
    try:
        for message in messages:
            ws_send_text(sock, json.dumps(message))
            time.sleep(0.02)
    finally:
        sock.close()


def write_voice(path: Path, rate: int, seconds: float = 1.0) -> None:
    """A vowel-like buzz: a 120 Hz pulse train, 16-bit mono."""
    frames = int(seconds * rate)
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(rate)
        period = rate / 120.0
        w.writeframes(b"".join(int(9000 if (n % period) < 3 else -300).to_bytes(2, "little", signed=True) for n in range(frames)))


class VocoderCard(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # Taken back by cleanups, which run too when a step of this fails.
        cls.client = UITestClient()
        cls.addClassCleanup(cls.client.close)
        cls.tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.tmp.cleanup)
        voice, wrong_rate = Path(cls.tmp.name) / "voice.wav", Path(cls.tmp.name) / "voice-22k.wav"
        write_voice(voice, RATE)
        write_voice(wrong_rate, 22050)
        # Where the engine reads them, and the name the card shows.
        cls.voice = for_the_engine(voice)
        cls.addClassCleanup(remove_for_the_engine, cls.voice)
        cls.wrong_rate = for_the_engine(wrong_rate)
        cls.addClassCleanup(remove_for_the_engine, cls.wrong_rate)
        cls.voice_name = Path(cls.voice).name
        engine_send([{"cmd": "reset"}])
        time.sleep(1.0)

    @classmethod
    def tearDownClass(cls):
        engine_send([{"cmd": "audio_in_file", "path": "off"}, {"cmd": "reset"}])

    def label(self) -> str:
        return (self.client.control_state(["label-vocoder-input"])["label-vocoder-input"] or {}).get("text", "")

    def test_what_the_card_sets_reaches_the_engine(self):
        self.client.select(testid="select-fx-vocoder-mode", value="CLEAR")
        self.client.set_knob(testid="knob-vocoder-bands", value=32)
        self.client.set_knob(testid="knob-vocoder-formant", value=-5)
        self.client.set_knob(testid="knob-vocoder-response", value=40)
        self.client.set_knob(testid="knob-vocoder-sibilance", value=0.8)
        self.client.set_knob(testid="knob-vocoder-flatten", value=0.3)
        self.client.click(testid="btn-fx-vocoder-bypass")
        time.sleep(0.8)
        got = engine_param_values([MODE, BANDS, FORMANT, RESPONSE, SIBILANCE, FLATTEN, MIX])
        self.assertEqual(1, round(got.get(MODE, -1)))
        self.assertEqual(32, round(got.get(BANDS, -1)))
        self.assertAlmostEqual(-5, got.get(FORMANT, 99), delta=0.05)
        self.assertAlmostEqual(40, got.get(RESPONSE, -1), delta=0.5)
        self.assertAlmostEqual(0.8, got.get(SIBILANCE, -1), delta=0.005)
        self.assertAlmostEqual(0.3, got.get(FLATTEN, -1), delta=0.005)
        self.assertGreater(got.get(MIX, 0), 0.5)  # switched on: back with its mix
        # In Clear, the controls of the filter bank are marked as not in use, not hidden.
        idle = self.client.control_state(["vocoder-knob-bands", "vocoder-knob-resp", "vocoder-knob-formant"])
        self.assertIsNotNone(idle["vocoder-knob-bands"])

    def test_the_chain_has_eight_effects_and_the_vocoder_moves(self):
        chips = self.client.control_state([f"chip-fx-order-{s}" for s in
                                           ("vocoder", "distortion", "formant", "phaser", "chorus", "delay", "reverb", "stereo")])
        self.assertTrue(all(v is not None for v in chips.values()), chips)
        engine_send([{"cmd": "set_param", "id": FX_ORDER, "val": 0}])
        time.sleep(0.5)
        # The vocoder one place to the right: distortion first, then the vocoder.
        self.client.key("ArrowRight", testid="chip-fx-order-vocoder")
        time.sleep(0.6)
        # (1, 0, 2, 3, 4, 5, 6, 7): the distortion first, one smaller kind
        # behind it, so one block of the 5040 orders of the other seven.
        self.assertEqual(5040, round(engine_param_values([FX_ORDER]).get(FX_ORDER, -1)))

    def test_a_modulator_file_is_played_refused_and_ended(self):
        self.client.fill("input-vocoder-file", self.voice)
        self.client.click(testid="btn-vocoder-file-play")
        time.sleep(1.0)
        self.assertEqual(self.voice_name, self.label())
        self.client.fill("input-vocoder-file", self.wrong_rate)
        self.client.click(testid="btn-vocoder-file-play")
        time.sleep(1.0)
        self.assertEqual("the file is not at the engine's sample rate", self.label())
        self.client.fill("input-vocoder-file", self.voice + ".missing")
        self.client.click(testid="btn-vocoder-file-play")
        time.sleep(1.0)
        self.assertEqual("no such file", self.label())
        self.client.click(testid="btn-vocoder-file-off")
        time.sleep(1.0)
        self.assertEqual("live input or silence", self.label())

    def test_a_window_is_told_the_file_another_one_plays_and_names_it_after_a_reload(self):
        # From a second connection, as another window would: this one is told.
        engine_send([{"cmd": "audio_in_file", "path": self.voice}])
        time.sleep(1.0)
        self.assertEqual(self.voice_name, self.label())
        # A window that opens while the file plays.
        self.client.reload()
        time.sleep(1.0)
        self.assertEqual(self.voice_name, self.label())
        self.client.screenshot("vocoder-file-after-reload")
        engine_send([{"cmd": "audio_in_file", "path": "off"}])
        time.sleep(1.0)
        self.assertEqual("live input or silence", self.label())


if __name__ == "__main__":
    unittest.main()
