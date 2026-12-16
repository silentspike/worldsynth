"""The release gate of a bank (bank_gate.py) on a bank of files
with given check results and characters, without the preset tool."""

import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import bank_gate  # noqa: E402

TMP_ROOT = None  # the system's temp directory (TMPDIR)


def char(b=0.5, w=0.5, m=0.2, r=0.5, a=0.8, hz=800.0, ms=10.0, flat=0.01, width=0.4, rate=0.0, rate_hz=0.0,
         hold=None, both=0.5, low=None, decay=0.3):
    return {"brightness": b, "warmth": w, "movement": m, "richness": r, "attack": a,
            "centroid_hz": hz, "attack_ms": ms, "flatness": flat, "width": width, "correlation": both, "correlation_low": low,
            "mod_rate": rate, "mod_rate_hz": rate_hz, "movement_hold": hold, "decay": decay}


ASKED_OF_ALL = ("1-Note", "2-Chord", "3-Again", "4-FullChord", "5-DiesAway", "8-InTune")


def judged(preset, without=None):
    """The suite's results of `preset` in the tests it asks of every sound."""
    return [{"name": f"{preset}:{t}", "preset": preset, "objective_score": 9.4, "passed": True} for t in ASKED_OF_ALL if t != without]


class Gate(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir=TMP_ROOT)
        self.addCleanup(tmp.cleanup)
        self.bank = Path(tmp.name) / "factory"
        self.chars: dict[str, dict] = {}
        self.checks: dict[str, dict] = {}
        self.sounds: dict[str, dict] = {}
        self.sustained: dict[str, dict] = {}
        self.low: dict[tuple, dict] = {}

    def preset(self, family, name, category="bass", c=None, passed=True, sound=True):
        d = self.bank / family
        d.mkdir(parents=True, exist_ok=True)
        path = d / f"{name}.wsp"
        path.write_text(json.dumps({"worldsynth_preset": 2, "meta": {"name": name, "category": category}, "layers": []}))
        self.chars[str(path)] = dict(c or char(), path=str(path))
        self.checks[str(path)] = {"path": str(path), "passed": passed, "findings": [] if passed else [{"code": "loudness"}]}
        self.sounds[str(path)] = {"path": str(path), "passed": sound,
                                  "findings": [] if sound else [{"code": "1-Note", "score": 0.0, "detail": "silent"}],
                                  "scores": {"1-Note": 10.0 if sound else 0.0}}
        return str(path)

    def run_gate(self, ranges=None, compare=lambda t, a, b: True, quotas=None, analyse_fn=None):
        return bank_gate.gate("tool", self.bank, ranges or {}, compare=compare, quotas=quotas,
                              check_fn=lambda files: self.checks, sound_fn=lambda files: self.sounds,
                              analyse_fn=analyse_fn or (lambda tool, files, phrase=None, key=None: [
                                  dict(self.chars[str(f)], **(self.sustained.get(str(f), {}) if phrase == "sustain" else self.low.get((str(f), key), {})))
                                  for f in files]))

    def ranges(self, lo=0.2, hi=0.7, **axes):
        """The ranges of a category: `lo` to `hi` on the stored axes but the movement, and what `axes` says."""
        out = {a: {"n": 30, "lo": lo, "hi": hi} for a in bank_gate.AXES if a != "movement"}
        return {"role_shown": True, "axes": out | {a: {"n": 30} | t for a, t in axes.items()}}

    def test_a_clean_bank_passes_and_a_failed_check_fails(self):
        good = self.preset("fm", "a", c=char(b=0.4, w=0.4, m=0.4, r=0.4, a=0.4))
        bad = self.preset("fm", "b", c=char(b=0.45, w=0.4, m=0.4, r=0.4, a=0.4), passed=False)
        r = self.run_gate({"bass": self.ranges()})
        self.assertTrue(r["presets"][good]["pass"], r["presets"][good])
        self.assertEqual(r["presets"][bad]["failed"], ["check"])

    def test_the_range_of_its_category(self):
        inside = self.preset("fm", "in", c=char(b=0.70, w=0.4, r=0.4, a=0.4))
        outside = self.preset("fm", "out", c=char(b=0.71, w=0.5, r=0.4, a=0.4))
        r = self.run_gate({"bass": self.ranges()})
        self.assertNotIn("range", r["presets"][inside]["failed"])
        self.assertEqual(r["presets"][outside]["failed"], ["range"])
        self.assertEqual(r["presets"][outside]["gates"]["range"]["outside"], ["brightness 0.71 outside 0.20 to 0.70"])

    def test_a_preset_of_a_category_without_a_range_says_so_and_still_has_to_pass_the_rest(self):
        good = self.preset("fm", "x", category="pad", c=char(b=0.95))
        bad = self.preset("fm", "y", category="pad", c=char(b=0.2), passed=False)
        judged = self.preset("fm", "z", c=char(b=0.4, w=0.4, r=0.4, a=0.4))
        r = self.run_gate({"pad": {"axes": {}}, "bass": self.ranges()})
        self.assertEqual([r["presets"][p]["pass"] for p in (good, bad, judged)], [True, False, True])
        self.assertEqual((r["summary"]["without_range"], r["summary"]["passed_without_range"]), (["pad"], 1))
        note = "not judged: no range for pad"
        self.assertEqual(bank_gate.preset_lines(r), [f"NO RANGE  {good}  {note}", f"FAIL  {bad}  check", f"NO RANGE  {bad}  {note}"])

    def test_ranges_that_tell_nothing_apart_turn_outliers_away_and_show_nothing(self):
        inside = self.preset("fm", "in", c=char(b=0.3, w=0.4, r=0.4, a=0.4))
        outside = self.preset("fm", "out", c=char(b=0.9, w=0.5, r=0.4, a=0.4))
        for said in ({"role_shown": False, "why_not_shown": "no recording"}, {}):  # a file that says nothing about it has shown nothing
            t = {k: v for k, v in self.ranges().items() if k != "role_shown"} | said
            r = self.run_gate({"bass": t})
            self.assertEqual([r["presets"][p]["gates"]["range"]["pass"] for p in (inside, outside)], [None, False])
            self.assertEqual((r["summary"]["role_not_shown"], r["summary"]["without_range"], r["summary"]["passed_without_range"]), ({"bass": 1}, [], 0))
            self.assertIn(f"NOT SHOWN  {inside}  inside, but the ranges of bass are not shown to tell it from others{': no recording' if said else ''}", bank_gate.preset_lines(r))

    def test_what_cancels_in_mono_fails_also_where_only_the_bass_does(self):
        fine = self.preset("fm", "wide", c=char(b=0.3, both=0.0, low=0.0))
        none = self.preset("fm", "no-bass", c=char(b=0.35, both=0.2, low=None))
        whole = self.preset("fm", "whole", c=char(b=0.4, both=-0.2, low=0.5))
        bass = self.preset("fm", "bass", c=char(b=0.45, both=0.8, low=-0.9))
        r = self.run_gate()
        self.assertEqual([r["presets"][p]["failed"] for p in (fine, none, whole, bass)], [[], [], ["mono"], ["mono"]])
        self.assertEqual(r["presets"][whole]["gates"]["mono"]["lost"], ["the whole sound: left and right correlate by -0.20, a loss of 4.0 dB in mono"])
        self.assertEqual(r["presets"][bass]["gates"]["mono"]["lost"], ["below 150 Hz: left and right correlate by -0.90, a loss of 13.0 dB in mono"])

    def test_a_value_the_tool_does_not_give_fails_by_its_name(self):
        # An older tool gave no decay: the sound counted as inside its ranges.
        whole = char(b=0.4, w=0.4, r=0.4, a=0.4, rate=0.5, rate_hz=4.0, hold=0.3, low=0.5)
        ranges = self.ranges(decay={"lo": 0.1, "hi": 0.6}, mod_rate={"lo": 0.2, "hi": 0.8}, movement_hold={"lo": 0.0, "hi": 0.6})
        self.assertEqual((bank_gate.range_verdict(whole, ranges), bank_gate.mono_verdict(whole)), ((True, []), []))
        for axis in ranges["axes"]:
            without = {k: v for k, v in whole.items() if k != axis}
            self.assertEqual(bank_gate.range_verdict(without, ranges), (False, [f"{axis} was not measured"]))
            self.assertNotIn(axis, bank_gate.not_applicable(without, ranges))
        self.assertEqual(bank_gate.range_verdict({k: v for k, v in whole.items() if not k.startswith("mod_rate")}, ranges), (False, ["mod_rate was not measured"]))
        for side, where in (("correlation", "the whole sound"), ("correlation_low", "below 150 Hz")):
            for lacking in ({k: v for k, v in whole.items() if k != side}, whole | {side: float("nan")}):
                self.assertEqual(bank_gate.mono_verdict(lacking), [f"{where}: {side} was not measured"])
        low = self.ranges(fundamental={"n": 30, "lo": 0.7, "hi": 1.1})
        self.assertEqual(bank_gate.range_verdict(whole, low), (False, ["fundamental was not measured"]))
        self.assertEqual(bank_gate.range_verdict(whole | {"fundamental": None}, low), (False, ["no fundamental measured: silent on its low key"]))
        # In the whole gate: one preset of an older tool among the bank.
        old = self.preset("fm", "old", c={k: v for k, v in whole.items() if k not in ("decay", "correlation")})
        r = self.run_gate({"bass": ranges})
        self.assertEqual(r["presets"][old]["failed"], ["range", "mono"])

    def test_a_rate_that_could_not_be_measured_is_not_a_sound_at_rest(self):
        # The tool writes null for what is no number; a sound that does not modulate has 0.
        ranges = self.ranges(mod_rate={"lo": 0.2, "hi": 0.8})
        still, lost = char(b=0.4, w=0.4, r=0.4, a=0.4), char(b=0.4, w=0.4, r=0.4, a=0.4, rate_hz=None)
        self.assertEqual(bank_gate.range_verdict(still, ranges), (True, []))
        for c in (lost, lost | {"mod_rate_hz": float("nan")}, {k: v for k, v in lost.items() if k != "mod_rate_hz"}):
            self.assertEqual(bank_gate.range_verdict(c, ranges), (False, ["mod_rate was not measured"]))

    def test_a_slow_sound_without_its_five_seconds_was_not_measured(self):
        target = self.ranges(movement_hold={"n": 30, "lo": 0.0, "hi": 0.7})
        pads = {n: self.preset("fm", n, category="pad", c=char(b=b, w=0.4, r=0.4, a=0.4, hold=0.3))
                for n, b in (("whole", 0.3), ("older", 0.35), ("unheld", 0.45), ("gone", 0.5))}
        self.sustained = {pads["whole"]: {"movement_hold": 0.1}, pads["unheld"]: {"movement_hold": None}}

        def answers(tool, files, phrase=None, key=None):
            items = [dict(self.chars[str(f)], **(self.sustained.get(str(f), {}) if phrase == "sustain" else {})) for f in files]
            if phrase != "sustain":
                return items
            for it in items:
                if it["path"] == pads["older"]:
                    del it["movement_hold"]
            return [it for it in items if it["path"] != pads["gone"]]

        r = self.run_gate({"pad": target}, analyse_fn=answers)
        self.assertEqual({n: r["presets"][p]["gates"]["range"]["outside"] for n, p in pads.items()},
                         {"whole": []} | dict.fromkeys(("older", "unheld", "gone"), ["movement_hold was not measured"]))

    def test_what_could_not_be_compared_is_no_sound_of_its_own(self):
        a = self.preset("fm", "a", c=char(b=0.40))
        b = self.preset("fm", "b", c=char(b=0.41))

        def broken(tool, x, y):
            raise bank_gate.NotCompared("compare gave no verdict (exit 139): ")

        r = self.run_gate(compare=broken)
        self.assertEqual((r["presets"][a]["failed"], r["presets"][b]["failed"]), ([], ["duplicate"]))
        self.assertEqual(r["presets"][b]["gates"]["duplicate"]["unknown"], [f"{a}: compare gave no verdict (exit 139): "])
        self.assertIn(f"FAIL  {b}  duplicate: {a}: compare gave no verdict (exit 139): ", bank_gate.preset_lines(r))
        # An axis without a number: the same sound twice was "not near", and nobody compared the two.
        for axis in ("width", "mod_rate", "mod_rate_hz", "centroid_hz"):
            self.chars[b] = dict(self.chars[a], path=b) | {axis: None}
            r = self.run_gate(compare=lambda t, x, y: True)
            self.assertEqual(r["presets"][b]["failed"], ["duplicate"])
            self.assertEqual(r["presets"][b]["gates"]["duplicate"]["unknown"], [f"not compared: {axis} not measured"])

    def test_only_a_word_of_the_tool_is_a_verdict_on_two_sounds(self):
        tool = self.bank.parent / "tool"
        for word, code, same in (("same_samples", 0, True), ("same_sound", 0, True), ("different", 1, False)):
            tool.write_text(f"#!/bin/sh\necho '{word}  loudness 0.1 LU'\nexit {code}\n")
            tool.chmod(0o755)
            self.assertEqual(bank_gate.same_sound(str(tool), "a", "b"), same)
        for script in ("echo 'b.wsp: FileNotFound' >&2; exit 1", "kill -SEGV $$", "exit 0"):
            tool.write_text(f"#!/bin/sh\n{script}\n")
            with self.assertRaises(bank_gate.NotCompared):
                bank_gate.same_sound(str(tool), "a", "b")

    def test_a_preset_without_a_character_says_why(self):
        p = self.preset("fm", "a")
        self.chars[p] = {"path": p, "error": "NotANumber"}
        r = self.run_gate()
        self.assertEqual(r["presets"][p]["failed"], ["range", "mono", "duplicate"])
        self.assertIn("no character measured: NotANumber", bank_gate.preset_lines(r)[0])

    def test_duplicates_need_near_characters_and_the_comparison(self):
        a = self.preset("fm", "a", c=char(b=0.40))
        b = self.preset("fm", "b", c=char(b=0.41))
        far = self.preset("fm", "c", c=char(b=0.30))
        asked = []
        r = self.run_gate(compare=lambda t, x, y: asked.append((x, y)) or True)
        self.assertEqual(r["presets"][b]["failed"], ["duplicate"])
        self.assertEqual(r["presets"][b]["gates"]["duplicate"]["of"], [a])
        self.assertTrue(r["presets"][a]["pass"])
        self.assertTrue(r["presets"][far]["pass"])
        self.assertEqual(asked, [(a, b)])  # only the near pair is compared
        r = self.run_gate(compare=lambda t, x, y: False)
        self.assertTrue(r["presets"][b]["pass"])  # near in character, but the takes differ

    def test_a_name_once_in_the_bank(self):
        a = self.preset("fm", "a", c=char(b=0.40))
        b = self.preset("wavetable", "b", category="pad", c=char(b=0.10))
        Path(b).write_text(Path(b).read_text().replace('"name": "b"', '"name": " A "'))
        r = self.run_gate(compare=lambda t, x, y: False)
        self.assertTrue(r["presets"][a]["pass"])
        self.assertEqual(r["presets"][b]["failed"], ["name"])
        self.assertEqual(r["presets"][b]["gates"]["name"]["of"], a)

    def test_identical_takes_across_families(self):
        x = self.preset("neural", "n", c=char(b=0.12345, hz=301.0))
        y = self.preset("genetic", "g", category="pad", c=char(b=0.12345, hz=301.0))
        z = self.preset("fm", "f", c=char(b=0.12345, hz=302.0))
        r = self.run_gate(compare=lambda t, a, b: False)  # the takes differ as samples: only the fingerprint speaks
        self.assertEqual(r["presets"][x]["failed"], ["identical"])
        self.assertEqual(r["presets"][y]["gates"]["identical"]["with"], [x])
        self.assertNotIn("identical", r["presets"][z]["failed"])

    def test_coverage_against_the_quotas(self):
        for i in range(3):
            self.preset("fm", f"f{i}", c=char(b=0.1 + 0.1 * i))
        self.preset("physical", "p", c=char(b=0.7))
        quotas = {"families": [[["fm"], 3], [["physical", "phase-distortion"], 2]], "all": 7}
        r = self.run_gate(compare=lambda t, a, b: False, quotas=quotas)
        rows = {"+".join(row["families"]): row for row in r["coverage"]}
        self.assertTrue(rows["fm"]["pass"])
        self.assertEqual((rows["physical+phase-distortion"]["have"], rows["physical+phase-distortion"]["want"]), (1, 2))
        self.assertFalse(rows["all"]["pass"])
        # Without quotas the coverage is not judged.
        r = self.run_gate(compare=lambda t, a, b: False)
        self.assertEqual((r["coverage"], r["summary"]["coverage_short"]), ([], []))

    def test_the_rate_is_held_only_where_the_preset_modulates(self):
        rate = {"mod_rate": {"lo": 0.3, "hi": 0.7}}
        steady = self.preset("subtractive", "steady", c=char(rate=0.0, rate_hz=0.0))
        inside = self.preset("subtractive", "pulse", c=char(b=0.45, rate=0.5, rate_hz=3.0))
        outside = self.preset("subtractive", "fast", c=char(b=0.55, rate=0.95, rate_hz=16.0))
        r = self.run_gate({"bass": self.ranges(lo=0.0, hi=1.0, **rate)})
        self.assertEqual([r["presets"][p]["failed"] for p in (steady, inside, outside)], [[], [], ["range"]])
        self.assertIn("mod_rate 0.95 outside 0.30 to 0.70", r["presets"][outside]["gates"]["range"]["outside"])

    def test_two_presets_apart_only_in_width_or_rate_are_no_duplicates(self):
        a = self.preset("subtractive", "a", c=char(width=0.0))
        b = self.preset("subtractive", "b", c=char(width=0.6))
        c = self.preset("subtractive", "c", c=char(rate=0.6, rate_hz=4.0))
        r = self.run_gate()
        for p in (a, b, c):
            self.assertNotIn("duplicate", r["presets"][p]["failed"])

    def test_a_preset_below_9_in_the_ears_suite_fails_the_sound_gate(self):
        ok = self.preset("fm", "a", c=char(b=0.4))
        silent = self.preset("fm", "b", c=char(b=0.45), sound=False)
        r = self.run_gate(compare=lambda t, a, b: False)
        p = r["presets"]
        self.assertTrue(p[ok]["gates"]["sound"]["pass"])
        self.assertEqual(p[ok]["gates"]["sound"]["scores"], {"1-Note": 10.0})
        self.assertFalse(p[silent]["gates"]["sound"]["pass"])
        self.assertIn("sound", p[silent]["failed"])
        self.assertEqual(p[silent]["gates"]["sound"]["findings"], [{"code": "1-Note", "score": 0.0, "detail": "silent"}])
        self.assertEqual(r["summary"]["failures_by_gate"].get("sound"), 1)

    def test_the_ears_suite_results_as_each_files_verdict(self):
        bank = self.bank
        a, b, c = bank / "fm" / "a.wsp", bank / "fm" / "b.wsp", bank / "fm" / "c.wsp"
        res = [*judged("fm/a.wsp"), {"name": "fm/a.wsp:6-Plugin", "preset": "fm/a.wsp", "objective_score": 10.0, "passed": True},
               *judged("fm/b.wsp", without="3-Again"),  # comes below
               # 8.96 shows as 9.0 and fails: `passed` is the suite's, on the unrounded score
               {"name": "fm/b.wsp:3-Again", "preset": "fm/b.wsp", "objective_score": 8.96, "passed": False,
                "detail": "second strike 3.2 dB below the first"}]
        v = bank_gate.sound_of(res, [a, b, c], bank)
        self.assertTrue(v[str(a)]["passed"])
        self.assertEqual(v[str(a)]["scores"], dict.fromkeys(ASKED_OF_ALL, 9.4) | {"6-Plugin": 10.0})
        self.assertFalse(v[str(b)]["passed"])
        self.assertEqual(v[str(b)]["findings"], [{"code": "3-Again", "score": 8.96, "detail": "second strike 3.2 dB below the first"}])
        # A preset the suite did not judge fails: no result is no pass.
        self.assertFalse(v[str(c)]["passed"])
        self.assertEqual(v[str(c)]["findings"][0]["code"], "not judged")

    def test_a_test_that_does_not_fit_the_sound_is_neither_passed_nor_failed(self):
        drum, few, unheard = (self.bank / "fm" / f"{n}.wsp" for n in ("drum", "few", "unheard"))
        no_key = {"objective_score": 0.0, "passed": False, "not_run": "the sound has no key"}
        res = [*judged("fm/drum.wsp", without="8-InTune"), {"name": "fm/drum.wsp:8-InTune", "preset": "fm/drum.wsp", **no_key},
               {"name": "fm/few.wsp:4-FullChord", "preset": "fm/few.wsp", **no_key}, *judged("fm/few.wsp", without="4-FullChord"),
               {"name": "fm/unheard.wsp:8-InTune", "preset": "fm/unheard.wsp", **no_key}]
        v = bank_gate.sound_of(res, [drum, few, unheard], self.bank)
        self.assertEqual((v[str(drum)]["passed"], v[str(drum)]["findings"]), (True, []))
        self.assertEqual(v[str(drum)]["scores"], dict.fromkeys(ASKED_OF_ALL[:5], 9.4))
        self.assertEqual(v[str(drum)]["not_applicable"], {"8-InTune": "the sound has no key"})
        # Only the pitch may not fit a sound; and nothing but tests that do not fit is no verdict.
        for f, lacking in ((few, "4-FullChord"), (unheard, "1-Note, 2-Chord, 3-Again, 4-FullChord, 5-DiesAway")):
            self.assertFalse(v[str(f)]["passed"])
            self.assertEqual([(x["code"], x["detail"]) for x in v[str(f)]["findings"]], [("not judged", f"no result of {lacking}")])

    def test_each_test_of_the_suite_has_to_give_a_result(self):
        f = self.bank / "fm" / "a.wsp"
        plugin = [{"name": f"fm/a.wsp:{t}", "preset": "fm/a.wsp", "objective_score": 9.9, "passed": True} for t in ("6-Plugin", "7-OwnOutput")]
        said = lambda res, plugin: [x["detail"] for x in bank_gate.sound_of(res, [f], self.bank, plugin=plugin)[str(f)]["findings"]]
        self.assertEqual((said(judged("fm/a.wsp"), False), said(judged("fm/a.wsp") + plugin, True)), ([], []))
        for t in ASKED_OF_ALL:  # seven others are there
            self.assertEqual(said(judged("fm/a.wsp", without=t) + plugin, True), [f"no result of {t}"])
        self.assertEqual(said(judged("fm/a.wsp") + plugin[:1], True), ["no result of 7-OwnOutput"])

    def test_the_report_counts_how_often_a_test_did_not_fit(self):
        for name, fits in (("a", False), ("b", False), ("c", True)):
            p = self.preset("fm", name, category="percussion")
            if not fits:
                self.sounds[p]["not_applicable"] = {"8-InTune": "the sound has no key"}
        r = self.run_gate(compare=lambda t, a, b: False)
        self.assertEqual(r["summary"]["not_applicable"], {"8-InTune": 2})

    def test_what_a_test_could_not_measure_is_named_and_changes_no_verdict(self):
        good, bad, few = (self.bank / "fm" / f"{n}.wsp" for n in ("good", "bad", "few"))
        left = {"not_measured": ["C#5 in the chord"]}
        res = [*judged("fm/good.wsp", without="8-InTune"), {"name": "fm/good.wsp:8-InTune", "preset": "fm/good.wsp", "objective_score": 10.0, "passed": True, **left},
               *judged("fm/bad.wsp", without="8-InTune"), {"name": "fm/bad.wsp:8-InTune", "preset": "fm/bad.wsp", "objective_score": 4.0, "passed": False, **left},
               *judged("fm/few.wsp", without="4-FullChord")]
        v = bank_gate.sound_of(res, [good, bad, few], self.bank)
        self.assertEqual([v[str(f)]["passed"] for f in (good, bad, few)], [True, False, False])
        self.assertEqual([v[str(f)]["not_measured"] for f in (good, bad, few)], [{"8-InTune": ["C#5 in the chord"]}] * 2 + [{}])
        for name in ("a", "b"):
            p = self.preset("fm", name)
        self.sounds[p]["not_measured"] = v[str(good)]["not_measured"]
        r = self.run_gate(compare=lambda t, a, b: False)
        self.assertEqual(r["summary"]["not_measured"], {"8-InTune": 1})
        self.assertEqual([x for x in bank_gate.preset_lines(r) if x.startswith("NOT MEASURED")], [f"NOT MEASURED  {p}  8-InTune: C#5 in the chord"])

    def test_main_exit_codes(self):
        self.assertEqual(bank_gate.main(["gate", "--tool", "t", "--bank", str(self.bank / "none"),
                                         "--ranges", "r.json", "--report", "r.json"]), 2)

    def test_a_sound_that_is_not_held_fails_where_the_recordings_are(self):
        # A pad of one beat and then silence: every other axis is measured on the beat and fits.
        beat = char(b=0.4, w=0.4, r=0.4, a=0.4)
        held = lambda n, without: self.ranges(movement_hold={"n": n, "without": without, "lo": 0.0, "hi": 0.4})
        for without, passes in ((0, False), (1, False), (2, True), (8, True)):  # of 20: 0, 5, 10 and 40 %
            ok, outside = bank_gate.range_verdict(beat, held(20 - without, without))
            self.assertEqual(ok, passes, (without, outside))
            self.assertEqual("movement_hold" in bank_gate.not_applicable(beat, held(20 - without, without)), passes)
        self.assertEqual(bank_gate.range_verdict(beat, held(19, 1))[1], ["held for under half a second, as 1 of 20 recordings are"])
        # Of 19 recordings one alone would decide.
        self.assertEqual(bank_gate.range_verdict(beat, held(19, 0)), (True, []))
        self.assertIn("movement_hold", bank_gate.not_applicable(beat, held(19, 0)))

    def test_a_decay_counts_only_where_the_category_is_measured_over_the_whole_note(self):
        decays = char(b=0.4, w=0.4, r=0.4, a=0.4, m=0.9, hold=0.2)
        self.assertEqual(bank_gate.range_verdict(decays, self.ranges(movement_hold={"lo": 0.0, "hi": 0.4})), (True, []))
        self.assertEqual(bank_gate.range_verdict(decays, self.ranges(movement={"lo": 0.0, "hi": 0.4}))[1], ["movement 0.90 outside 0.00 to 0.40"])

    def test_a_slow_sound_moves_on_the_long_note_and_a_still_one_fails(self):
        target = self.ranges(movement_hold={"n": 8, "lo": 0.07, "hi": 0.7})
        fits = dict(w=0.4, r=0.4, a=0.4)
        slow = self.preset("fm", "slow", category="pad", c=char(b=0.4, hold=0.03, **fits))
        still = self.preset("fm", "still", category="pad", c=char(b=0.5, hold=0.0, **fits))
        bass = self.preset("fm", "bass", c=char(b=0.6, hold=0.03, **fits))
        self.sustained = {slow: {"movement_hold": 0.25}, still: {"movement_hold": 0.0}, bass: {"movement_hold": 0.25}}
        r = self.run_gate({"pad": target, "bass": target})
        self.assertEqual([r["presets"][p]["gates"]["range"]["outside"] for p in (slow, still, bass)],
                         # A bass is judged on the held note alone.
                         [[], ["movement_hold 0.00 outside 0.07 to 0.70"], ["movement_hold 0.03 outside 0.07 to 0.70"]])

    def test_a_bass_carries_its_fundamental_where_it_is_played(self):
        fits = dict(w=0.4, r=0.4, a=0.4)
        target = self.ranges(fundamental={"n": 30, "lo": 0.7, "hi": 1.1})
        full, thin, mute = (self.preset("fm", name, c=char(b=b, **fits)) for name, b in (("full", 0.3), ("thin", 0.4), ("mute", 0.5)))
        self.low = {(full, 36): {"fundamental": 0.9}, (thin, 36): {"fundamental": 0.2}, (mute, 36): {"fundamental": None},
                    # On any other key it says nothing.
                    (thin, 48): {"fundamental": 0.9}}
        r = self.run_gate({"bass": target})
        self.assertEqual([r["presets"][p]["gates"]["range"]["outside"] for p in (full, thin, mute)],
                         [[], ["fundamental 0.20 outside 0.70 to 1.10"], ["no fundamental measured: silent on its low key"]])

    def test_what_is_not_applicable_is_said_and_counted(self):
        target = self.ranges(movement_hold={"n": 8, "without": 3, "lo": 0.0, "hi": 0.4}) | {"without_range": {"mod_rate": "2 recordings of 1 instrument"}}
        whole = self.preset("fm", "whole", c=char(b=0.4, hold=0.2))
        short = self.preset("fm", "short", c=char(b=0.6))
        r = self.run_gate({"bass": target})
        rate = {"mod_rate": "no range: 2 recordings of 1 instrument"}
        self.assertEqual([r["presets"][p]["gates"]["range"]["not_applicable"] for p in (whole, short)],
                         [rate, rate | {"movement_hold": "held for under half a second"}])
        self.assertEqual(r["summary"]["not_applicable"], {"mod_rate": 2, "movement_hold": 1})



if __name__ == "__main__":
    unittest.main()
