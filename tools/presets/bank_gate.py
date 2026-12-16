#!/usr/bin/env python3
"""The release gate of a preset bank: a factory preset is let
through by measurement, not by ear.

    # the target of each category, measured on reference audio
    python3 -I tools/presets/bank_gate.py profile --tool zig-out/bin/worldsynth-presets \\
        --audio REFERENCES --categories categories.json --out presets/category_profiles.json
    # the gate of a bank
    python3 -I tools/presets/bank_gate.py gate --tool zig-out/bin/worldsynth-presets \\
        --bank presets/factory --profiles presets/category_profiles.json --report "$TMPDIR/gate.json"

A preset passes when

| Gate      | Fails when                                                              |
|-----------|-------------------------------------------------------------------------|
| check     | `worldsynth-presets check --factory` fails it (every parameter, meta,   |
|           | loudness, true peak, DC, silence of its take)                           |
| sound     | a test of the ears suite `presets` (audio_ears/suites/presets.py)       |
|           | scores below 9, or fewer than SOUND_MIN_TESTS judged it; `--clap` adds  |
|           | the tests in the plugin. Each failed test is reported with its detail,  |
|           | each that does not fit the sound (the pitch of a drum) with its reason  |
| profile   | an axis of its character (brightness, warmth, movement, richness,       |
|           | attack; and the stereo width, measured on one held note) lies outside   |
|           | the target of its category: the 10th to 90th percentile of what the     |
|           | reference sounds of that category measure, widened by PROFILE_MARGIN; a |
|           | category with fewer than PROFILE_MIN_N references has no target (not    |
|           | applicable: said of each preset and counted; the other gates hold as    |
|           | ever). The modulation rate is held to the rates of the                  |
|           | references that modulate periodically, only when the preset does too    |
|           | and at least PROFILE_MIN_N references do (whether it moves at all is    |
|           | the movement axis). The movement is that of the held part of the sound  |
|           | (`movement_hold`), for references and presets alike: over the whole     |
|           | note a decay counts as movement. The categories of WHOLE_NOTE are over  |
|           | before they are held and keep the whole note; those of SLOW are         |
|           | measured on a note of five seconds too, and the larger movement counts. |
|           | It needs PROFILE_MIN_N references. A preset that is not held fails      |
|           | where under a tenth of at least HELD_MIN_N references are not (the      |
|           | share that lies under every target's 10th percentile): a pad that falls |
|           | silent after its first beat has no movement to measure. Elsewhere it is |
|           | not applicable, said so and counted                                     |
| duplicate | another preset of the bank sounds the same: characters within           |
|           | DUPLICATE_AXIS on every axis (width and modulation rate included),      |
|           | confirmed by `compare --with` (same                                     |
|           | samples or same sound); the later one in name order fails               |
| name      | another preset of the bank has the same name (case and spacing      |
|           | aside): the browser could not tell them apart; the later one fails     |
| identical | presets of different engine families measure exactly alike (to four     |
|           | digits on every axis and on centroid, attack time and flatness): the    |
|           | engine of at least one plays nothing of its own (a fallback, a silent   |
|           | engine), the fingerprint of a take that does not depend on the preset   |

With `--quotas FILE` ({"families": [[["fm"], 3], ...], "all": 7}: how many
presets a family, or several together, and the whole bank are to have) the
bank fails as a whole (`coverage`) when it has fewer; `--partial` reports the
shortfall without failing on it, for a bank still being made. Without the
file the coverage is not judged.

The references are measured as recorded (the whole file as one held note,
`analyse` on a WAV), the presets on the held note of `render`; both by the
same `character.zig`. With `--passed REPORT` only the reference files count
that the report lets pass. Exit 1 when a preset or the coverage fails, 2 when there is
nothing to check.
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
import tempfile
from collections import Counter
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
AXES = ["brightness", "warmth", "movement", "richness", "attack"]
# What the gate also holds a preset to, beside the stored five: the
# stereo width; the modulation rate only where something modulates.
GATE_AXES = AXES + ["width"]
# Struck and over: measured over the whole note, not its held part.
WHOLE_NOTE = {"pluck", "percussion", "bell"}
# Moves slowly: the movement is also measured on one note of five seconds (the
# phrase `sustain`), and the larger of the two counts.
SLOW = {"pad", "strings", "ambient", "texture"}
PROFILE_MIN_N = 5
# Of fewer references a single one would decide whether a tenth is not held.
HELD_MIN_N = 20
PROFILE_MARGIN = 0.10
# Five tests of the ears suite ask of every sound (1-Note to 5-DiesAway): fewer results, and nobody judged it.
SOUND_MIN_TESTS = 5
DUPLICATE_AXIS = 0.02


def analyse(tool: str, paths: list[Path], phrase: str | None = None) -> list[dict]:
    """The character of each path (a preset on the held note or `phrase`, or a
    WAV measured as recorded)."""
    with tempfile.TemporaryDirectory(dir=None) as tmp:
        out = Path(tmp) / "analyse.json"
        r = subprocess.run([tool, "analyse", "--json", str(out), *(["--phrase", phrase] if phrase else []), *map(str, paths)], capture_output=True, text=True)
        if not out.exists():
            raise SystemExit(f"bank_gate: analyse wrote nothing (exit {r.returncode}): {r.stderr.strip()[:300]}")
        return json.loads(out.read_text())["items"]


def movement_by(category: str) -> str:
    """The measurement the movement of a category is held to."""
    return "movement" if category in WHOLE_NOTE else "movement_hold"


def profiles_of(items: list[dict], categories: dict[str, str]) -> dict:
    """Per category: n and the 10th, 50th and 90th percentile of each axis."""
    by: dict[str, list[dict]] = {}
    for it in items:
        cat = categories.get(Path(it["path"]).stem.removesuffix("_raw"))
        if cat and all(it.get(a) is not None for a in AXES):
            by.setdefault(cat, []).append(it)
    def pct(values: list[float]) -> dict:
        return {str(q): round(float(np.percentile(values, q)), 4) for q in (10, 50, 90)}

    out = {}
    for cat, its in sorted(by.items()):
        out[cat] = {"n": len(its), "axes": {a: pct([i[a] for i in its]) for a in GATE_AXES
                                            if a != "movement" and all(i.get(a) is not None for i in its)}}
        field = movement_by(cat)
        moved = [i[field] for i in its if i.get(field) is not None]
        out[cat]["movement"] = {"by": field, "n": len(moved), "without": len(its) - len(moved), **(pct(moved) if moved else {})}
        modulated = [i["mod_rate"] for i in its if (i.get("mod_rate_hz") or 0) > 0 and i.get("mod_rate") is not None]
        out[cat]["mod_rate"] = {"n": len(modulated), **(pct(modulated) if modulated else {})}
    return out


def all_held(moved: dict) -> bool:
    """Whether the references of a category are held, as good as all: not being
    held lies under their 10th percentile, where every other target ends."""
    without = moved.get("without", 0)
    of = moved.get("n", 0) + without
    return of >= HELD_MIN_N and without < 0.1 * of


def profile_verdict(character: dict, profile: dict | None) -> tuple[bool | None, list[str]]:
    """(pass, the axes outside) against a category's target; None when it has none."""
    if profile is None or profile["n"] < PROFILE_MIN_N:
        return None, []
    outside = []
    targets = [(a, profile["axes"][a]) for a in GATE_AXES if a in profile["axes"] and character.get(a) is not None]
    rate = profile.get("mod_rate") or {}
    if (character.get("mod_rate_hz") or 0) > 0 and rate.get("n", 0) >= PROFILE_MIN_N:
        targets.append(("mod_rate", rate))
    moved = profile.get("movement") or {}
    if moved.get("n", 0) >= PROFILE_MIN_N and character.get(moved["by"]) is not None:
        targets.append((moved["by"], moved))
    elif moved and all_held(moved):
        outside.append(f"held for under half a second, as {moved.get('without', 0)} of {moved['n'] + moved.get('without', 0)} references are")
    for a, t in targets:
        lo, hi = t["10"] - PROFILE_MARGIN, t["90"] + PROFILE_MARGIN
        v = character[a]
        if not lo <= v <= hi:
            outside.append(f"{a} {v:.2f} outside {lo:.2f} to {hi:.2f}")
    return not outside, outside


