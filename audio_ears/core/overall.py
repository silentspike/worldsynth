"""The closing line of a run: every path with its own count, and what is red in front."""
from .gates import GateID, ReleaseDecision

# A run ends with this when the machine did not run during recordings, however often they were repeated, a late window
# is still to be judged or a test was not checked (no baseline), and nothing that was measured failed:
# neither passed nor failed.
NOT_MEASURED = 76


def _part(path: str, judged: list[tuple[str, float, bool]]) -> str:
    """One path: how many passed, and the worst score with its test."""
    if not judged:
        return f"{path} not judged"
    name, score, _ = min(judged, key=lambda test: test[1])
    return f"{path} {sum(passed for _, _, passed in judged)}/{len(judged)} passed, worst {score:.1f} ({name})"


def overall_line(results: list[dict], decision: ReleaseDecision, ui_path: dict | None, run_problems: int = 0, code: int = 0) -> str:
    """`OVERALL: points/most (per cent)` of the pass inside the engine, then what is red, then each path.

    The points are those of the engine's own capture: a run whose copies over
    the loop failed read "100%, 18/18 passed" and ended with 1. So what is red
    stands right behind them, before anything that a search may cut off.
    `code` is what the run ends with: if it is not 0, the line says so.
    """
    decisive = [r for r in results if not r.get("informational")]
    info = len(results) - len(decisive)
    # What was compared with nothing has no score to count.
    checked = [r for r in decisive if not r.get("not_checked")]
    open_ones = [f"{r.get('name')} ({r['not_checked']})" for r in decisive if r.get("not_checked")]
    inside = [(str(r.get("name")), float(r.get("objective_score") or 0), bool(r.get("passed"))) for r in checked]
    points, most = sum(score for _, score, _ in inside), 10 * len(inside)

    red = [f"Gate {gate.value}" for gate, found in decision.gates.items() if not found.passed and not found.undecided]
    if decision.path_blockers:
        red.append("UI path")
    if run_problems:
        red.append("run error")
    if code == NOT_MEASURED and open_ones:
        state = f"INCOMPLETE: {len(open_ones)} not checked — "
    elif code == NOT_MEASURED:
        state = "OPEN: not all of it measured or judged — "
    elif red:
        state = f"RED: {', '.join(red)} — "
    elif code:
        state = f"RED: the run ends with {code} — "
    else:
        state = "" if checked else "NOTHING JUDGED — "

    parts = [_part("internal", inside)]
    analog = decision.gates.get(GateID.D)
    loop = [(str(t["judges"]), float(t.get("objective_score") or 0), bool(t.get("passed"))) for t in (analog.tests if analog else []) if t.get("judges")]
    parts.append(_part("UR22", loop))
    if ui_path is not None:
        parts.append(_part("UI", ui_path["judged"]) + (f", {len(ui_path['unmeasured'])} not measured" if ui_path["unmeasured"] else ""))
    timing = decision.gates.get(GateID.B)
    if timing is not None and timing.undecided and timing.summary:
        parts.append(f"Gate B {timing.summary}")
    parts.append(f"{info} informational")
    if open_ones:
        more = f" and {len(open_ones) - 6} more" if len(open_ones) > 6 else ""
        parts.append(f"{len(open_ones)} NOT CHECKED: {', '.join(open_ones[:6])}{more}")
    return f"OVERALL: {points:.1f}/{most} ({points / max(1, most) * 100:.0f}%) — " + state + "; ".join(parts)
