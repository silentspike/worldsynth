"""Snapshot Tests — deterministic report output from known inputs.

These tests verify that identical metrics produce identical scores,
ensuring the scoring pipeline is reproducible.
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent.parent.parent))

from audio_ears.core.catalog import load_all, HealthResult
from audio_ears.core.test_interpreter import evaluate_test
from audio_ears.core.gate_aggregator import aggregate_gate


DATA_DIR = Path(__file__).parent.parent / "data"


def _load_ctx():
    return load_all(
        catalog_path=DATA_DIR / "tests_catalog.yaml",
        metrics_path=DATA_DIR / "metrics_catalog.yaml",
        pack_path=DATA_DIR / "golden_patch_pack.yaml",
        baseline_path=DATA_DIR / "baseline_registry.yaml",
        manifest_path=DATA_DIR / "golden_patch_manifest.yaml",
        profiles_path=DATA_DIR / "golden_patch_run_profiles.yaml",
        listening_path=DATA_DIR / "listening_manifest.yaml",
        cal_internal_path=DATA_DIR / "calibration_internal.yaml",
        cal_ui_path=DATA_DIR / "calibration_ui.yaml",
        cal_ur22_path=DATA_DIR / "calibration_ur22.yaml",
        profile_id="dev_filters_only",
    )


def test_snapshot_zipper_scores():
    """Zipper test: known bends → known scores, and 0 where the cutoff never moved (deterministic)."""
    ctx = _load_ctx()
    td = ctx.test_defs["17-Zipper"]
    health = HealthResult(ok=True, findings=[])

    expected = {
        1.0: (10.0, "PASS"),
        1.4: (9.0, "PASS"),
        2.4: (8.0, "PASS"),
        8.5: (5.0, "FAIL"),
        40.0: (3.0, "FAIL"),
    }

    for bend, (exp_score, exp_status) in expected.items():
        r = evaluate_test(td, {"worst_bend": bend, "swing_db": 6.0}, health=health)
        assert r.score == exp_score, \
            f"bend={bend}: expected score={exp_score}, got {r.score}"
        assert r.status.value == exp_status, \
            f"bend={bend}: expected status={exp_status}, got {r.status.value}"

    assert evaluate_test(td, {"worst_bend": 1.0, "swing_db": 0.0}, health=health).status.value == "FAIL"
    print("  PASS: Zipper scores deterministic (5 scenarios)")


def test_snapshot_gain_match_scores():
    """GainMatch test: known spreads → known scores."""
    ctx = _load_ctx()
    td = ctx.test_defs["18-GainMatch"]
    health = HealthResult(ok=True, findings=[])

    expected = {
        1.0: (10.0, "PASS"),   # < 1.5dB = perfect
        1.8: (9.0, "PASS"),    # < 2dB = strong
        2.5: (8.0, "PASS"),    # < 3dB = pass
        4.0: (5.0, "FAIL"),    # < 6dB = soft_fail
        8.0: (3.0, "FAIL"),    # >= 6dB = hard_fail
    }

    for spread, (exp_score, exp_status) in expected.items():
        r = evaluate_test(td, {"gain_match_db": spread}, health=health)
        assert r.score == exp_score, \
            f"spread={spread}: expected score={exp_score}, got {r.score}"
        assert r.status.value == exp_status, \
            f"spread={spread}: expected status={exp_status}, got {r.status.value}"

    print("  PASS: GainMatch scores deterministic (5 scenarios)")


def test_snapshot_gate_c_aggregation():
    """Gate C aggregation: known test results → known gate status."""
    ctx = _load_ctx()

    from audio_ears.core.catalog import RuntimeTestResult, TestStatus
    gate_c = ctx.gate_aggregations["gate_c"]

    # All hard tests pass, quality avg = 9.0
    results = []
    for tid in gate_c.hard_tests:
        results.append(RuntimeTestResult(id=tid, status=TestStatus.PASS, score=10.0))
    for tid in gate_c.quality_tests:
        results.append(RuntimeTestResult(id=tid, status=TestStatus.PASS, score=9.0))
    for tid in gate_c.informational_tests:
        results.append(RuntimeTestResult(id=tid, status=TestStatus.INFO, score=7.0))

    gr = aggregate_gate(gate_c, results, ctx.catalog.get("reporting_rules", {}))
    assert gr.status == TestStatus.PASS, f"Expected PASS, got {gr.status}"
    assert len(gr.blockers) == 0, f"Expected 0 blockers, got {gr.blockers}"
    print("  PASS: Gate C all-pass → PASS (deterministic)")

    # One hard test fails → gate FAIL
    results2 = list(results)
    results2[0] = RuntimeTestResult(id=gate_c.hard_tests[0], status=TestStatus.FAIL, score=0.0)
    gr2 = aggregate_gate(gate_c, results2, ctx.catalog.get("reporting_rules", {}))
    assert gr2.status == TestStatus.FAIL, f"Expected FAIL, got {gr2.status}"
    assert len(gr2.blockers) > 0
    print("  PASS: Gate C hard-fail → FAIL (deterministic)")


def test_gate_c_quality_only_suite_passes_without_hard_tests():
    """Quality-only DSP suites must not fail as missing hard tests."""
    from audio_ears.core.gates import evaluate_gate_c

    results = [
        {"name": "q1", "gate": "quality", "passed": True, "objective_score": 9},
        {"name": "q2", "gate": "quality", "passed": True, "objective_score": 10},
        {"name": "d1", "gate": "digital", "passed": True},
    ]

    gate = evaluate_gate_c(results)
    assert gate.passed is True, f"Expected PASS, got {gate}"
    assert gate.blocker == "", f"Unexpected blocker: {gate.blocker}"
    print("  PASS: Gate C quality-only suite → PASS")


def test_gate_c_informational_only_suite_is_non_blocking():
    """Informational-only DSP suites are allowed to be non-blocking."""
    from audio_ears.core.gates import evaluate_gate_c

    results = [
        {"name": "d1", "gate": "digital", "passed": True},
        {"name": "d2", "gate": "digital", "passed": True},
    ]

    gate = evaluate_gate_c(results)
    assert gate.passed is True, f"Expected PASS, got {gate}"
    assert gate.blocker == "", f"Unexpected blocker: {gate.blocker}"
    print("  PASS: Gate C informational-only suite → PASS")


def test_gate_d_digital_only_suite_is_non_blocking():
    """A suite with nothing but informational tests must not require UR22 signal."""
    from audio_ears.core.gates import evaluate_gate_d

    gate = evaluate_gate_d(
        {"ur22_noise_floor_db": -90.0},
        [{"name": "d1", "ur22_rms": -300.0}, {"name": "d2", "ur22_rms": -300.0}],
        [
            {"name": "d1", "gate": "digital", "passed": True, "informational": True},
            {"name": "d2", "gate": "digital", "passed": True, "informational": True},
        ],
    )
    assert gate.passed is True, f"Expected PASS, got {gate}"
    assert gate.blocker == "", f"Unexpected blocker: {gate.blocker}"
    print("  PASS: Gate D digital-only suite → PASS")


def test_gate_d_quality_suite_still_requires_ur22_signal():
    """Real audio suites must still fail Gate D when UR22 sees no signal."""
    from audio_ears.core.gates import evaluate_gate_d

    gate = evaluate_gate_d(
        {"ur22_noise_floor_db": -90.0},
        [{"name": "q1", "ur22_rms": -300.0}],
        [{"name": "q1", "gate": "quality", "passed": True}],
    )
    assert gate.passed is False, f"Expected FAIL, got {gate}"
    assert gate.blocker != "", "Expected a blocker for missing UR22 signal"
    print("  PASS: Gate D quality suite without UR22 signal → FAIL")


def test_gate_d_mixed_suite_ignores_informational_ur22_segments():
    """Mixed suites must not let informational UR22 silence poison the analog gate."""
    from audio_ears.core.gates import evaluate_gate_d

    gate = evaluate_gate_d(
        {"ur22_noise_floor_db": -90.0},
        [
            {"name": "ui_q1", "ur22_rms": -20.0},
            {"name": "ui_q2", "ur22_rms": -18.0},
            {"name": "ui_d1", "ur22_rms": -300.0},
        ],
        [
            {"name": "q1", "gate": "quality", "passed": True},
            {"name": "q2", "gate": "quality", "passed": True},
            {"name": "d1", "gate": "digital", "passed": True, "informational": True},
        ],
    )
    assert gate.passed is True, f"Expected PASS, got {gate}"
    assert gate.blocker == "", f"Unexpected blocker: {gate.blocker}"
    print("  PASS: Gate D mixed suite ignores informational UR22 segments")


if __name__ == "__main__":
    tests = [
        test_snapshot_zipper_scores,
        test_snapshot_gain_match_scores,
        test_snapshot_gate_c_aggregation,
        test_gate_c_quality_only_suite_passes_without_hard_tests,
        test_gate_c_informational_only_suite_is_non_blocking,
        test_gate_d_digital_only_suite_is_non_blocking,
        test_gate_d_quality_suite_still_requires_ur22_signal,
        test_gate_d_mixed_suite_ignores_informational_ur22_segments,
    ]

    print(f"Running {len(tests)} snapshot tests...\n")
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
        print("ALL SNAPSHOT TESTS PASSED")
    else:
        print("SNAPSHOT TESTS FAILED!")
        sys.exit(1)


def test_gate_c_asks_every_quality_test_for_the_target():
    """Every quality test reaches 9 by itself: an average let one at 3 through among twenty at 9."""
    from audio_ears.core.gates import evaluate_gate_c

    hard = [{"name": "h1", "gate": "hard", "passed": True, "objective_score": 10}]
    nines = [{"name": f"q{i}", "gate": "quality", "passed": True, "objective_score": 9} for i in range(20)]
    gate = evaluate_gate_c(hard + nines)
    assert gate.passed is True, gate

    one_low = nines + [{"name": "low", "gate": "quality", "passed": False, "objective_score": 3}]  # average 8.71
    gate = evaluate_gate_c(hard + one_low)
    assert gate.passed is False and "low (3)" in gate.blocker, gate

    # A functional pass (8) is not the target, with or without a hard test in the run.
    eight = [{"name": "q8", "gate": "quality", "passed": True, "objective_score": 8}]
    assert evaluate_gate_c(hard + eight).passed is False
    gate = evaluate_gate_c(eight)
    assert gate.passed is False and "q8 (8)" in gate.blocker, gate

    # A quality test without a score has not been measured.
    unscored = [{"name": "blind", "gate": "quality", "passed": True, "objective_score": None}]
    gate = evaluate_gate_c(unscored)
    assert gate.passed is False and "blind (no score)" in gate.blocker, gate


def test_gate_c_reads_a_missing_recording_of_the_oscillators():
    """#538 A2: no recording or NaN is a hard failure that Gate C reads."""
    from audio_ears.core.gates import evaluate_gate_c

    from audio_ears.suites.oscillators import failure_result

    results = [
        failure_result("osc_saw_c4", "O1-Saw", "no recording found"),
        {"name": "osc_sine_c4", "gate": "quality", "passed": True, "objective_score": 10},
    ]
    gate = evaluate_gate_c(results)
    assert gate.passed is False and "osc_saw_c4" in gate.blocker, gate

