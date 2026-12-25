"""Every test below its target, over the summaries of any number of suites.

The suites say what to work on: a test below 9 on any of its paths, worst
first, with what was measured. A summary file is what a run writes
(`quality_results/<suite>_summary.json`, or what a chain copies out).
"""
from __future__ import annotations

import json
from pathlib import Path

TARGET = 9.0
PATHS = ("internal", "ui", "ur22")


def path_scores(test: dict) -> dict[str, float]:
    """The score of a test on every path that has one; `objective` for a test that names no path."""
    scores = {p: test.get(f"{p}_score") for p in PATHS}
    known = {p: float(s) for p, s in scores.items() if isinstance(s, (int, float))}
    if not known and isinstance(test.get("objective_score"), (int, float)):
        known["objective"] = float(test["objective_score"])
    return known


def below_target(summary: dict, target: float = TARGET) -> list[dict]:
    """The tests of one summary that miss `target` on some path, or have no score, or did not pass."""
    suite = summary.get("suite", "?")
    details = {r.get("name"): r for r in summary.get("results") or [] if isinstance(r, dict)}
    rows = []
    for test in summary.get("tests") or []:
        if not isinstance(test, dict):
            continue
        full = {**test, **details.get(test.get("name"), {})}
        if full.get("not_run"):
            # Something the engine does not do yet: listed, and judged by nothing.
            rows.append({"suite": suite, "name": full.get("name"), "worst": None, "path": None, "scores": {},
                         "detail": "", "informational": True, "missing_metrics": [], "not_run": full["not_run"]})
            continue
        if full.get("not_checked") and full.get("ui_passed") is not False:
            # Recorded and compared with nothing: below no target, and no pass either.
            rows.append({"suite": suite, "name": full.get("name"), "worst": None, "path": None, "scores": {},
                         "detail": "", "informational": False, "missing_metrics": [], "not_checked": full["not_checked"]})
            continue
        scores = path_scores(full)
        if not scores:
            rows.append({"suite": suite, "name": full.get("name"), "worst": None, "path": None, "scores": {},
                         "detail": "no score", "informational": bool(full.get("informational")),
                         "missing_metrics": full.get("missing_metrics") or []})
            continue
        path = min(scores, key=scores.get)
        if scores[path] >= target and full.get("passed") is not False:
            continue
        detail = full.get(f"{path}_detail") or full.get("detail") or ""
        rows.append({"suite": suite, "name": full.get("name"), "worst": scores[path], "path": path,
                     "scores": scores, "detail": str(detail), "informational": bool(full.get("informational")),
                     "missing_metrics": full.get("missing_metrics") or []})
    return rows


def _aside(row: dict) -> bool:
    """Listed for itself: not run, or run and compared with nothing."""
    return bool(row.get("not_run") or row.get("not_checked"))


def overview(files: list[str | Path], target: float = TARGET) -> tuple[list[dict], list[dict]]:
    """(one line a suite, every test below target worst first) of the summary files."""
    suites, rows = [], []
    for file in files:
        summary = json.loads(Path(file).read_text())
        tests = [t for t in summary.get("tests") or [] if isinstance(t, dict)]
        low = below_target(summary, target)
        suites.append({"suite": summary.get("suite", Path(file).stem), "tests": len(tests), "below": len(low),
                       "measured": str(summary.get("timestamp") or "")[:16],
                       "release_allowed": summary.get("release_allowed")})
        rows.extend(low)
    for suite in suites:
        suite["below"] = sum(1 for r in rows if r["suite"] == suite["suite"] and not _aside(r))
    rows.sort(key=lambda r: (_aside(r), -1.0 if r["worst"] is None else r["worst"], r["suite"], str(r["name"])))
    return suites, rows


def render(suites: list[dict], rows: list[dict], target: float = TARGET) -> str:
    out = [f"{'suite':18s} tests  below  release  measured"]
    for s in suites:
        out.append(f"{s['suite']:18s} {s['tests']:5d} {s['below']:6d}  {str(s['release_allowed']):7s}  {s['measured']}")
    out.append(f"\n{sum(s['tests'] for s in suites)} tests, {sum(s['below'] for s in suites)} below {target:g} on some path\n")
    waiting = [r for r in rows if r.get("not_run")]
    unchecked = [r for r in rows if r.get("not_checked")]
    rows = [r for r in rows if not _aside(r)]
    for r in rows:
        scores = " ".join(f"{p}={v:g}" for p, v in r["scores"].items()) or "-"
        worst = "   -" if r["worst"] is None else f"{r['worst']:4g}"
        note = " (informational)" if r["informational"] else ""
        out.append(f"{worst}  {r['suite']:16s} {str(r['name']):40s} {scores}{note}")
        if r["detail"]:
            out.append(f"      {r['detail']}")
        if r["missing_metrics"]:
            out.append(f"      not measured: {', '.join(r['missing_metrics'])}")
    if unchecked:
        out.append(f"\nnot checked ({len(unchecked)}):")
        for r in unchecked:
            out.append(f"      {r['suite']:16s} {str(r['name']):40s} {r['not_checked']}")
    if waiting:
        out.append(f"\nnot run, the engine does not do it yet ({len(waiting)}):")
        for r in waiting:
            out.append(f"      {r['suite']:16s} {str(r['name']):40s} {r['not_run']}")
    return "\n".join(out)
