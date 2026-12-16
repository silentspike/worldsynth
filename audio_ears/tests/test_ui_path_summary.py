"""The closing lines of a run count what the pass through the UI found."""
from audio_ears.core.gates import GateID, GateResult, ReleaseDecision
from audio_ears.core.path_scoring import merge_path_results, ui_path_line, ui_path_summary
from audio_ears.core.ui_ledger import UiLedger


def internal(name, score=10):
    return {"name": name, "objective_score": score, "passed": score >= 8}


def test_a_run_without_the_ui_has_no_summary():
    assert ui_path_summary([internal("1-ADSR"), internal("2-Retrigger")]) is None


def test_a_test_that_fails_through_the_ui_is_counted_and_named():
    results = [internal("1-ADSR"), internal("2-Retrigger"), internal("3-Zipper"), internal("4-RapidRetrig", 9)]
    through_ui = [internal("1-ADSR", 0), internal("2-Retrigger"), internal("3-Zipper"), internal("4-RapidRetrig", 9)]
    through_ui[0]["detail"] = "off the envelope by 100 %"
    merge_path_results(results, through_ui)

    # The internal pass is what it was.
    assert all(result["passed"] for result in results)
    summary = ui_path_summary(results)
    assert (summary["passed"], summary["count"]) == (3, 4)
    assert (summary["points"], summary["max"]) == (29.0, 40)
    assert summary["failed"] == [{"name": "1-ADSR", "score": 0, "detail": "off the envelope by 100 %"}]
    assert ui_path_line(summary) == "3/4 passed through the UI; failed: 1-ADSR (0)"


def test_all_passing_through_the_ui_says_so():
    results = [internal("1-ADSR"), internal("2-Retrigger")]
    merge_path_results(results, [internal("1-ADSR"), internal("2-Retrigger", 8)])
    summary = ui_path_summary(results)
    assert summary["failed"] == []
    assert ui_path_line(summary) == "2/2 passed through the UI"


def test_a_score_without_a_verdict_passes_from_the_target():
    # filters and oscillators set the UI score themselves. Nine is the
    # target of every test; eight, the functional pass, was enough here.
    summary = ui_path_summary([{"name": "a", "ui_score": 9.0}, {"name": "b", "ui_score": 8.9}, {"name": "c", "ui_score": None}])
    assert (summary["passed"], summary["count"]) == (1, 2)
    assert [failed["name"] for failed in summary["failed"]] == ["b"]


def test_what_is_informational_or_did_not_run_through_the_ui_is_left_out():
    results = [internal("a"), internal("b")]
    merge_path_results(results, [internal("a", 0)])  # b has no pass through the UI
    results.append({"name": "info", "informational": True, "ui_score": 0, "ui_passed": False})
    summary = ui_path_summary(results)
    assert summary["count"] == 1 and summary["passed"] == 0


def test_what_was_not_measured_is_neither_passed_nor_failed():
    # A trial on a disturbed machine said "5/6 passed through the UI" with five tests that had no good recording.
    results = [internal("1-ADSR"), internal("2-Retrigger"), internal("6-Random")]
    merge_path_results(results, [internal("1-ADSR"), internal("2-Retrigger"), internal("6-Random", 3)])
    ledger = UiLedger()
    ledger.not_measured(["1-ADSR", "6-Random"], "the host took 20 % of the processors' time")
    summary = ui_path_summary(results, ledger.why_unmeasured)
    assert (summary["passed"], summary["count"], summary["points"], summary["max"]) == (1, 1, 10.0, 10)
    assert summary["failed"] == [] and summary["unmeasured"] == ["1-ADSR", "6-Random"]
    assert ui_path_line(summary) == "1/1 passed through the UI; not measured: 2"
    ledger.not_measured([], "the window stood still")
    everything = ui_path_summary(results, ledger.why_unmeasured)
    assert ui_path_line(everything) == "0/0 passed through the UI; not measured: 3"


def test_a_failure_through_the_ui_blocks_the_release():
    decision = ReleaseDecision()
    decision.gates[GateID.B] = GateResult(gate=GateID.B, passed=True)
    assert decision.release_allowed
    decision.path_blockers.append("UI path: 3/4 passed through the UI; failed: 1-ADSR (0)")
    assert not decision.release_allowed
    assert decision.blockers == ["UI path: 3/4 passed through the UI; failed: 1-ADSR (0)"]


def test_every_test_of_lfo_env_says_what_it_is_judged_on():
    # A test without its recordings cannot keep its result when another's was spoilt: the suite then counts as a whole.
    import re
    from pathlib import Path

    from audio_ears.__main__ import _judged_on
    from audio_ears.suites import lfo_env
    source = Path(lfo_env.__file__).read_text()
    tests = set(re.findall(r'"name": "([^"]+)"', source)) | {lfo_env.STEP_NAME, lfo_env.RANDOM_NAME, lfo_env.SMOOTH[0]}
    judged = _judged_on(lfo_env)
    assert set(judged) == tests
    # And no result is reported that is not one of them.
    assert source.split("def run_lfo_env_suite")[1].count("report(results, ") == len(tests)
    assert all(f'"{name}"' in source.split("def run_lfo_env_suite")[1] or name in (lfo_env.STEP_RECORDING, lfo_env.RANDOM_RECORDING)
               for names in judged.values() for name in names)
