#!/usr/bin/env python3
"""The release gate of a preset bank: a factory preset is let
through by measurement, not by ear.

    # the gate of a bank
    python3 -I tools/presets/bank_gate.py gate --tool zig-out/bin/worldsynth-presets \\
        --bank presets/factory --ranges presets/category_ranges.json --report "$TMPDIR/gate.json"

A preset passes when

| Gate      | Fails when                                                              |
|-----------|-------------------------------------------------------------------------|
| check     | `worldsynth-presets check --factory` fails it (every parameter, meta,   |
|           | loudness, true peak, DC, silence of its take)                           |
| sound     | a test of the ears suite `presets` (audio_ears/suites/presets.py)       |
|           | scores below 9, or one of SOUND_TESTS gave no result; `--clap` adds the |
|           | tests in the plugin. Each failed test is reported with its detail,      |
|           | each that does not fit the sound (the pitch of a drum) with its reason  |
| range     | an axis of its character (brightness, warmth, richness, attack, decay,   |
|           | movement and the rate of a periodic modulation, measured on one held    |
|           | note) lies outside the range of its category in                         |
|           | presets/category_ranges.json: what CC0 recordings of instruments that   |
|           | play this part measure, and computed tones for what no instrument       |
|           | plays. An axis the recordings were too few for has no range, a category |
|           | without one none at all: said of each preset and counted; the other     |
|           | gates hold as ever. The rate is held only when the preset modulates     |
|           | periodically. The movement is that of the held part of the sound        |
|           | (`movement_hold`): over the whole note a decay counts as movement. The  |
|           | categories of WHOLE_NOTE are over before they are held and keep the     |
|           | whole note; those of SLOW are measured on a note of five seconds too,   |
|           | and the larger movement counts. A bass is also played on C2, where it   |
|           | has to carry its fundamental (LOW_KEY). A preset that is not held fails |
|           | where under a tenth of at least HELD_MIN_N recordings are not;          |
|           | elsewhere the movement is not applicable to it, said so and counted.    |
|           | A category whose ranges were not shown to turn other instruments away   |
|           | (`role_shown`) only turns outliers away: inside them a preset is NOT    |
|           | SHOWN to be what its category says, and never counted as in range       |
| mono      | left and right cancel: the correlation of the two channels is below 0,  |
|           | over the whole sound or below 150 Hz alone (a lost bass hides in the    |
|           | whole). Two channels that have nothing in common lose 3 dB in mono,     |
|           | what loses more is cancelled                                            |
| duplicate | another preset of the bank sounds the same: characters within           |
|           | DUPLICATE_AXIS on every axis (width and modulation rate included),      |
|           | confirmed by `compare --with` (same samples or same sound); the later   |
|           | one in name order fails. So does one that could not be compared: an     |
|           | axis was not measured, or `compare` gave no verdict                     |
| name      | another preset of the bank has the same name (case and spacing aside):  |
|           | the browser could not tell them apart; the later one fails              |
| identical | presets of different engine families measure exactly alike (to four     |
|           | digits on every axis and on centroid, attack time and flatness): the    |
|           | engine of at least one plays nothing of its own (a fallback, a silent   |
|           | engine), the fingerprint of a take that does not depend on the preset   |

With `--quotas FILE` ({"families": [[["fm"], 3], ...], "all": 7}: how many
presets a family, or several together, and the whole bank are to have) the
bank fails as a whole (`coverage`) when it has fewer; `--partial` reports the
shortfall without failing on it, for a bank still being made. Without the
file the coverage is not judged.

What was not measured is never a pass: the gate that asks for it fails, and says what is missing.

The recordings were cut to the 2.5 s a preset is held for and measured by the
same `character.zig` (`analyse` on a WAV). Exit 1 when a preset or the coverage
fails, 2 when there is nothing to check.
"""

from __future__ import annotations

import argparse
import json
import math
import subprocess
import sys
import tempfile
from collections import Counter
from pathlib import Path

