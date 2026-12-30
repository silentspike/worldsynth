"""When a suite may write a baseline: only in a run that was asked to (`--new-baselines`).

A suite that found no baseline used to keep its own recording as one. The
run after it compared the engine with what the same engine had played a
minute earlier and passed, so "passed" said nothing about a change. Now a
run without a baseline says `not checked` and leaves the disk as it was;
a baseline names the engine that played it and the day.

The files lie outside this repository. What is here is the registry
(data/baseline_registry.yaml): each file that was approved, by its checksum,
with the engine it was recorded from. A file that is not in it, or is not the
one that was approved, is no baseline: the test says so and is not checked.

    python -m audio_ears --suite golden --path internal --new-baselines
    python -m audio_ears.core.baselines --approve "a second run of the same engine passes"
    python -m audio_ears --suite golden --path internal

The last one is that second run: it is judged by the files just entered. The
registry is committed when it passes, and put back when it does not.
"""
import argparse
import hashlib
import json
import re
from datetime import date
from pathlib import Path

import yaml

# The suites that judge a sound against a file (filters.judge_against_baseline).
SUITES_WITH_BASELINES = ("taste", "golden", "regression")

NO_BASELINE = "no baseline"
DATA = Path(__file__).parent.parent / "data"
REGISTRY = DATA / "baseline_registry.yaml"
FOLDER = Path("quality_results/baselines")

_engine: dict | None = None  # the engine whose recordings become baselines, None in a normal run


def refusal(suites: list[str], through_ui: bool, info: dict | None) -> str | None:
    """Why this run may not record baselines, or None."""
    if not any(s in SUITES_WITH_BASELINES for s in suites):
        return f"--new-baselines: only {', '.join(SUITES_WITH_BASELINES)} compare with a baseline"
    if through_ui:
        return "--new-baselines records the engine alone: add --path internal"
    if info is None:
        return "--new-baselines: the engine does not say what it is (engine_info)"
    commit = str(info.get("commit") or "unknown")
    if commit == "unknown" or commit.endswith("-dirty"):
        return f"--new-baselines: the engine names no commit a baseline could be traced to ({commit})"
    if info.get("build") != "ReleaseFast":
        return f"--new-baselines: a baseline is recorded from a ReleaseFast build, this is {info.get('build')}"
    return None


def record_with(info: dict | None) -> None:
    """From here on recordings are kept as baselines of this engine; None ends it."""
    global _engine
    _engine = info


def recording() -> bool:
    return _engine is not None


def store(path: Path, fingerprint: dict) -> None:
    """Keep `fingerprint` as the baseline, with the commit of the engine and the day."""
    if _engine is None:
        raise RuntimeError(f"no baseline is written without --new-baselines: {path}")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps({**fingerprint, "engine_commit": _engine["commit"],
                                "recorded": date.today().isoformat()}, indent=2) + "\n")


def checksum(path: Path) -> str:
    return "sha256:" + hashlib.sha256(path.read_bytes()).hexdigest()


def _name(path: Path) -> str:
    """How the registry names a file: from its folder `baselines` on."""
    parts = path.absolute().parts
    return "/".join(parts[len(parts) - 1 - parts[::-1].index("baselines"):]) if "baselines" in parts else path.name


def _entries(text: str) -> list[dict]:
    """What a registry lists. One without an entry is written `baselines: []` or `baselines:`."""
    return yaml.safe_load(text)["baselines"] or []


def unapproved(path: Path) -> str | None:
    """Why the file at `path` is no approved baseline, or None."""
    name = _name(path)
    entry = next((e for e in _entries(REGISTRY.read_text()) if e.get("baseline_file") == name), None)
    if entry is None:
        return f"{name} is not in the registry of baselines"
    if entry.get("approved_by") in (None, "", "pending"):
        return f"{name} waits for approval"
    if (found := checksum(path)) != entry.get("file_hash"):
        return f"{name} is not the file that was approved ({found[7:19]}, approved {str(entry.get('file_hash'))[7:19]})"
    return None


def _version(catalog: str) -> str:
    return str(yaml.safe_load((DATA / f"{catalog}.yaml").read_text())["version"])


