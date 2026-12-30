"""A sound with no baseline to be compared with is open: the run is incomplete, says which and why, never green."""
import re
from pathlib import Path

import pytest

from audio_ears.core import overall
from audio_ears.core.baselines import NO_BASELINE
from audio_ears.core.gates import GateID, ReleaseDecision, evaluate_gate_c, evaluate_gate_d, evaluate_gate_e, gate_e_results
from audio_ears.core.overall import NOT_MEASURED, overall_line
from audio_ears.core.path_scoring import merge_path_results, ui_path_summary
from audio_ears.core.reading import at_least, judge
from audio_ears.core.transport import is_red


def not_checked(name, gate, why=NO_BASELINE):
    """As `regression`, `taste` and the golden patches say it."""
    return {"name": name, "gate": gate, "objective_score": 0, "passed": False, "detail": f"not checked: {why}", "not_checked": why}


def decided(results, **gate_d):
    gates = {GateID.C: evaluate_gate_c(results), GateID.D: evaluate_gate_d({}, [], results, **{"analog_path": False, **gate_d})}
    if of_e := gate_e_results(results):
        gates[GateID.E] = evaluate_gate_e(of_e)
    return ReleaseDecision(gates)


def passes(name, gate="hard"):
    return judge(name, gate, [at_least("level", 10.0, nine=5.0, ten=8.0, unit="dB", where="here")])


@pytest.mark.parametrize("gate", ["regression", "taste"])
def test_a_missing_baseline_leaves_the_run_incomplete_not_green_and_not_red(gate):
    results = [passes(f"{n}-Good") for n in range(4)] + [passes("R-Pad", gate), not_checked("R-Bass", gate)]
    decision = decided(results)
    assert decision.verdict == "INCOMPLETE" and not decision.release_allowed and not is_red(results[-1])
    line = overall_line(results, decision, None, 0, NOT_MEASURED)
    assert line.startswith("OVERALL: 50.0/50 (100%) — INCOMPLETE: 1 not checked — internal 5/5 passed"), line
    assert "1 NOT CHECKED: R-Bass (no baseline)" in line and "RED" not in line
    # The same run with the baseline there.
    assert decided(results[:-1]).verdict == "GO"


@pytest.mark.parametrize("gate", ["hard", "regression"])
def test_a_failed_test_beside_it_is_still_red(gate):
    results = [passes("1-Good"), {**passes("2-Bad", gate), "objective_score": 3.0, "passed": False}, not_checked("R-Bass", "regression")]
    decision = decided(results)
    assert decision.verdict == "NO-GO" and any("2-Bad" in blocker for blocker in decision.blockers)
    line = overall_line(results, decision, None, 0, 1)
    assert "RED: Gate" in line and "INCOMPLETE" not in line and "1 NOT CHECKED: R-Bass (no baseline)" in line


def through_the_window(inside, window):
    """One test as both passes found it, beside one that passes on both: (results, summary, decision)."""
    results = merge_path_results([inside, passes("1-Good")], [window, passes("1-Good")])
    summary = ui_path_summary(results)
    decision = decided(results)
    decision.path_blockers = ["UI path"] if summary["failed"] else []
    return results, summary, decision


def test_a_fail_through_the_window_is_red_though_it_was_not_checked_inside():
    silent = {**passes("R-Bass", "regression"), "objective_score": 0.0, "passed": False, "detail": "nothing was recorded"}
    results, summary, decision = through_the_window(not_checked("R-Bass", "regression", "no baseline"), silent)
    assert [f["name"] for f in summary["failed"]] == ["R-Bass"] and summary["count"] == 2
    assert is_red(results[0]) and decision.verdict == "NO-GO"


def test_what_was_not_checked_through_the_window_is_open_and_a_fail_inside_stays():
    open_there = not_checked("R-Bass", "regression", "no baseline")
    for inside in (not_checked("R-Bass", "regression", "no baseline"), passes("R-Bass", "regression")):
        results, summary, decision = through_the_window(inside, dict(open_there))
        assert summary["failed"] == [] and summary["count"] == 1
        assert not is_red(results[0]) and decision.verdict == "INCOMPLETE"
    assert results[0]["not_checked"] == "through the window: no baseline"
    bad = {**passes("R-Bass", "regression"), "objective_score": 3.0, "passed": False}
    results, _, decision = through_the_window(bad, dict(open_there))
    assert is_red(results[0]) and decision.verdict == "NO-GO"


def test_the_gate_of_the_loop_asks_for_no_copy_of_it_and_for_every_other():
    results = [{**passes("1-Good"), "ur22_score": 10}, not_checked("R-Bass", "regression")]
    of_the_loop = {"analog_path": True}
    assert "D-UR22-R-Bass" not in {t["name"] for t in decided(results, **of_the_loop).gates[GateID.D].tests}
    without = {t["name"] for t in decided(results + [passes("3-NoCopy")], **of_the_loop).gates[GateID.D].tests if not t["passed"]}
    assert "D-UR22-3-NoCopy" in without


def test_many_are_counted_and_the_first_named():
    results = [not_checked(f"R-{n}", "regression") for n in range(9)]
    line = overall_line(results, decided(results), None, 0, NOT_MEASURED)
    assert re.search(r"9 NOT CHECKED: R-0 .* R-5 \(no baseline\) and 3 more$", line), line


def test_the_run_ends_with_open():
    """A caller that reads the code alone sees neither a pass nor a fail."""
    text = (Path(overall.__file__).resolve().parents[1] / "__main__.py").read_text()
    assert '"INCOMPLETE": NOT_MEASURED' in text