HERE = Path(__file__).resolve().parent
AXES = ["brightness", "warmth", "movement", "richness", "attack"]
# Two presets alike on all of these are compared sample by sample.
NEAR_AXES = AXES + ["width", "mod_rate"]
# What two presets are compared by (near, fingerprint). The rate in Hz is there because the tool writes it as null where it
# could not be measured; a sound that does not modulate has 0.
COMPARED = NEAR_AXES + ["centroid_hz", "attack_ms", "flatness", "mod_rate_hz"]
# Struck and over: measured over the whole note, not its held part.
WHOLE_NOTE = {"pluck", "percussion", "bell"}
# Moves slowly: the movement is also measured on one note of five seconds (the
# phrase `sustain`), and the larger of the two counts.
SLOW = {"pad", "strings", "ambient", "texture"}
# Played low: how much of it is its fundamental is measured on this key, in the register the part is played in.
LOW_KEY = {"bass": 36}
# Of fewer recordings a single one would decide whether a tenth is not held.
HELD_MIN_N = 20
# The tests of the ears suite every sound has a result of. The last may say that the sound has no key; the others judge.
SOUND_TESTS = ("1-Note", "2-Chord", "3-Again", "4-FullChord", "5-DiesAway", "8-InTune")
SOUND_TESTS_PLUGIN = ("6-Plugin", "7-OwnOutput")  # with --clap
NO_QUESTION = {"8-InTune"}
DUPLICATE_AXIS = 0.02


def analyse(tool: str, paths: list[Path], phrase: str | None = None, key: int | None = None) -> list[dict]:
    """The character of each path (a preset on the held note or `phrase`, or a
    WAV measured as recorded); with `key` on that key, and its `fundamental`."""
    with tempfile.TemporaryDirectory(dir=None) as tmp:
        out = Path(tmp) / "analyse.json"
        r = subprocess.run([tool, "analyse", "--json", str(out), *(["--phrase", phrase] if phrase else []), *(["--key", str(key)] if key is not None else []), *map(str, paths)], capture_output=True, text=True)
        if not out.exists():
            raise SystemExit(f"bank_gate: analyse wrote nothing (exit {r.returncode}): {r.stderr.strip()[:300]}")
        return json.loads(out.read_text())["items"]


class NotCompared(Exception):
    """Nobody knows whether two presets sound the same: the tool gave no verdict."""


def unmeasured(character: dict, axes: list[str]) -> list[str]:
    """Which of the axes have no number."""
    return [a for a in axes if character.get(a) is None or math.isnan(character[a])]


def all_held(movement: dict) -> bool:
    """Whether the recordings of a category are held, as good as all: not being
    held lies under their 10th percentile, where every other range ends."""
    without = movement.get("without", 0)
    of = movement["n"] + without
    return of >= HELD_MIN_N and without < 0.1 * of


def range_verdict(character: dict, ranges: dict | None) -> tuple[bool | None, list[str]]:
    """(pass, the axes outside) against the ranges of a category; None when it has none.
    An axis without a number was not measured, and that is no pass. Two of them say something by null: a sound that is held
    for under half a second, and one without a fundamental. A sound that does not modulate has a rate of 0, not null."""
    axes = (ranges or {}).get("axes", {})
    if not axes:
        return None, []
    outside = []
    for axis, t in axes.items():
        v = character.get(axis, math.nan)
        if axis == "mod_rate":
            if unmeasured(character, ["mod_rate_hz"]):
                v = math.nan
            elif not character["mod_rate_hz"] > 0:
                continue  # it does not modulate
        if v is None and axis == "fundamental":
            outside.append("no fundamental measured: silent on its low key")
        elif v is None and axis == "movement_hold":
            if all_held(t):
                outside.append(f"held for under half a second, as {t.get('without', 0)} of {t['n'] + t.get('without', 0)} recordings are")
        elif v is None or math.isnan(v):
            outside.append(f"{axis} was not measured")
        elif not t["lo"] <= v <= t["hi"]:
            outside.append(f"{axis} {v:.2f} outside {t['lo']:.2f} to {t['hi']:.2f}")
    return not outside, outside


def not_applicable(character: dict, ranges: dict) -> dict[str, str]:
    """The axes a preset was not held to, each with the reason."""
    out = {axis: f"no range: {why}" for axis, why in ranges.get("without_range", {}).items()}
    held = ranges["axes"].get("movement_hold")
    if held and character.get("movement_hold", 0) is None and not all_held(held):
        out["movement_hold"] = "held for under half a second"
    return out