def not_applicable(character: dict, profile: dict) -> dict[str, str]:
    """The measurements a preset was not held to, each with the reason."""
    out = {}
    moved = profile.get("movement")
    if moved is None:
        return out  # a profile written before this measurement
    if moved["n"] < PROFILE_MIN_N:
        out["movement"] = f"{moved['n']} references have it, {PROFILE_MIN_N} needed"
    elif character.get(moved["by"]) is None and not all_held(moved):
        out["movement"] = "held for under half a second"
    return out


def fingerprint(it: dict) -> tuple:
    return tuple(round(float(it.get(k) or 0), 4) for k in AXES + ["centroid_hz", "attack_ms", "flatness", "width", "mod_rate"])


def near(a: dict, b: dict) -> bool:
    return all(abs((a.get(k) or 0) - (b.get(k) or 0)) <= DUPLICATE_AXIS for k in GATE_AXES + ["mod_rate"])


def same_sound(tool: str, a: str, b: str) -> bool:
    r = subprocess.run([tool, "compare", a, "--with", b], capture_output=True, text=True)
    first = (r.stdout.split() or [""])[0]
    return first in ("same_samples", "same_sound")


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
    seconds of it, whichever is larger (`movement_held` keeps the former)."""
    slow = [p for p in items if categories.get(p) in SLOW]
    if not slow:
        return
    for it in measure([Path(p) for p in slow]):
        mine, long = items[str(Path(it["path"]))], it.get("movement_hold")
        mine["movement_held"] = mine.get("movement_hold")
        if long is not None:
            mine["movement_hold"] = max(long, mine["movement_held"] or 0.0)


def gate(tool: str, bank: Path, profiles: dict, compare=same_sound, check_fn=None, analyse_fn=analyse,
         sound_fn=None, clap: str | None = None, quotas: dict | None = None) -> dict:
    files = sorted(p for p in bank.rglob("*.wsp") if p.parent.name != "init")
    if not files:
        return {"presets": {}, "coverage": [], "summary": {"presets": 0}}
    checked = check_fn(files) if check_fn else run_check(tool, files)
    sounded = sound_fn(files) if sound_fn else run_sound(tool, files, bank, clap)
    chars = {str(Path(it["path"])): it for it in analyse_fn(tool, files)}
    with_slow_movement(chars, {str(f): json.loads(f.read_text()).get("meta", {}).get("category") for f in files},
                       lambda some: analyse_fn(tool, some, "sustain"))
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
        if it is None or any(it.get(a) is None for a in AXES):
            gates["profile"] = {"pass": False, "note": "no character measured"}
        else:
            ok, outside = profile_verdict(it, profiles.get(meta.get("category")))
            gates["profile"] = {"pass": ok, "outside": outside} if ok is not None else \
                {"pass": None, "note": f"no target for {meta.get('category')} (fewer than {PROFILE_MIN_N} references)"}
            if ok is not None:
                gates["profile"]["not_applicable"] = not_applicable(it, profiles[meta["category"]])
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
    keys = [k for k in presets if k in chars and all(chars[k].get(a) is not None for a in AXES)]
    for i, a in enumerate(keys):
        for b in keys[i + 1:]:
            pa, pb = presets[a], presets[b]
            if pa["category"] == pb["category"] and near(chars[a], chars[b]) and compare(tool, a, b):
                pb["gates"].setdefault("duplicate", {"pass": False, "of": []})["of"].append(a)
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
    summary = {"presets": len(presets), "passed": passed, "failed": len(presets) - passed, "failures_by_gate": by_gate,
               "not_applicable": {"movement": sum(1 for p in presets.values()
                                               if "movement" in p["gates"]["profile"].get("not_applicable", {})),
                                  **Counter(t for p in presets.values() for t in p["gates"]["sound"].get("not_applicable", {}))},
               "not_measured": dict(Counter(t for p in presets.values() for t in p["gates"]["sound"].get("not_measured", {}))),
               "coverage_short": [r for r in cov if not r["pass"]],
               "without_target": sorted({p["category"] for p in presets.values() if p["gates"]["profile"]["pass"] is None}),
               # These passed every other gate, but nobody compared their sound with a target.
               "passed_without_target": sum(1 for p in presets.values() if p["pass"] and p["gates"]["profile"]["pass"] is None)}
    return {"presets": presets, "coverage": cov, "summary": summary}


def preset_lines(report: dict) -> list[str]:
    """A line for each preset that fails, for each whose sound no target was there to judge, and for each test that
    left a question about the sound open."""
    lines = []
    for path, p in report["presets"].items():
        if not p["pass"]:
            lines.append(f"FAIL  {path}  {' '.join(p['failed'])}")
        profile = p["gates"]["profile"]
        if profile["pass"] is None:
            lines.append(f"NO TARGET  {path}  profile not judged: {profile['note']}")
        lines += [f"NOT MEASURED  {path}  {test}: {', '.join(what)}" for test, what in p["gates"]["sound"].get("not_measured", {}).items()]
    return lines


def run_check(tool: str, files: list[Path]) -> dict[str, dict]:
    with tempfile.TemporaryDirectory(dir=None) as tmp:
        out = Path(tmp) / "check.json"
        subprocess.run([tool, "check", "--factory", "--json", str(out), *map(str, files)], capture_output=True, text=True)
        if not out.exists():
            raise SystemExit("bank_gate: check wrote no report")
        return {str(Path(p["path"])): p for p in json.loads(out.read_text())["presets"]}


def sound_of(results: list[dict], files: list[Path], bank: Path) -> dict[str, dict]:
    """The ears suite's results (`<preset>:<test>`, the preset relative to
    `bank`) as each file's verdict: passed when it has tests and every one
    passed; the failed ones as findings; the score of every test. A test that
    has no question to ask of the sound is neither, as in the suite, and named
    with its reason: the suite allows it by the sound's category, never by the
    measurement alone. Fewer than SOUND_MIN_TESTS that judged it: not judged.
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
        if len(mine) < SOUND_MIN_TESTS:
            findings.append({"code": "not judged", "score": 0.0,
                             "detail": f"{len(mine)} tests of the ears suite judged it, at least {SOUND_MIN_TESTS} have to"})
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
        return sound_of(json.loads(out.read_text()), files, bank)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    pr = sub.add_parser("profile", help="the target of each category from reference audio")
    pr.add_argument("--tool", required=True)
    pr.add_argument("--audio", required=True, help="the folder of the reference audio (<name>.wav)")
    pr.add_argument("--categories", required=True, help="the category of each reference: a JSON object from name to category")
    pr.add_argument("--passed", help='a JSON report {"files": {"<name>.wav": {"pass": true}}}: only files that passed count')
    pr.add_argument("--out", required=True)
    g = sub.add_parser("gate", help="the gate of a bank")
    g.add_argument("--tool", required=True)
    g.add_argument("--bank", required=True)
    g.add_argument("--profiles", required=True)
    g.add_argument("--report", required=True)
    g.add_argument("--clap", help="the built worldsynth.clap: the gate sound judges the tests in the plugin too")
    g.add_argument("--quotas", help="how many presets each family and the bank are to have (see above)")
    g.add_argument("--partial", action="store_true", help="report a shortfall of the coverage without failing on it")
    args = ap.parse_args(argv)

    if args.cmd == "profile":
        wavs = sorted(p for p in Path(args.audio).iterdir() if p.suffix.lower() == ".wav")
        if args.passed:
            ok = {name for name, r in json.loads(Path(args.passed).read_text())["files"].items() if r["pass"]}
            wavs = [w for w in wavs if w.name in ok]
        if not wavs:
            print(f"bank_gate: no passed WAV in {args.audio}", file=sys.stderr)
            return 2
        categories = json.loads(Path(args.categories).read_text())
        prof = profiles_of(analyse(args.tool, wavs), categories)
        doc = {"what": "the target character of each category: percentiles of reference audio (bank_gate.py profile)",
               "min_n": PROFILE_MIN_N, "margin": PROFILE_MARGIN, "categories": prof}
        Path(args.out).write_text(json.dumps(doc, indent=1) + "\n")
        for cat, p in prof.items():
            rate = p["mod_rate"]
            print(f"{cat:11s} n {p['n']:3d}  " + "  ".join(f"{a} {t['10']:.2f}-{t['90']:.2f}" for a, t in p["axes"].items())
                  + (f"  {p['movement']['by']} {p['movement']['10']:.2f}-{p['movement']['90']:.2f} (n {p['movement']['n']})" if p["movement"]["n"] else "  movement none")
                  + (f"  mod_rate {rate['10']:.2f}-{rate['90']:.2f} (n {rate['n']})" if rate["n"] else "  mod_rate none"))
        return 0

    bank = Path(args.bank)
    if not bank.is_dir():
        print(f"bank_gate: {bank} is no folder", file=sys.stderr)
        return 2
    profiles = json.loads(Path(args.profiles).read_text())["categories"] if Path(args.profiles).exists() else {}
    quotas = json.loads(Path(args.quotas).read_text()) if args.quotas else None
    report = gate(args.tool, bank, profiles, clap=args.clap, quotas=quotas)
    if report["summary"]["presets"] == 0:
        print(f"bank_gate: no preset in {bank}", file=sys.stderr)
        return 2
    Path(args.report).write_text(json.dumps(report, indent=1) + "\n")
    s = report["summary"]
    print("\n".join(preset_lines(report)))
    for row in report["coverage"]:
        print(f"{'ok  ' if row['pass'] else 'SHORT'} {'+'.join(row['families']):28s} {row['have']:4d} of {row['want']}")
    print(f"bank_gate: {s['presets']} presets, {s['passed']} passed ({s['passed_without_target']} of them without a target), {s['failed']} failed {s['failures_by_gate'] or ''}; "
          f"no target for {', '.join(s['without_target']) or 'none'}; "
          f"not applicable: {', '.join(f'{what} {n}' for what, n in s['not_applicable'].items())}; "
          f"not measured: {', '.join(f'{what} {n}' for what, n in s['not_measured'].items()) or 'none'}; "
          f"report {args.report}")
    short = bool(s["coverage_short"]) and not args.partial
    return 1 if s["failed"] or short else 0


if __name__ == "__main__":
    sys.exit(main())
