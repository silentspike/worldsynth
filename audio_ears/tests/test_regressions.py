"""Regression Tests — known bugs that must NEVER recur.

These tests validate critical invariants without needing engine/network.
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent.parent.parent))

from audio_ears.core.gate_aggregator import (
    aggregate_gate, validate_gate_invariants
)
from audio_ears.core.catalog import (
    GateAggregation, RuntimeTestResult, RuntimeGateResult, TestStatus
)
from audio_ears.core.report_validator import validate_report


def test_p2_false_blocker():
    """P2-BassRetain: passed test must NEVER appear as gate blocker."""
    gate_def = GateAggregation(
        quality_tests=["P1-Smoothness", "P2-BassRetain"],
        fail_on_named_blockers=["P2"],
        min_quality_average_score=8.5,
    )
    results = [
        RuntimeTestResult(id="P1-Smoothness", status=TestStatus.PASS, score=9.0),
        RuntimeTestResult(id="P2-BassRetain", status=TestStatus.PASS, score=7.0),
    ]
    gr = aggregate_gate(gate_def, results)

    # P2 is PASSED — it must NOT appear as a named blocker
    for b in gr.blockers:
        assert "P2" not in b or "Named blocker" not in b, \
            f"P2-Bug REGRESSION! Passed test listed as blocker: {b}"
    print("  PASS: P2 false blocker regression")


def test_p2_real_fail_is_blocker():
    """P2 FAIL must correctly block the gate."""
    gate_def = GateAggregation(
        quality_tests=["P1-Smoothness", "P2-BassRetain"],
        fail_on_named_blockers=["P2"],
        min_quality_average_score=8.5,
    )
    results = [
        RuntimeTestResult(id="P1-Smoothness", status=TestStatus.PASS, score=9.0),
        RuntimeTestResult(id="P2-BassRetain", status=TestStatus.FAIL, score=3.0),
    ]
    gr = aggregate_gate(gate_def, results)
    assert gr.status == TestStatus.FAIL, "P2 FAIL should block gate!"
    assert any("P2" in b for b in gr.blockers), "P2 should be listed as blocker!"
    print("  PASS: P2 real fail correctly blocks")


def test_no_0_of_0():
    """Gate with executed tests must never show 0/0."""
    gate_def = GateAggregation(
        quality_tests=["A", "B"],
        min_quality_average_score=8.0,
    )
    results = [
        RuntimeTestResult(id="A", status=TestStatus.PASS, score=9.0),
        RuntimeTestResult(id="B", status=TestStatus.PASS, score=8.0),
    ]
    gr = aggregate_gate(gate_def, results)
    assert gr.pass_count > 0, "0/0 bug: pass_count should be > 0"
    assert gr.executed_count > 0, "0/0 bug: executed_count should be > 0"
    errors = validate_gate_invariants(gr, results)
    for e in errors:
        assert "0/0" not in e, f"0/0 invariant violated: {e}"
    print("  PASS: No 0/0 bug")


def test_status_sum_consistency():
    """passed + failed + not_run + info == total."""
    gate_def = GateAggregation(
        quality_tests=["A", "B", "C"],
        min_quality_average_score=8.0,
    )
    results = [
        RuntimeTestResult(id="A", status=TestStatus.PASS, score=10.0),
        RuntimeTestResult(id="B", status=TestStatus.FAIL, score=3.0),
        RuntimeTestResult(id="C", status=TestStatus.NOT_RUN),
    ]
    gr = aggregate_gate(gate_def, results)
    total = gr.pass_count + gr.fail_count + gr.not_run_count + gr.info_count
    assert total == len(results), \
        f"Sum mismatch: {total} != {len(results)} (P={gr.pass_count} F={gr.fail_count} NR={gr.not_run_count} I={gr.info_count})"
    print("  PASS: Status sum consistent")


def test_not_run_no_score():
    """NOT_RUN test must have score=None."""
    r = RuntimeTestResult(id="X", status=TestStatus.NOT_RUN)
    assert r.score is None, f"NOT_RUN has score={r.score}!"
    print("  PASS: NOT_RUN has no score")


def test_false_blocker_report_validator():
    """Report validator catches passed test flagged as blocker."""
    results = [
        {"name": "P2-BassRetain", "passed": True, "objective_score": 7, "blocker": True},
    ]
    findings = validate_report(results)
    has_false = any(f["code"] == "E_FALSE_BLOCKER" for f in findings)
    assert has_false, f"Report validator missed false blocker! findings={findings}"
    print("  PASS: Report validator catches false blocker")


def test_dev_not_release_label():
    """Dev run should never claim release NO-GO."""
    results = [
        {"name": "A", "passed": True, "objective_score": 10, "release_status": "NO-GO"},
    ]
    findings = validate_report(results, tier="dev")
    has_label = any("release" in f["message"].lower() for f in findings)
    assert has_label, "Dev with release label not caught!"
    print("  PASS: Dev run doesn't claim release NO-GO")


if __name__ == "__main__":
    tests = [
        test_p2_false_blocker,
        test_p2_real_fail_is_blocker,
        test_no_0_of_0,
        test_status_sum_consistency,
        test_not_run_no_score,
        test_false_blocker_report_validator,
        test_dev_not_release_label,
    ]

    print(f"Running {len(tests)} regression tests...\n")
    passed = 0
    failed = 0
    for test in tests:
        try:
            test()
            passed += 1
        except AssertionError as e:
            print(f"  FAIL: {test.__name__}: {e}")
            failed += 1
        except Exception as e:
            print(f"  ERROR: {test.__name__}: {type(e).__name__}: {e}")
            failed += 1

    print(f"\n{'='*40}")
    print(f"Results: {passed}/{len(tests)} PASS, {failed} FAIL")
    if failed == 0:
        print("ALL REGRESSION TESTS PASSED")
    else:
        print("REGRESSION TESTS FAILED!")
        sys.exit(1)