def mono_verdict(character: dict) -> list[str]:
    """What of the sound is gone when left and right are added, or was not measured (below 150 Hz null says that hardly
    anything sounds there)."""
    sides = (("correlation", "the whole sound"), ("correlation_low", "below 150 Hz"))
    got = {k: character.get(k, math.nan) for k, _ in sides}
    unknown = [f"{where}: {k} was not measured" for k, where in sides if (k == "correlation" if got[k] is None else math.isnan(got[k]))]
    return unknown + [f"{where}: left and right correlate by {character[k]:.2f}, a loss of {-10 * math.log10(max(1 + character[k], 1e-6) / 2):.1f} dB in mono"
            for k, where in sides if (character.get(k) or 0) < 0]


def fingerprint(it: dict) -> tuple:
    return tuple(round(float(it[k]), 4) for k in AXES + ["centroid_hz", "attack_ms", "flatness", "width", "mod_rate"])


def near(a: dict, b: dict) -> bool:
    return all(abs(a[k] - b[k]) <= DUPLICATE_AXIS for k in NEAR_AXES)


def same_sound(tool: str, a: str, b: str) -> bool:
    """Whether the tool finds that the two sound alike. `different` ends with an exit code of 1, as a run that broke off
    does: only the word is a verdict."""
    r = subprocess.run([tool, "compare", a, "--with", b], capture_output=True, text=True)
    first = (r.stdout.split() or [""])[0]
    if first not in ("same_samples", "same_sound", "different"):
        raise NotCompared(f"compare gave no verdict (exit {r.returncode}): {r.stderr.strip()[:200]}")
    return first != "different"


def coverage(families: dict[str, int], quotas: dict | None) -> list[dict]:
    if quotas is None:
        return []
    rows = []
    for group, want in quotas["families"]:
        have = sum(families.get(f, 0) for f in group)
        rows.append({"families": list(group), "have": have, "want": want, "pass": have >= want})
    total = sum(families.values())
    rows.append({"families": ["all"], "have": total, "want": quotas["all"], "pass": total >= quotas["all"]})
    return rows


def with_slow_movement(items: dict[str, dict], categories: dict[str, str], measure) -> None:
    """The movement of the slow categories from the held note or from five
    seconds of it, whichever is larger (`movement_held` keeps the former).
    Without a number from the five seconds there is none at all: the short
    note alone does not tell whether a slow sound moves."""
    slow = [p for p in items if categories.get(p) in SLOW]
    if not slow:
        return
    longer = {str(Path(it["path"])): it for it in measure([Path(p) for p in slow])}
    for p in slow:
        short, long = (it.get("movement_hold", math.nan) for it in (items[p], longer.get(p, {})))
        items[p]["movement_held"] = items[p].get("movement_hold")
        if short is None and long is None:
            continue  # held for under half a second, however long the key is down
        if long is None or math.isnan(long) or math.isnan(short or 0.0):
            items[p].pop("movement_hold", None)
        else:
            items[p]["movement_hold"] = max(long, short or 0.0)


def with_fundamental(items: dict[str, dict], categories: dict[str, str], measure) -> None:
    """How much of the parts of LOW_KEY is their fundamental, on that key."""
    for key in sorted(set(LOW_KEY.values())):
        low = [p for p in items if LOW_KEY.get(categories.get(p)) == key]
        for p in low:
            items[p].pop("fundamental", None)  # what was not played on the low key says nothing about it
        for it in measure([Path(p) for p in low], key) if low else []:
            if "fundamental" in it:
                items[str(Path(it["path"]))]["fundamental"] = it["fundamental"]


