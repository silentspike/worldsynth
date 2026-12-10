"""WorldSynth QA System v3 — Report Validator.

Post-report consistency checks (Plan A.12).
Run after every report generation to catch invariant violations.
"""
from __future__ import annotations

from .errors import (
    E_GATE_COUNT_MISMATCH, E_FALSE_BLOCKER,
    E_0_OF_0_WITH_EXECUTED_TESTS, E_STATUS_SUM_MISMATCH,
)


def validate_report(
    results: list[dict],
    gate_results: dict | None = None,
    tier: str = "dev",
) -> list[dict]:
    """Validate report consistency.

    Args:
        results: Test results list
        gate_results: Gate aggregation results (if available)
        tier: Run tier (dev/review/release)

    Returns:
        List of validation findings (empty = all OK).
        Each finding: {code, message, severity}
    """
    findings = []

    # 1. Status sum check: passed + failed + informational == total
    total = len(results)
    passed = sum(1 for r in results if r.get("passed") and not r.get("informational"))
    failed = sum(1 for r in results if not r.get("passed") and not r.get("informational"))
    info = sum(1 for r in results if r.get("informational"))
    counted = passed + failed + info

    if counted != total:
        findings.append({
            "code": E_STATUS_SUM_MISMATCH,
            "message": f"Status sum {counted} != total {total} (P={passed} F={failed} I={info})",
            "severity": "error",
        })

    # 2. No false blockers: test listed as blocker but actually passed
    for r in results:
        if r.get("blocker") and r.get("passed"):
            findings.append({
                "code": E_FALSE_BLOCKER,
                "message": f"Test '{r.get('name')}' is passed but marked as blocker",
                "severity": "error",
            })

    # 3. Check gate results if provided
    if gate_results:
        for gate_name, gate in gate_results.items():
            if isinstance(gate, dict):
                g_passed = gate.get("pass_count", 0)
                g_failed = gate.get("fail_count", 0)
                g_total = gate.get("total_count", 0)
                g_executed = g_passed + g_failed

                # No 0/0 when tests were executed
                if g_executed > 0 and g_passed == 0 and g_failed == 0:
                    findings.append({
                        "code": E_0_OF_0_WITH_EXECUTED_TESTS,
                        "message": f"Gate {gate_name}: 0/0 but {g_executed} tests executed",
                        "severity": "error",
                    })

                # Count mismatch
                if g_total > 0 and g_executed > g_total:
                    findings.append({
                        "code": E_GATE_COUNT_MISMATCH,
                        "message": f"Gate {gate_name}: executed={g_executed} > total={g_total}",
                        "severity": "error",
                    })

    # 4. Dev run should not claim release status
    for r in results:
        if tier == "dev" and r.get("release_status") == "NO-GO":
            findings.append({
                "code": "E_DEV_RELEASE_LABEL",
                "message": f"Dev run should not emit 'Release: NO-GO' label",
                "severity": "warning",
            })
            break

    # 5. Blocker IDs must reference existing, FAILED tests
    result_ids = {r.get("name"): r for r in results}
    for r in results:
        blocker_ref = r.get("blocker_ref")
        if blocker_ref and blocker_ref in result_ids:
            ref_test = result_ids[blocker_ref]
            if ref_test.get("passed"):
                findings.append({
                    "code": E_FALSE_BLOCKER,
                    "message": f"Blocker '{blocker_ref}' references passed test",
                    "severity": "error",
                })

    return findings


def validate_report_strict(results: list[dict], **kwargs) -> None:
    """Validate and raise on first error."""
    findings = validate_report(results, **kwargs)
    errors = [f for f in findings if f["severity"] == "error"]
    if errors:
        msg = "\n".join(f"  [{f['code']}] {f['message']}" for f in errors)
        raise ValueError(f"Report validation failed:\n{msg}")
