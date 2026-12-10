"""WorldSynth QA System v3 — Gate Aggregator.

Replaces audio_ears/core/gates.py gate evaluation logic.
Based on catalog-defined gate_aggregation rules.

Invariants (Plan A.6):
  - passed + failed + not_run + info == total
  - No test as blocker if status != FAIL
  - No 0/0 when tests of the same gate class were executed
  - do_not_emit_false_blockers_for_passed_tests = true
"""
from __future__ import annotations

from typing import Any

from .catalog import (
    GateAggregation, RuntimeGateResult, RuntimeTestResult,
    TestStatus, TestClass,
)


def aggregate_gate(
    gate_def: GateAggregation,
    test_results: list[RuntimeTestResult],
    reporting_rules: dict | None = None,
) -> RuntimeGateResult:
    """Aggregate test results for a single gate.

    Args:
        gate_def: Gate aggregation rules from catalog
        test_results: All test results relevant to this gate
        reporting_rules: Optional reporting rules from catalog

    Returns:
        RuntimeGateResult with status, counts, blockers
    """
    rules = reporting_rules or {}
    no_false_blockers = rules.get("do_not_emit_false_blockers_for_passed_tests", True)
    no_info_in_gate = rules.get("do_not_count_informational_as_gate_pass_fail", True)

    # Categorize results
    results_by_id = {r.id: r for r in test_results}

    # Count by status
    pass_count = sum(1 for r in test_results if r.status == TestStatus.PASS)
    fail_count = sum(1 for r in test_results if r.status == TestStatus.FAIL)
    not_run_count = sum(1 for r in test_results if r.status == TestStatus.NOT_RUN)
    info_count = sum(1 for r in test_results if r.status == TestStatus.INFO)

    # Executed = not NOT_RUN and (not INFO if rule says so)
    if no_info_in_gate:
        executed = [r for r in test_results
                    if r.status not in (TestStatus.NOT_RUN, TestStatus.INFO)]
    else:
        executed = [r for r in test_results if r.status != TestStatus.NOT_RUN]

    if not executed:
        return RuntimeGateResult(
            status=TestStatus.NOT_RUN,
            executed_count=0,
            pass_count=pass_count,
            fail_count=fail_count,
            not_run_count=not_run_count,
            info_count=info_count,
        )

    blockers = []

    # 1. Hard gate: any hard test FAIL = gate FAIL
    if gate_def.fail_if_any_hard_fail:
        for tid in gate_def.hard_tests:
            r = results_by_id.get(tid)
            if r and r.status == TestStatus.FAIL:
                blockers.append(f"Hard FAIL: {tid}")

    # 2. Named blockers: only if test actually FAILED
    for named in gate_def.fail_on_named_blockers:
        for r in test_results:
            # Find test with this named_blocker
            if r.status == TestStatus.FAIL:
                # Check if this result's test has this named_blocker
                # We need to check the id or named_blocker field
                if r.id in _find_tests_with_named_blocker(named, gate_def):
                    if no_false_blockers:
                        # CRITICAL: only block if actually FAILED (P2-Bug fix!)
                        blockers.append(f"Named blocker: {named} ({r.id})")
                    else:
                        blockers.append(f"Named blocker: {named} ({r.id})")

    # 3. Quality average
    quality_results = [results_by_id[tid] for tid in gate_def.quality_tests
                       if tid in results_by_id
                       and results_by_id[tid].status in (TestStatus.PASS, TestStatus.FAIL)]

    if quality_results:
        # Weighted average (weight from TestDefinition, default 1.0)
        total_weight = sum(1.0 for _ in quality_results)  # TODO: use actual weight
        if total_weight > 0:
            avg_score = sum(r.score or 0 for r in quality_results) / len(quality_results)
        else:
            avg_score = 0.0

        if avg_score < gate_def.min_quality_average_score:
            blockers.append(
                f"Quality avg {avg_score:.1f} < {gate_def.min_quality_average_score}"
            )
    else:
        avg_score = None

    # Determine final status
    if blockers:
        status = TestStatus.FAIL
    else:
        status = TestStatus.PASS

    return RuntimeGateResult(
        status=status,
        avg_score=avg_score,
        executed_count=len(executed),
        pass_count=pass_count,
        fail_count=fail_count,
        not_run_count=not_run_count,
        info_count=info_count,
        blockers=blockers,
    )


