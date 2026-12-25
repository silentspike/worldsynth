"""The closing line of a run says of every path what it found, and never looks green when a gate is red."""
import re
from pathlib import Path

from audio_ears.core.gates import GateID, GateResult, ReleaseDecision, evaluate_gate_c, evaluate_gate_d
from audio_ears.core.overall import NOT_MEASURED, overall_line
from audio_ears.core.path_scoring import merge_path_results, ui_path_summary

CALIBRATION = {"ur22_noise_floor_db": -90.0}


def _results(inside, loop):
    return [{"name": name, "suite": "s", "gate": "quality", "objective_score": score, "passed": score >= 9, "ur22_score": loop[name]}
            for name, score in inside.items()]


def _line(results, ui_path=None, blockers=(), problems=0):
    decision = ReleaseDecision({GateID.C: evaluate_gate_c(results), GateID.D: evaluate_gate_d(CALIBRATION, [], results)}, list(blockers))
    return overall_line(results, decision, ui_path, problems)


def test_a_red_gate_d_does_not_look_green():
    # 18 of 18 inside the engine, one copy over the loop at 6: the line read "100%, 18/18 passed" and the run ended with 1.
    inside = {f"{k}-Range": 10 for k in range(1, 19)}
    line = _line(_results(inside, {**inside, "5-Range": 6}))
    assert line.startswith("OVERALL: 180.0/180 (100%) — RED: Gate D — "), line
    assert "internal 18/18 passed, worst 10.0" in line and "UR22 17/18 passed, worst 6.0 (5-Range)" in line


def test_green_on_every_path_names_the_worst_of_each():
    results = _results({"a": 10, "b": 9.5}, {"a": 9, "b": 10})
    merge_path_results(results, [{"name": "a", "objective_score": 10, "passed": True}, {"name": "b", "objective_score": 9, "passed": True}])
    line = _line(results, ui_path_summary(results))
    assert "RED" not in line
    assert "internal 2/2 passed, worst 9.5 (b); UR22 2/2 passed, worst 9.0 (a); UI 2/2 passed, worst 9.0 (b)" in line


def test_a_red_ui_path_and_a_run_error_stand_in_front():
    results = _results({"a": 10}, {"a": 10})
    merge_path_results(results, [{"name": "a", "objective_score": 3, "passed": False}])
    line = _line(results, ui_path_summary(results), blockers=["UI path: 0/1"], problems=1)
    assert "— RED: UI path, run error — " in line and "UI 0/1 passed, worst 3.0 (a)" in line


def test_a_gate_that_decided_nothing_is_not_red_and_a_path_not_run_says_so():
    results = _results({"a": 10}, {"a": 10}) + [{"name": "i", "informational": True}, {"name": "n", "not_checked": "no baseline", "objective_score": 10}]
    decision = ReleaseDecision({GateID.B: GateResult(GateID.B, False, undecided=True), GateID.D: evaluate_gate_d(CALIBRATION, [], results, analog_path=False)})
    line = overall_line(results, decision, None)
    assert "RED" not in line and "UR22 not judged" in line and "UI" not in line
    assert line.endswith("1 informational; 1 NOT CHECKED: n (no baseline)") and line.startswith("OVERALL: 10.0/10 (100%)")


def test_a_run_that_is_not_measured_in_full_or_ends_red_for_another_reason_does_not_look_green():
    results = _results({"a": 10}, {"a": 10})
    decision = ReleaseDecision({GateID.C: evaluate_gate_c(results)}, [])
    for code, says in ((NOT_MEASURED, "OPEN: not all of it measured or judged"), (1, "RED: the run ends with 1")):
        assert overall_line(results, decision, None, 0, code).startswith(f"OVERALL: 10.0/10 (100%) — {says} — internal 1/1")
    # Recordings the machine did not run for shut the path: open, not red, as nothing that was measured failed.
    assert "OPEN" in overall_line(results, ReleaseDecision({}, ["UI path: not measured: a"]), None, 0, NOT_MEASURED)
    assert overall_line([], ReleaseDecision({}), None).startswith("OVERALL: 0.0/0 (0%) — NOTHING JUDGED — ")


def test_what_reads_the_line_still_finds_its_numbers():
    inside = {f"{k}-Range": 10 for k in range(1, 19)}
    line = _line(_results(inside, {**inside, "5-Range": 6}), blockers=["UI path: x"], problems=1)
    found = re.search(r"(OVERALL: [\d.]+/[\d.]+ \([\d.]+ ?%\)[^\n|]{0,120}?(\d+)/(\d+) passed[^\n|]{0,80})", line)
    assert found and found.groups()[1:] == ("18", "18") and "RED: Gate D, UI path, run error" in found[0]
    assert line.index("RED") < 60  # before anything a narrow terminal or a `cut` takes away


def test_the_run_prints_this_line():
    text = (Path(__file__).resolve().parents[1] / "__main__.py").read_text()
    assert text.count("overall_line(all_results, decision, ui_path, len(run_problems), outcome_code)") == 1 and "OVERALL:" not in text