def _without(text: str, names) -> str:
    """The registry without the entries of these files; every other line of it stays, the comments too."""
    lines, kept, at = text.splitlines(keepends=True), [], 0
    while at < len(lines):
        end = at + 1
        if lines[at].startswith("  - "):
            while end < len(lines) and lines[end].startswith("    "):
                end += 1
            if yaml.safe_load("".join(lines[at:end]))[0].get("baseline_file") in names:
                at = end
                continue
        kept += lines[at:end]
        at = end
    return "".join(kept)


def approve(files: list[Path], by: str) -> list[str]:
    """Enter `files` into the registry, each in the place of what stood there under its name; returns their names.
    Only what `--new-baselines` recorded: a file that names no engine is refused, and then nothing is entered.
    One that is approved already keeps its entry, with what it was approved by."""
    new = {}
    for path in files:
        if unapproved(path) is None:
            continue
        kept = json.loads(path.read_text())
        if not kept.get("engine_commit") or not kept.get("recorded"):
            raise ValueError(f"{path} names no engine and no day: record it with --new-baselines")
        name = _name(path)
        new[name] = {"patch_id": path.stem, "baseline_file": name,
                     "suite": "regression" if path.parent.name == "regression" else "golden" if path.stem.startswith("gp_") else "taste",
                     "file_hash": checksum(path), "engine_commit": kept["engine_commit"], "recorded": kept["recorded"],
                     "approved_by": " ".join(by.split()), "approved_at": date.today().isoformat(),
                     # What catalog._validate_baselines holds against the catalogs of the day.
                     "compatibility": {"tests_catalog_version": _version("tests_catalog"),
                                       "metrics_catalog_version": _version("metrics_catalog")}}
    if not new:
        return []
    before = REGISTRY.read_text()
    text = _without(before, new).rstrip("\n") + "\n"
    # The first entries of an empty registry: below `baselines: []` they would be no list of it.
    text = re.sub(r"^baselines: *\[ *\]", "baselines:", text, count=1, flags=re.M)
    for name in sorted(new):
        text += "".join(f"  {line}\n" for line in yaml.safe_dump([new[name]], sort_keys=False, allow_unicode=True, width=10**6).splitlines())
    others = [e for e in _entries(before) if e.get("baseline_file") not in new]
    try:
        holds = _entries(text) == others + [new[n] for n in sorted(new)]
    except yaml.YAMLError:
        holds = False
    if not holds:
        raise ValueError(f"{REGISTRY} is not written as this command can add to it: nothing was entered")
    REGISTRY.write_text(text)
    return sorted(new)


def not_checked(why: str, **more) -> dict:
    """A verdict that is none: nothing was compared, so it neither passed nor drifted."""
    return {"passed": False, "score": 0, "not_checked": why, "note": f"not checked: {why}", **more}


def tally(results: list[dict]) -> str:
    """`27/30 passed`, with the results that compared nothing counted apart."""
    open_ones = sum(1 for r in results if r.get("not_checked"))
    passed = sum(1 for r in results if r.get("passed"))
    return f"{passed}/{len(results) - open_ones} passed" + (f", {open_ones} not checked" if open_ones else "")


def main() -> None:
    parser = argparse.ArgumentParser(description="Enter recorded baselines into the registry")
    parser.add_argument("--approve", metavar="BY", required=True, help="what they are approved by")
    parser.add_argument("files", nargs="*", type=Path, help="default: every one in quality_results/baselines that names its engine and is not approved yet")
    args = parser.parse_args()
    files = args.files
    if not files:
        engine_of = {p: json.loads(p.read_text()).get("engine_commit") for p in sorted(FOLDER.rglob("*.json"))}
        files = [p for p, engine in engine_of.items() if engine and unapproved(p)]
        if not files:
            raise SystemExit(f"nothing in {FOLDER} that was recorded and waits for approval")
        # One reason stands for one recording. Files of another engine have one of their own.
        if len(engines := sorted({engine_of[p] for p in files})) > 1:
            raise SystemExit(f"recorded from {len(engines)} engines ({', '.join(engines)}): name the files that are approved by this")
    try:
        names = approve(files, args.approve)
    except ValueError as error:
        raise SystemExit(str(error)) from None
    if kept := len(files) - len(names):
        print(f"{kept} approved already, left as entered")
    print(f"{len(names)} entered into {REGISTRY}: {', '.join(names)}")


if __name__ == "__main__":
    main()