def _find_tests_with_named_blocker(
    named: str, gate_def: GateAggregation
) -> set[str]:
    """Find test IDs that have a specific named_blocker.

    Note: This is a simplified lookup. In the full implementation,
    this would cross-reference with TestDefinition.named_blocker field.
    For now, we match by convention: named blocker 'P1' matches test ID
    starting with 'P1-'.
    """
    matches = set()
    all_test_ids = (gate_def.hard_tests + gate_def.quality_tests
                    + gate_def.informational_tests)
    for tid in all_test_ids:
        # Convention: named_blocker 'P1' matches 'P1-Smoothness'
        if tid.startswith(f"{named}-"):
            matches.add(tid)
    return matches


def aggregate_gate_subdomains(
    gate_def: GateAggregation,
    test_results: list[RuntimeTestResult],
) -> dict[str, RuntimeGateResult]:
    """Aggregate Gate E subdomains separately.

    Returns dict of subdomain_name → RuntimeGateResult.
    """
    if not gate_def.subdomains or not gate_def.aggregate_per_subdomain:
        return {}

    results_by_id = {r.id: r for r in test_results}
    subdomain_results = {}

    for sd_name, sd_def in gate_def.subdomains.items():
        sd_tests = [results_by_id[tid] for tid in sd_def.tests
                    if tid in results_by_id]
        if not sd_tests:
            subdomain_results[sd_name] = RuntimeGateResult(
                status=TestStatus.NOT_RUN,
            )
            continue

        executed = [r for r in sd_tests
                    if r.status not in (TestStatus.NOT_RUN, TestStatus.INFO)]
        if not executed:
            subdomain_results[sd_name] = RuntimeGateResult(
                status=TestStatus.NOT_RUN,
            )
            continue

        pass_count = sum(1 for r in sd_tests if r.status == TestStatus.PASS)
        fail_count = sum(1 for r in sd_tests if r.status == TestStatus.FAIL)
        scores = [r.score for r in executed if r.score is not None]
        avg = sum(scores) / len(scores) if scores else None

        subdomain_results[sd_name] = RuntimeGateResult(
            status=TestStatus.PASS if fail_count == 0 else TestStatus.FAIL,
            avg_score=avg,
            executed_count=len(executed),
            pass_count=pass_count,
            fail_count=fail_count,
        )

    return subdomain_results


def validate_gate_invariants(
    gate_result: RuntimeGateResult,
    test_results: list[RuntimeTestResult],
) -> list[str]:
    """Post-aggregation invariant checks.

    Returns list of violations (empty = all OK).
    """
    errors = []

    total = len(test_results)
    counted = (gate_result.pass_count + gate_result.fail_count
               + gate_result.not_run_count + gate_result.info_count)

    # Invariant: passed + failed + not_run + info == total
    if counted != total:
        errors.append(
            f"Status sum mismatch: {counted} != {total} "
            f"(P={gate_result.pass_count} F={gate_result.fail_count} "
            f"NR={gate_result.not_run_count} I={gate_result.info_count})"
        )

    # Invariant: no 0/0 when tests were executed
    if gate_result.executed_count > 0:
        if gate_result.pass_count == 0 and gate_result.fail_count == 0:
            errors.append(
                f"0/0 bug: {gate_result.executed_count} tests executed "
                f"but 0 pass and 0 fail"
            )

    # Invariant: blockers must reference actually FAILED tests
    for blocker in gate_result.blockers:
        # Extract test ID from blocker message
        for r in test_results:
            if r.id in blocker and r.status == TestStatus.PASS:
                errors.append(
                    f"False blocker: '{blocker}' references test '{r.id}' "
                    f"which has status PASS"
                )

    return errors