def gate(tool: str, bank: Path, ranges: dict, compare=same_sound, check_fn=None, analyse_fn=analyse,
         sound_fn=None, clap: str | None = None, quotas: dict | None = None) -> dict:
    files = sorted(p for p in bank.rglob("*.wsp") if p.parent.name != "init")
    if not files:
        return {"presets": {}, "coverage": [], "summary": {"presets": 0}}
    checked = check_fn(files) if check_fn else run_check(tool, files)
    sounded = sound_fn(files) if sound_fn else run_sound(tool, files, bank, clap)
    chars = {str(Path(it["path"])): it for it in analyse_fn(tool, files)}
    categories = {str(f): json.loads(f.read_text()).get("meta", {}).get("category") for f in files}
    with_slow_movement(chars, categories, lambda some: analyse_fn(tool, some, "sustain"))
    with_fundamental(chars, categories, lambda some, key: analyse_fn(tool, some, None, key))
    presets: dict[str, dict] = {}
    families: dict[str, int] = {}
    for f in files:
        meta = json.loads(f.read_text()).get("meta", {})
        family = f.parent.name
        families[family] = families.get(family, 0) + 1
        c = checked.get(str(f), {})
        it = chars.get(str(f))
        gates = {"check": {"pass": bool(c.get("passed")), "findings": c.get("findings", [])}}
        snd = sounded.get(str(f), {})
        gates["sound"] = {"pass": bool(snd.get("passed")), "findings": snd.get("findings", [])}
        gates["sound"] |= {k: snd[k] for k in ("scores", "not_applicable", "not_measured") if snd.get(k)}
        if it is None or unmeasured(it, AXES):
            why = f": {it['error']}" if it and it.get("error") else ""
            gates["range"] = gates["mono"] = {"pass": False, "note": f"no character measured{why}"}
        else:
            mine = ranges.get(meta.get("category"))
            ok, outside = range_verdict(it, mine)
            if ok is None:
                gates["range"] = {"pass": None, "note": f"no range for {meta.get('category')}"}
            else:
                gates["range"] = {"pass": ok, "outside": outside, "not_applicable": not_applicable(it, mine)}
                if ok and not mine.get("role_shown"):
                    why = f": {mine['why_not_shown']}" if mine.get("why_not_shown") else ""
                    gates["range"] |= {"pass": None, "note": f"inside, but the ranges of {meta['category']} are not shown to tell it from others{why}"}
            lost = mono_verdict(it)
            gates["mono"] = {"pass": not lost, "lost": lost}
        presets[str(f)] = {"name": meta.get("name"), "category": meta.get("category"), "family": family, "gates": gates}
    # One name once in a bank: the later of two (in path order) fails.
    named: dict[str, str] = {}
    for path, p in presets.items():
        key = " ".join(str(p["name"] or "").lower().split())
        if key in named:
            p["gates"]["name"] = {"pass": False, "of": named[key]}
        else:
            named[key] = path
            p["gates"]["name"] = {"pass": True}
    # Duplicates within a category, and identical takes across families.
    lacks = {k: unmeasured(chars.get(k, {}), COMPARED) for k in presets}
    for k, axes in lacks.items():
        if axes:
            presets[k]["gates"]["duplicate"] = {"pass": False, "of": [], "unknown": [f"not compared: {', '.join(axes)} not measured"]}
    keys = [k for k in presets if not lacks[k]]
    for i, a in enumerate(keys):
        for b in keys[i + 1:]:
            pa, pb = presets[a], presets[b]
            if pa["category"] == pb["category"] and near(chars[a], chars[b]):
                try:
                    found = ("of", a) if compare(tool, a, b) else None
                except NotCompared as why:
                    found = ("unknown", f"{a}: {why}")
                if found:
                    pb["gates"].setdefault("duplicate", {"pass": False, "of": [], "unknown": []})[found[0]].append(found[1])
            if pa["family"] != pb["family"] and fingerprint(chars[a]) == fingerprint(chars[b]):
                for x, y in ((a, b), (b, a)):
                    presets[x]["gates"].setdefault("identical", {"pass": False, "with": []})["with"].append(y)
    for p in presets.values():
        p["gates"].setdefault("duplicate", {"pass": True})
        p["gates"].setdefault("identical", {"pass": True})
        p["failed"] = [g for g, v in p["gates"].items() if v["pass"] is False]
        p["pass"] = not p["failed"]
    cov = coverage(families, quotas)
    by_gate: dict[str, int] = {}
    for p in presets.values():
        for g in p["failed"]:
            by_gate[g] = by_gate.get(g, 0) + 1
    passed = sum(1 for p in presets.values() if p["pass"])
    summary = {"presets": len(presets), "passed": passed, "failed": len(presets) - passed, "failures_by_gate": by_gate, "plugin_judged": bool(clap),
               "not_applicable": dict(Counter(t for p in presets.values() for g in ("range", "sound") for t in p["gates"][g].get("not_applicable", {}))),
               "not_measured": dict(Counter(t for p in presets.values() for t in p["gates"]["sound"].get("not_measured", {}))),
               "coverage_short": [r for r in cov if not r["pass"]],
               "without_range": sorted({str(p["category"]) for p in presets.values() if not (ranges.get(p["category"]) or {}).get("axes")}),
               # Inside ranges that were not shown to tell the category from others.
               "role_not_shown": dict(Counter(p["category"] for p in presets.values() if p["pass"] and p["gates"]["range"]["pass"] is None and "outside" in p["gates"]["range"])),
               # These passed every other gate, but nobody compared their sound with a range.
               "passed_without_range": sum(1 for p in presets.values() if p["pass"] and p["gates"]["range"]["pass"] is None and "outside" not in p["gates"]["range"])}
    return {"presets": presets, "coverage": cov, "summary": summary}


