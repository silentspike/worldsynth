#!/usr/bin/env python3
"""Sounds found by what they sound like: the preset browser against the engine.

End-to-end: needs the engine and one UI window with the test harness on the
same machine, and a preset folder of its own that is still empty (start the
engine with XDG_DATA_HOME on a new folder). The test saves presets there,
upgrades an older file, and takes all of it away again; in a folder that
holds presets it does not start.

Three sounds are saved through the window: two dark ones that start slowly
and a bright one that starts at once. Their names say nothing of it, so what
puts them in order is their category and the character the engine measured.

Run: WORLDSYNTH_WS_HOST=127.0.0.1 python3 -m unittest test_ui_preset_search -v
"""
import json
import time
import unittest
from pathlib import Path

from audio_ears.core import site
from audio_ears.core.ws import ws_connect, ws_recv, ws_send_text
from ui_test import UITestClient

OLDER = Path(__file__).resolve().parent / "presets/legacy/formant-filter-v2.wsp"
OLDER_NAME = "older-sound"
BACKUPS = ".v1-backup"  # where the engine keeps the originals of what it upgrades

OSC1, CUTOFF, ATTACK, SUSTAIN = 10, 31, 40, 42  # parameter numbers of the engine
SINE, SAW = 0, 1
DARK = {OSC1: SINE, CUTOFF: 400.0, ATTACK: 0.8, SUSTAIN: 1.0}
SOUNDS = {  # name: (category, what is set)
    "Take One": ("pad", DARK),
    "Take Two": ("bass", {OSC1: SAW, CUTOFF: 18000.0, ATTACK: 0.001, SUSTAIN: 1.0}),
    "Take Three": ("lead", {**DARK, CUTOFF: 600.0, ATTACK: 0.6}),
}
ROW = "btn-preset-item-user-"
AXES = 5  # of the radar: brightness, warmth, movement, richness, attack
MEASURED_S = 40.0  # a measurement may wait for others; one takes a third of a second


def ask_list() -> dict:
    """The engine's own list of presets, on a connection the window knows nothing of."""
    sock = ws_connect()
    try:
        ws_send_text(sock, json.dumps({"cmd": "preset_list"}))
        end = time.monotonic() + 8.0
        while (left := end - time.monotonic()) > 0:
            data = ws_recv(sock, timeout=left)
            if data is None:
                break
            if b'"preset_list"' in data[:200]:
                return json.loads(data)
    finally:
        sock.close()
    raise AssertionError("the engine gave no list of its presets")


def users() -> dict[str, dict]:
    return {p["name"]: p for p in ask_list()["presets"] if p["bank"] == "user"}


def until(read, good, seconds: float = MEASURED_S):
    """`read()` until `good` of it, or what it gave last."""
    end = time.monotonic() + seconds
    while True:
        got = read()
        if good(got) or time.monotonic() >= end:
            return got
        time.sleep(0.3)


def row(name: str) -> str:
    return name.lower().replace(" ", "-")


