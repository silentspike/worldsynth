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
         hold=None):
    return {"brightness": b, "warmth": w, "movement": m, "richness": r, "attack": a,
            "centroid_hz": hz, "attack_ms": ms, "flatness": flat, "width": width, "correlation": 0.5,
            "mod_rate": rate, "mod_rate_hz": rate_hz, "movement_hold": hold}


class Gate(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir=TMP_ROOT)
        self.addCleanup(tmp.cleanup)
        self.bank = Path(tmp.name) / "factory"
        self.chars: dict[str, dict] = {}
        self.checks: dict[str, dict] = {}
        self.sustained: dict[str, dict] = {}

    def preset(self, family, name, category="bass", c=None, passed=True):
        d = self.bank / family
        d.mkdir(parents=True, exist_ok=True)
        path = d / f"{name}.wsp"
        path.write_text(json.dumps({"worldsynth_preset": 2, "meta": {"name": name, "category": category}, "layers": []}))
        self.chars[str(path)] = dict(c or char(), path=str(path))
        self.checks[str(path)] = {"path": str(path), "passed": passed, "findings": [] if passed else [{"code": "loudness"}]}
        return str(path)

    def run_gate(self, profiles=None, compare=lambda t, a, b: True, quotas=None):
        return bank_gate.gate("tool", self.bank, profiles or {}, compare=compare, quotas=quotas,
                              check_fn=lambda files: self.checks,
                              analyse_fn=lambda tool, files, phrase=None: [
                                  dict(self.chars[str(f)], **(self.sustained.get(str(f), {}) if phrase == "sustain" else {}))
                                  for f in files])

    def profile(self, n=10, lo=0.3, hi=0.6, rate=None):
        p = {"n": n, "axes": {a: {"10": lo, "50": (lo + hi) / 2, "90": hi} for a in bank_gate.GATE_AXES}}
        if rate is not None:
            p["mod_rate"] = rate
        return p

    def test_a_clean_bank_passes_and_a_failed_check_fails(self):
        good = self.preset("fm", "a", c=char(b=0.4, w=0.4, m=0.4, r=0.4, a=0.4))
        bad = self.preset("fm", "b", c=char(b=0.45, w=0.4, m=0.4, r=0.4, a=0.4), passed=False)
        r = self.run_gate({"bass": self.profile()})
        self.assertTrue(r["presets"][good]["pass"], r["presets"][good])
        self.assertEqual(r["presets"][bad]["failed"], ["check"])

    def test_the_profile_of_its_category(self):
        inside = self.preset("fm", "in", c=char(b=0.65, w=0.4, m=0.4, r=0.4, a=0.4))  # 0.65 within 0.6 + margin
        outside = self.preset("fm", "out", c=char(b=0.9, w=0.4, m=0.4, r=0.4, a=0.4))
        r = self.run_gate({"bass": self.profile()})
        self.assertNotIn("profile", r["presets"][inside]["failed"])
        self.assertEqual(r["presets"][outside]["failed"], ["profile"])
        self.assertIn("brightness 0.90", r["presets"][outside]["gates"]["profile"]["outside"][0])

    def test_a_category_without_enough_references_has_no_target(self):
        p = self.preset("fm", "x", category="pad", c=char(b=0.95))
        r = self.run_gate({"pad": self.profile(n=3)})
        self.assertIsNone(r["presets"][p]["gates"]["profile"]["pass"])
        self.assertEqual(r["summary"]["without_target"], ["pad"])
        self.assertTrue(r["presets"][p]["pass"])

    def test_a_preset_without_a_target_says_so_and_still_has_to_pass_the_rest(self):
        good = self.preset("fm", "x", category="pad", c=char(b=0.95))
        bad = self.preset("fm", "y", category="pad", c=char(b=0.2), passed=False)
        judged = self.preset("fm", "z", c=char(b=0.4, w=0.4, m=0.4, r=0.4, a=0.4))
        r = self.run_gate({"pad": self.profile(n=3), "bass": self.profile()})
        self.assertEqual([r["presets"][p]["pass"] for p in (good, bad, judged)], [True, False, True])
        self.assertEqual(r["summary"]["passed_without_target"], 1)
        note = "profile not judged: no target for pad (fewer than 5 references)"
        self.assertEqual(bank_gate.preset_lines(r), [f"NO TARGET  {good}  {note}", f"FAIL  {bad}  check", f"NO TARGET  {bad}  {note}"])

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

    def test_the_width_is_held_to_its_category(self):
        narrow = self.preset("subtractive", "mono-bass", c=char(width=0.0))
        wide = self.preset("subtractive", "wide-bass", c=char(b=0.45, width=0.5))
        wide_open = self.profile(lo=0.0, hi=1.0)
        wide_open["axes"]["width"] = {"10": 0.0, "50": 0.05, "90": 0.1}
        r = self.run_gate({"bass": wide_open})
        self.assertNotIn("profile", r["presets"][narrow]["failed"])
        self.assertIn("width 0.50 outside", r["presets"][wide]["gates"]["profile"]["outside"][0])

    def test_the_rate_only_where_preset_and_references_modulate(self):
        rates = {"n": 8, "10": 0.4, "50": 0.5, "90": 0.6}
        steady = self.preset("subtractive", "steady", c=char(rate=0.0, rate_hz=0.0))
        inside = self.preset("subtractive", "pulse", c=char(b=0.45, rate=0.5, rate_hz=3.0))
        outside = self.preset("subtractive", "fast", c=char(b=0.55, rate=0.95, rate_hz=16.0))
        r = self.run_gate({"bass": self.profile(lo=0.0, hi=1.0, rate=rates)})
        self.assertNotIn("profile", r["presets"][steady]["failed"])
        self.assertNotIn("profile", r["presets"][inside]["failed"])
        self.assertIn("mod_rate 0.95 outside 0.30 to 0.70", r["presets"][outside]["gates"]["profile"]["outside"])
        # Too few modulating references: the rate is not held to anything.
        r = self.run_gate({"bass": self.profile(lo=0.0, hi=1.0, rate={"n": 3, "10": 0.4, "50": 0.5, "90": 0.6})})
        self.assertNotIn("profile", r["presets"][outside]["failed"])

    def test_two_presets_apart_only_in_width_or_rate_are_no_duplicates(self):
        a = self.preset("subtractive", "a", c=char(width=0.0))
        b = self.preset("subtractive", "b", c=char(width=0.6))
        c = self.preset("subtractive", "c", c=char(rate=0.6, rate_hz=4.0))
        r = self.run_gate()
        for p in (a, b, c):
            self.assertNotIn("duplicate", r["presets"][p]["failed"])

    def test_main_exit_codes(self):
        self.assertEqual(bank_gate.main(["gate", "--tool", "t", "--bank", str(self.bank / "none"),
                                         "--profiles", "p.json", "--report", "r.json"]), 2)

    def test_profiles_from_reference_characters(self):
        items = [dict(char(b=0.1 * k), path=f"/x/sub-bass-{k:03d}.wav") for k in range(1, 11)]
        items.append(dict(char(b=0.9), path="/x/fm-pad-001.wav"))
        prof = bank_gate.profiles_of(items, {f"sub-bass-{k:03d}": "bass" for k in range(1, 11)} | {"fm-pad-001": "pad"})
        self.assertEqual(prof["bass"]["n"], 10)
        self.assertAlmostEqual(prof["bass"]["axes"]["brightness"]["10"], 0.19, places=2)
        self.assertAlmostEqual(prof["bass"]["axes"]["brightness"]["90"], 0.91, places=2)
        self.assertEqual(prof["pad"]["n"], 1)
        self.assertIn("width", prof["bass"]["axes"])
        self.assertEqual(prof["bass"]["mod_rate"], {"n": 0})

    def test_the_rate_profile_from_the_references_that_modulate(self):
        items = [dict(char(rate=0.1 * k, rate_hz=1.0 * k), path=f"/x/pad-{k:03d}.wav") for k in range(1, 6)]
        items += [dict(char(), path=f"/x/pad-{k:03d}.wav") for k in range(6, 21)]
        prof = bank_gate.profiles_of(items, {f"pad-{k:03d}": "pad" for k in range(1, 21)})
        self.assertEqual(prof["pad"]["n"], 20)
        self.assertEqual(prof["pad"]["mod_rate"]["n"], 5)
        self.assertAlmostEqual(prof["pad"]["mod_rate"]["10"], 0.14, places=2)
        self.assertAlmostEqual(prof["pad"]["mod_rate"]["90"], 0.46, places=2)
        # A profile written before the width and the held movement still gates the five.
        old = {"n": 10, "axes": {a: {"10": 0.1, "50": 0.5, "90": 0.9} for a in bank_gate.AXES}}
        self.assertEqual(bank_gate.profile_verdict(char(width=0.9), old), (True, []))

    def test_the_movement_of_the_held_part_for_references_and_presets_alike(self):
        # The whole note moves by 0.9 (its decay), the held part by 0.04 to 0.4.
        items = [dict(char(m=0.9, hold=0.04 * k), path=f"/x/b-{k:03d}.wav") for k in range(1, 11)]
        items.append(dict(char(m=0.9), path="/x/b-011.wav"))  # over before it is held
        prof = bank_gate.profiles_of(items, {f"b-{k:03d}": "bass" for k in range(1, 12)})["bass"]
        self.assertEqual((prof["movement"]["by"], prof["movement"]["n"], prof["movement"]["without"]), ("movement_hold", 10, 1))
        self.assertAlmostEqual(prof["movement"]["90"], 0.364, places=3)
        decays = char(m=0.9, hold=0.2)
        self.assertEqual(bank_gate.profile_verdict(decays, prof), (True, []))
        wobbles = char(m=0.9, hold=0.6)
        self.assertEqual(bank_gate.profile_verdict(wobbles, prof)[1], ["movement_hold 0.60 outside -0.02 to 0.46"])
        self.assertEqual(bank_gate.not_applicable(decays, prof).get("movement"), None)

    def test_a_sound_that_is_not_held_fails_where_the_references_are(self):
        # A pad of one beat and then silence: every other axis is measured on the beat and fits.
        beat = char(b=0.4, w=0.4, r=0.4, a=0.4)
        for without, passes in ((0, False), (1, False), (2, True), (8, True)):  # of 20: 0, 5, 10 and 40 %
            target = self.profile(lo=0.0, hi=1.0)
            target["movement"] = {"by": "movement_hold", "n": 20 - without, "without": without, "10": 0.1, "50": 0.2, "90": 0.3}
            ok, outside = bank_gate.profile_verdict(beat, target)
            self.assertEqual(ok, passes, (without, outside))
            self.assertEqual("movement" in bank_gate.not_applicable(beat, target), passes)
        self.assertEqual(bank_gate.profile_verdict(beat, dict(target, movement=dict(target["movement"], n=19, without=1)))[1],
                         ["held for under half a second, as 1 of 20 references are"])
        # Of 19 references one alone would decide.
        target["movement"] = {"by": "movement_hold", "n": 19, "without": 0, "10": 0.1, "50": 0.2, "90": 0.3}
        self.assertEqual(bank_gate.profile_verdict(beat, target), (True, []))
        self.assertIn("movement", bank_gate.not_applicable(beat, target))

    def test_a_struck_sound_is_measured_over_the_whole_note(self):
        items = [dict(char(m=0.02 * k, hold=0.9), path=f"/x/p-{k:03d}.wav") for k in range(1, 11)]
        for cat in ("pluck", "percussion", "bell"):
            prof = bank_gate.profiles_of(items, {f"p-{k:03d}": cat for k in range(1, 11)})[cat]
            self.assertEqual(prof["movement"]["by"], "movement")
            self.assertFalse(bank_gate.profile_verdict(char(m=0.5), prof)[0])
            self.assertTrue(bank_gate.profile_verdict(char(m=0.1), prof)[0])

    def test_a_slow_sound_moves_on_the_long_note_and_a_still_one_fails(self):
        target = self.profile(lo=0.0, hi=1.0)
        target["movement"] = {"by": "movement_hold", "n": 8, "10": 0.17, "50": 0.3, "90": 0.6}
        slow = self.preset("fm", "slow", category="pad", c=char(b=0.4, hold=0.03))
        still = self.preset("fm", "still", category="pad", c=char(b=0.5, hold=0.0))
        bass = self.preset("fm", "bass", c=char(b=0.6, hold=0.03))
        self.sustained = {slow: {"movement_hold": 0.25}, still: {"movement_hold": 0.0}, bass: {"movement_hold": 0.25}}
        r = self.run_gate({"pad": target, "bass": target})
        self.assertEqual(r["presets"][slow]["gates"]["profile"]["outside"], [])
        self.assertEqual(r["presets"][still]["gates"]["profile"]["outside"], ["movement_hold 0.00 outside 0.07 to 0.70"])
        # A bass is judged on the held note alone.
        self.assertEqual(r["presets"][bass]["gates"]["profile"]["outside"], ["movement_hold 0.03 outside 0.07 to 0.70"])

    def test_what_is_not_applicable_is_said_and_counted(self):
        target = self.profile(lo=0.0, hi=1.0)
        target["movement"] = {"by": "movement_hold", "n": 8, "without": 3, "10": 0.1, "50": 0.2, "90": 0.3}
        whole = self.preset("fm", "whole", c=char(b=0.4, hold=0.2))
        short = self.preset("fm", "short", c=char(b=0.6))
        r = self.run_gate({"bass": target})
        na = {p: r["presets"][p]["gates"]["profile"]["not_applicable"] for p in (whole, short)}
        self.assertEqual(na, {whole: {}, short: {"movement": "held for under half a second"}})
        self.assertEqual(r["summary"]["not_applicable"], {"movement": 1})
        target["movement"]["n"] = 4
        r = self.run_gate({"bass": target})
        self.assertEqual(r["presets"][whole]["gates"]["profile"]["not_applicable"], {"movement": "4 references have it, 5 needed"})


if __name__ == "__main__":
    unittest.main()