def preset_lines(report: dict) -> list[str]:
    """A line for each preset that fails, with what was outside, cancelled or not measured, for each whose sound no range
    was there to judge, and for each test that left a question about the sound open."""
    lines = []
    for path, p in report["presets"].items():
        if not p["pass"]:
            said = [p["gates"][g].get(k) or [p["gates"][g].get("note")] for g, k in (("range", "outside"), ("mono", "lost"), ("duplicate", "unknown")) if g in p["failed"]]
            why = list(dict.fromkeys(w for some in said for w in some if w))
            lines.append(f"FAIL  {path}  {' '.join(p['failed'])}{': ' if why else ''}{'; '.join(why)}")
        if p["gates"]["range"]["pass"] is None:
            word = "NOT SHOWN" if "outside" in p["gates"]["range"] else "NO RANGE"
            lines.append(f"{word}  {path}  {'' if word == 'NOT SHOWN' else 'not judged: '}{p['gates']['range']['note']}")
        lines += [f"NOT MEASURED  {path}  {test}: {', '.join(what)}" for test, what in p["gates"]["sound"].get("not_measured", {}).items()]
    return lines


def run_check(tool: str, files: list[Path]) -> dict[str, dict]:
    with tempfile.TemporaryDirectory(dir=None) as tmp:
        out = Path(tmp) / "check.json"
        subprocess.run([tool, "check", "--factory", "--json", str(out), *map(str, files)], capture_output=True, text=True)
        if not out.exists():
            raise SystemExit("bank_gate: check wrote no report")
        return {str(Path(p["path"])): p for p in json.loads(out.read_text())["presets"]}


def sound_of(results: list[dict], files: list[Path], bank: Path, plugin: bool = False) -> dict[str, dict]:
    """The ears suite's results (`<preset>:<test>`, the preset relative to
    `bank`) as each file's verdict: passed when it has tests and every one
    passed; the failed ones as findings; the score of every test. A test that
    has no question to ask of the sound is neither, as in the suite, and named
    with its reason: the suite allows it by the sound's category, never by the
    measurement alone. One of SOUND_TESTS (with `plugin` SOUND_TESTS_PLUGIN
    too) without a result: not judged.
    What a test could not measure of the sound is named and changes no verdict."""
    by_ref: dict[str, list[dict]] = {}
    for r in results:
        by_ref.setdefault(r.get("preset") or r["name"].rsplit(":", 1)[0], []).append(r)
    out = {}
    for f in files:
        ref = f.resolve().relative_to(bank.resolve()).as_posix()
        own = by_ref.get(ref, [])
        mine = [r for r in own if "not_run" not in r]
        findings = [{"code": r["name"].rsplit(":", 1)[-1], "score": r["objective_score"], "detail": r.get("detail", "")}
                    for r in mine if not r["passed"]]
        answered = {r["name"].rsplit(":", 1)[-1] for r in own if "not_run" not in r or r["name"].rsplit(":", 1)[-1] in NO_QUESTION}
        lacking = [t for t in SOUND_TESTS + (SOUND_TESTS_PLUGIN if plugin else ()) if t not in answered]
        if lacking:
            findings.append({"code": "not judged", "score": 0.0, "detail": f"no result of {', '.join(lacking)}"})
        out[str(f)] = {"path": str(f), "passed": not findings, "findings": findings,
                       "scores": {r["name"].rsplit(":", 1)[-1]: r["objective_score"] for r in mine},
                       "not_applicable": {r["name"].rsplit(":", 1)[-1]: r["not_run"] for r in own if "not_run" in r},
                       "not_measured": {r["name"].rsplit(":", 1)[-1]: r["not_measured"] for r in mine if r.get("not_measured")}}
    return out