@unittest.skipUnless(site.engine_is_here(), "the engine runs on another machine: its preset folder is out of reach")
class PresetSearch(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        listed = ask_list()
        cls.folder = Path(listed["dir"])
        there = [p["name"] for p in listed["presets"] if p["bank"] == "user"]
        if there:
            raise AssertionError(f"{cls.folder} holds {len(there)} presets: start the engine with XDG_DATA_HOME on an empty folder")
        cls.client = UITestClient()
        try:
            # The file as an older engine wrote it: without a character. It lies there before the browser is opened.
            older = json.loads(OLDER.read_text())
            older["meta"].pop("character", None)
            cls.folder.mkdir(parents=True, exist_ok=True)
            (cls.folder / f"{OLDER_NAME}.wsp").write_text(json.dumps(older))
            cls.before = users()
            cls.client.click(testid="btn-header-presets", instant=True)
            until(cls.shown, lambda s: "btn-preset-close" in s, 10.0)
            cls.client.click(testid="btn-preset-bank-user", instant=True)
            for name, (category, values) in SOUNDS.items():
                cls.save(name, category, values)
            cls.saved = until(users, lambda l: all(l.get(n, {}).get("character") for n in SOUNDS))
            # A row scrolled out of sight is not shown: without a search all three have to be there, or a missing one would prove nothing.
            listed = until(cls.rows, lambda rows: len(rows) == len(SOUNDS), 5.0)
            if sorted(listed) != sorted(map(row, SOUNDS)):
                raise AssertionError(f"without a search the window shows {listed}")
        except BaseException:
            cls.tearDownClass()
            raise

    @classmethod
    def tearDownClass(cls):
        try:
            if "btn-preset-close" in cls.shown():
                cls.client.click(testid="btn-preset-close", instant=True)
        finally:
            cls.client.close()
            for name in [*SOUNDS, OLDER_NAME]:
                for folder in (cls.folder, cls.folder / BACKUPS):
                    for file in folder.glob(f"{name}.*"):
                        file.unlink()

    @classmethod
    def shown(cls) -> dict[str, dict]:
        return {c["testid"]: c for c in cls.client.controls() if c.get("testid") and c.get("visible", True)}

    @classmethod
    def save(cls, name: str, category: str, values: dict[int, float]) -> None:
        sock = ws_connect()
        try:
            ws_send_text(sock, json.dumps({"cmd": "reset"}))
            time.sleep(0.5)
            for number, value in values.items():
                ws_send_text(sock, json.dumps({"cmd": "set_param", "id": number, "val": value}))
            time.sleep(0.4)
        finally:
            sock.close()
        cls.client.fill("input-preset-name", name)
        cls.client.select(testid="select-preset-category", value=category, instant=True)
        button = until(lambda: cls.shown().get("btn-preset-save", {}), lambda b: b.get("disabled") is False, 5.0)
        if button.get("disabled") is not False:
            raise AssertionError(f"SAVE stays out of reach for {name!r}")
        cls.client.click(testid="btn-preset-save", instant=True)
        if name not in until(users, lambda l: name in l, 10.0):
            raise AssertionError(f"SAVE wrote no preset {name!r}")

    @classmethod
    def rows(cls) -> list[str]:
        """The sounds of this test in the order the window lists them, the upgraded file left out."""
        found = sorted((c["y"], t) for t, c in cls.shown().items() if t.startswith(ROW))
        return [t.removeprefix(ROW) for _, t in found if t != ROW + OLDER_NAME]

    def search(self, words: str) -> list[str]:
        self.client.fill("input-preset-semantic", words)
        time.sleep(0.8)
        return self.rows()

    def test_a_saved_sound_has_its_character_measured(self):
        for name in SOUNDS:
            character = self.saved[name].get("character")
            print(f"  {name}: {character}", flush=True)
            self.assertIsNotNone(character, f"{name} was not measured within {MEASURED_S:g} s")
            self.assertEqual(AXES, len(character))
            self.assertTrue(all(0.0 <= v <= 1.0 for v in character), character)
        self.assertGreater(self.saved["Take Two"]["character"][0], self.saved["Take One"]["character"][0] + 0.1, "the saw behind an open filter is the brighter")

    def test_an_older_file_has_one_once_it_is_upgraded(self):
        self.assertEqual([OLDER_NAME], list(self.before))
        self.assertIsNone(self.before[OLDER_NAME].get("character"), "a file without a character was listed with one")
        self.client.click(testid="btn-preset-upgrade", instant=True)
        after = until(users, lambda l: l.get(OLDER_NAME, {}).get("character"))[OLDER_NAME]
        print(f"  {OLDER_NAME}: version {self.before[OLDER_NAME]['version']} -> {after['version']}, {after['character']}", flush=True)
        self.assertEqual(AXES, len(after["character"] or []))
        self.assertGreater(after["version"], self.before[OLDER_NAME]["version"])

    def test_words_find_the_sound_they_describe(self):
        self.addCleanup(self.search, "")
        for words, first in (("dark soft", {"take-one", "take-three"}), ("bright snappy", {"take-two"}),
                             ("warm pad", {"take-one"}), ("aggressive bass", {"take-two"})):
            with self.subTest(words=words):
                found = self.search(words)
                print(f"  {words!r}: {found}", flush=True)
                self.assertIn((found or [None])[0], first)

    def test_a_word_that_names_nothing_finds_nothing(self):
        self.addCleanup(self.search, "")
        self.assertEqual([], self.search("xyzzy"))

    def test_similar_lists_the_kindred_sound_first_and_the_other_last(self):
        for name, kindred in (("take-one", "take-three"), ("take-three", "take-one")):
            with self.subTest(to=name):
                self.client.click(testid=ROW + name, instant=True)
                time.sleep(0.5)
                self.client.click(testid="btn-preset-similar", instant=True)
                time.sleep(0.8)
                found = [r for r in self.rows() if r != name]
                print(f"  similar to {name}: {found}", flush=True)
                self.client.click(testid="btn-preset-similar-clear", instant=True)
                time.sleep(0.4)
                self.assertEqual([kindred, "take-two"], found)

    def test_the_browser_shows_the_character_of_the_sound_chosen(self):
        for name in SOUNDS:
            with self.subTest(sound=name):
                self.client.click(testid=ROW + row(name), instant=True)
                time.sleep(0.5)
                asked = ["input-preset-semantic", "btn-preset-similar", "label-preset-timbre", "radar-preset-character"]
                states = self.client.control_state(asked)
                self.assertEqual([], [t for t in asked if not states.get(t)], "not in the window")
                text = states["label-preset-timbre"]["text"]
                print(f"  {name}: {text}", flush=True)
                shown = [int(part.split()[-1]) for part in text.split("·")]
                engine = self.saved[name]["character"]
                self.assertEqual(AXES, len(shown))
                self.assertTrue(all(abs(s - 100 * e) <= 0.51 for s, e in zip(shown, engine)), f"the window shows {shown}, the engine holds {engine}")


if __name__ == "__main__":
    unittest.main(verbosity=2)
