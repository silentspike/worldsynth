"""The closing lines of a run count what the pass through the UI found."""
from audio_ears.core.gates import GateID, GateResult, ReleaseDecision
from audio_ears.core.path_scoring import merge_path_results, ui_path_line, ui_path_summary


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


def test_a_failure_through_the_ui_blocks_the_release():
    decision = ReleaseDecision()
    decision.gates[GateID.B] = GateResult(gate=GateID.B, passed=True)
    assert decision.release_allowed
    decision.path_blockers.append("UI path: 3/4 passed through the UI; failed: 1-ADSR (0)")
    assert not decision.release_allowed
    assert decision.blockers == ["UI path: 3/4 passed through the UI; failed: 1-ADSR (0)"]