def run_sound(tool: str, files: list[Path], bank: Path, clap: str | None = None) -> dict[str, dict]:
    """The ears suite `presets` (audio_ears/suites/presets.py) offline on the
    files, every test at least 9; with `clap` those in the plugin too."""
    root = HERE.parent.parent
    with tempfile.TemporaryDirectory(dir=None) as tmp:
        out = Path(tmp) / "sound.json"
        extra = ["--clap", clap] if clap else []
        # Exit 1 when a test is below 9: the report is read, not the exit code.
        run = subprocess.run([sys.executable, "-m", "audio_ears.suites.presets", "--tool", tool, "--root", str(bank),
                              "--out", str(Path(tmp) / "takes"), "--json", str(out), *extra, *map(str, files)],
                             cwd=root, capture_output=True, text=True)
        if not out.exists():
            said = (run.stderr.strip() or run.stdout.strip())[-400:]
            raise SystemExit(f"bank_gate: the ears suite wrote no report (exit {run.returncode}): {said}")
        return sound_of(json.loads(out.read_text()), files, bank, plugin=bool(clap))


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    g = sub.add_parser("gate", help="the gate of a bank")
    g.add_argument("--tool", required=True)
    g.add_argument("--bank", required=True)
    g.add_argument("--ranges", required=True, help="presets/category_ranges.json")
    g.add_argument("--report", required=True)
    g.add_argument("--clap", help="the built worldsynth.clap: the gate sound judges the tests in the plugin too")
    g.add_argument("--quotas", help="how many presets each family and the bank are to have (see above)")
    g.add_argument("--partial", action="store_true", help="report a shortfall of the coverage without failing on it")
    args = ap.parse_args(argv)

    bank = Path(args.bank)
    if not bank.is_dir():
        print(f"bank_gate: {bank} is no folder", file=sys.stderr)
        return 2
    ranges = json.loads(Path(args.ranges).read_text())["categories"]
    quotas = json.loads(Path(args.quotas).read_text()) if args.quotas else None
    report = gate(args.tool, bank, ranges, clap=args.clap, quotas=quotas)
    if report["summary"]["presets"] == 0:
        print(f"bank_gate: no preset in {bank}", file=sys.stderr)
        return 2
    Path(args.report).write_text(json.dumps(report, indent=1) + "\n")
    s = report["summary"]
    print("\n".join(preset_lines(report)))
    for row in report["coverage"]:
        print(f"{'ok  ' if row['pass'] else 'SHORT'} {'+'.join(row['families']):28s} {row['have']:4d} of {row['want']}")
    print(f"bank_gate: {s['presets']} presets, {s['passed']} passed ({s['passed_without_range']} of them without a range), {s['failed']} failed {s['failures_by_gate'] or ''}; "
          f"no range for {', '.join(s['without_range']) or 'none'}; category not shown: {s['role_not_shown'] or 'none'}; "
          f"not applicable: {', '.join(f'{what} {n}' for what, n in s['not_applicable'].items())}; "
          f"not measured: {', '.join(f'{what} {n}' for what, n in s['not_measured'].items()) or 'none'}; "
          f"plugin: {'judged' if s['plugin_judged'] else 'not judged (no --clap)'}; "
          f"report {args.report}")
    short = bool(s["coverage_short"]) and not args.partial
    return 1 if s["failed"] or short else 0


if __name__ == "__main__":
    sys.exit(main())
