#!/usr/bin/env python3
"""The sample engine's card against the engine (#530).

End-to-end: needs the engine and one UI window with the test harness. The
engine reads the files: on another machine it gets copies. Oscillator 1 is set to the
sample engine over a second, raw WebSocket; the card has to show what the
engine holds, load a WAV file through its field and button, name it with
its length, refuse what is no file, and empty the oscillator again.

Run: WORLDSYNTH_WS_HOST=127.0.0.1 python3 -m unittest test_ui_sample -v
"""
import json
import struct
import tempfile
import time
import unittest
import wave
from pathlib import Path

from audio_ears.core import site
from audio_ears.core.capture import for_the_engine, remove_for_the_engine
from audio_ears.core.ws import engine_param_values, ws_connect, ws_send_text
from ui_test import UITestClient

OSC1_ENGINE, ENGINE_SAMPLE = 10, 13
ROOT, START, LOOP, LOOP_START, LOOP_END, XFADE = range(352, 358)


def engine_send(messages):
    sock = ws_connect()
    try:
        for message in messages:
            ws_send_text(sock, json.dumps(message))
            time.sleep(0.02)
    finally:
        sock.close()


def write_wav(path: Path, seconds: float, rate: int = 48000) -> None:
    frames = int(seconds * rate)
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes(b"".join(struct.pack("<h", int(8000 * ((n // 50) % 2 * 2 - 1))) for n in range(frames)))


class SampleCard(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # Taken back by cleanups, which run too when a step of this fails.
        cls.client = UITestClient()
        cls.addClassCleanup(cls.client.close)
        cls.tmp = tempfile.TemporaryDirectory(dir=site.work_tmp())
        cls.addClassCleanup(cls.tmp.cleanup)
        cls.wav = cls.sample("probe-sample.wav", 0.5)

    @classmethod
    def sample(cls, name: str, seconds: float) -> str:
        """Writes a file and gives the path the engine reads it under, which ends in `name`."""
        path = Path(cls.tmp.name) / name
        write_wav(path, seconds)
        there = for_the_engine(path)
        cls.addClassCleanup(remove_for_the_engine, there)
        return there

    @classmethod
    def tearDownClass(cls):
        engine_send([{"cmd": "sample_file", "layer": 0, "osc": 0, "path": None}, {"cmd": "reset"}])

    def setUp(self):
        # Before every test: one of them sends an undo, and until the engine counts a loaded file as a
        # step (#644) that undo takes back the last of these instead; the tests after it then met another engine.
        engine_send([{"cmd": "reset"}])
        time.sleep(1.0)
        engine_send([
            {"cmd": "set_param", "id": OSC1_ENGINE, "val": ENGINE_SAMPLE},
            {"cmd": "set_param", "id": ROOT, "val": 48},
            {"cmd": "set_param", "id": LOOP, "val": 2},
            {"cmd": "set_param", "id": LOOP_END, "val": 0.75},
        ])
        time.sleep(1.5)

    def state(self, *testids):
        return self.client.control_state(list(testids))

    def test_the_card_shows_what_the_engine_holds(self):
        s = self.state("select-osc-1-engine", "select-osc-1-sample-loop", "knob-osc-1-sample-root", "knob-osc-1-sample-loop-end")
        self.assertEqual("Sample", (s["select-osc-1-engine"] or {}).get("text"))
        self.assertEqual("PING-PONG", (s["select-osc-1-sample-loop"] or {}).get("text"))
        self.assertEqual(48, (s["knob-osc-1-sample-root"] or {}).get("value"))
        self.assertAlmostEqual(0.75, (s["knob-osc-1-sample-loop-end"] or {}).get("value"), places=3)
        # The sample engine takes neither warps nor unison: their controls are not on its card.
        s = self.state("select-osc-1-warp-1", "select-osc-1-uni-curve")
        self.assertIsNone(s["select-osc-1-warp-1"])
        self.assertIsNone(s["select-osc-1-uni-curve"])

    def test_the_loop_set_on_the_card_reaches_the_engine(self):
        self.client.select(testid="select-osc-1-sample-loop", value="FORWARD")
        time.sleep(0.5)
        self.assertEqual(1, round(engine_param_values([LOOP]).get(LOOP, -1)))

    def test_a_file_is_loaded_named_refused_and_emptied(self):
        self.client.fill("input-osc-1-sample-file", self.wav)
        self.client.click(testid="btn-osc-1-sample-load")
        time.sleep(1.5)
        shown = (self.state("label-osc-1-sample")["label-osc-1-sample"] or {}).get("text", "")
        self.assertIn(Path(self.wav).name, shown)
        self.assertIn("0.50 s", shown)
        self.client.fill("input-osc-1-sample-file", self.wav + ".missing")
        self.client.click(testid="btn-osc-1-sample-load")
        time.sleep(1.0)
        self.assertEqual("no such file", (self.state("label-osc-1-sample")["label-osc-1-sample"] or {}).get("text"))
        self.client.click(testid="btn-osc-1-sample-clear")
        time.sleep(1.0)
        self.assertEqual("built-in material, C4", (self.state("label-osc-1-sample")["label-osc-1-sample"] or {}).get("text"))

    def field(self) -> str:
        return (self.state("input-osc-1-sample-file")["input-osc-1-sample-file"] or {}).get("value", "")

    def test_the_path_field_shows_the_file_the_engine_holds_except_while_typed_in(self):
        # #648 review: a path typed and not loaded stayed in the field, naming a file
        # the oscillator did not play. The engine names its file's path (sample_state, #644).
        other = self.sample("other-sample.wav", 0.3)
        engine_send([{"cmd": "sample_file", "layer": 0, "osc": 0, "path": self.wav}])
        time.sleep(1.0)
        self.assertEqual(self.wav, self.field(), "the path of the file another client loaded")
        self.client.fill("input-osc-1-sample-file", "/nowhere/typed-not-loaded.wav")
        engine_send([{"cmd": "sample_file", "layer": 0, "osc": 0, "path": other}])
        time.sleep(1.0)
        self.assertEqual("/nowhere/typed-not-loaded.wav", self.field(), "while typed in, the field is the typist's")
        self.client.key("Escape", testid="input-osc-1-sample-file")  # leaves the field, nothing loaded
        time.sleep(0.3)
        self.assertEqual(other, self.field(), "left without loading, the field names the engine's file again")

    def test_a_file_the_engine_cannot_read_is_named_as_missing(self):
        # #644: the sound keeps the path of a file that is gone, the oscillator is silent and
        # sample_state says `missing`. Reached as a user reaches it: the file is deleted, and an
        # undo goes back to it.
        gone, kept = self.sample("gone-sample.wav", 0.3), self.sample("kept-sample.wav", 0.3)
        for path in (gone, kept):
            engine_send([{"cmd": "sample_file", "layer": 0, "osc": 0, "path": path}])
            time.sleep(1.0)
        (Path(self.tmp.name) / "gone-sample.wav").unlink()
        remove_for_the_engine(gone)  # the copy, where the engine has one
        engine_send([{"cmd": "undo"}])
        time.sleep(1.0)
        s = self.state("label-osc-1-sample")["label-osc-1-sample"] or {}
        self.assertEqual(f"{Path(gone).name} missing", s.get("text"))
        self.assertIn(gone, s.get("title", ""), "the title names the file that is not there")
        self.assertEqual(gone, self.field(), "the field keeps the path the sound keeps")

    def test_without_a_file_the_built_in_material_plays_and_the_file_controls_say_so(self):
        # Without a file the engine plays its built-in material, rooted on C4 and looped
        # whole (#530): root, start and the loop act on a file only. The card
        # names the material, and dims those controls with a title, without hiding them.
        group, loop, label = "group-osc-1-sample-file-only", "select-osc-1-sample-loop", "label-osc-1-sample"
        self.client.click(testid="btn-osc-1-sample-clear")
        time.sleep(1.0)
        s = self.state(group, loop, label, "knob-osc-1-sample-root", "knob-osc-1-sample-crossfade")
        self.assertEqual("built-in material, C4", (s[label] or {}).get("text"))
        for tid in (group, loop):
            self.assertTrue((s[tid] or {}).get("disabled"), f"{tid} says it does not act without a file: {s[tid]}")
            self.assertIn("Only with a file", (s[tid] or {}).get("title", ""), tid)
        self.assertIsNotNone(s["knob-osc-1-sample-root"], "dimmed, not hidden")
        self.assertIsNotNone(s["knob-osc-1-sample-crossfade"], "dimmed, not hidden")
        self.client.fill("input-osc-1-sample-file", self.wav)
        self.client.click(testid="btn-osc-1-sample-load")
        time.sleep(1.5)
        s = self.state(group, loop)
        for tid in (group, loop):
            self.assertFalse((s[tid] or {}).get("disabled"), f"{tid} acts with a file: {s[tid]}")
        self.assertEqual("Crossfade works on forward loops only", (s[loop] or {}).get("title"))
        self.client.screenshot("wp530-sample-card-file")
        self.client.click(testid="btn-osc-1-sample-clear")
        time.sleep(1.0)
        self.client.screenshot("wp530-sample-card-built-in")


if __name__ == "__main__":
    unittest.main()
