"""WorldSynth QA System v3 — Test Interpreter.

Evaluates pass_if/score_if expressions from tests_catalog.yaml
against computed metrics. Follows Plan A.5.

Score Branch Priority: perfect_pass > strong_pass > pass > soft_fail >
                       hard_fail > total_fail > informational
"""
from __future__ import annotations

from typing import Any

from .catalog import (
    BooleanBlock, ConditionExpr, Operator, TestDefinition, TestStatus,
    HealthResult, RuntimeTestResult,
)

# Score values per branch (from scoring_conventions)
SCORE_MAP = {
    "perfect_pass": 10,
    "strong_pass": 9,
    "pass_": 8,       # Python alias for 'pass'
    "pass": 8,        # YAML key
    # scoring_conventions of the catalog: below target, iteration required.
    # The branch was in no list here, and a test that named it (3-SelfOsc)
    # fell through to its failure branches.
    "acceptable": 7,
    "soft_fail": 5,
    "hard_fail": 3,
    "total_fail": 0,
    "informational": 7,
}

# Priority order (first match wins)
SCORE_PRIORITY = [
    "perfect_pass", "strong_pass", "pass", "pass_", "acceptable",
    "soft_fail", "hard_fail", "total_fail", "informational",
]


def eval_condition(cond: ConditionExpr, metrics: dict[str, Any]) -> bool:
    """Evaluate a single condition expression against metrics."""
    metric_val = metrics.get(cond.metric)
    if metric_val is None:
        return False

    # Resolve comparison value
    if cond.op in (Operator.BETWEEN_INCLUSIVE, Operator.BETWEEN_EXCLUSIVE):
        lo, hi = cond.min, cond.max
        if lo is None or hi is None:
            return False
        if cond.op == Operator.BETWEEN_INCLUSIVE:
            return lo <= metric_val <= hi
        else:
            return lo < metric_val < hi

    if cond.value_from_metric is not None:
        compare_val = metrics.get(cond.value_from_metric)
        if compare_val is None:
            return False
    else:
        compare_val = cond.value

    if compare_val is None:
        return False

    if cond.op == Operator.EQ:
        return metric_val == compare_val
    elif cond.op == Operator.NE:
        return metric_val != compare_val
    elif cond.op == Operator.GT:
        return metric_val > compare_val
    elif cond.op == Operator.GTE:
        return metric_val >= compare_val
    elif cond.op == Operator.LT:
        return metric_val < compare_val
    elif cond.op == Operator.LTE:
        return metric_val <= compare_val

    return False


def eval_block(block: BooleanBlock | dict, metrics: dict[str, Any]) -> bool:
    """Evaluate a BooleanBlock (all=AND, any=OR) against metrics."""
    if isinstance(block, dict):
        # Parse from raw dict
        if "all" in block:
            conditions = [ConditionExpr(**c) if isinstance(c, dict) else c
                         for c in block["all"]]
            return all(eval_condition(c, metrics) for c in conditions)
        elif "any" in block:
            conditions = [ConditionExpr(**c) if isinstance(c, dict) else c
                         for c in block["any"]]
            return any(eval_condition(c, metrics) for c in conditions)
        return False

    if block.all is not None:
        return all(eval_condition(c, metrics) for c in block.all)
    if block.any is not None:
        return any(eval_condition(c, metrics) for c in block.any)
    return False


def _block_metrics(block: BooleanBlock | dict | None) -> set[str]:
    if block is None:
        return set()
    if isinstance(block, dict):
        conditions = (block.get("all") or []) + (block.get("any") or [])
    else:
        conditions = (block.all or []) + (block.any or [])
    named: set[str] = set()
    for cond in conditions:
        get = cond.get if isinstance(cond, dict) else lambda key, _c=cond: getattr(_c, key, None)
        for key in ("metric", "value_from_metric"):
            if get(key):
                named.add(get(key))
    return named


def metrics_named(test_def: TestDefinition) -> set[str]:
    """Every metric the conditions of a test read (pass_if and all of score_if).

    A condition on a metric that was not measured is simply not met: the
    test then scores as failed without saying why. Who evaluates a test
    compares this with what was measured and names what is missing.
    """
    named = _block_metrics(test_def.pass_if)
    for branch in (test_def.score_if or {}).values():
        named |= _block_metrics(branch)
    return named


def resolve_score_branch(
    score_if: dict[str, Any], metrics: dict[str, Any], passed: bool
) -> float:
    """Resolve score from score_if branches. First matching branch wins."""
    for branch_name in SCORE_PRIORITY:
        branch_data = score_if.get(branch_name)
        if branch_data is None:
            continue
        if eval_block(branch_data, metrics):
            return SCORE_MAP.get(branch_name, 5)

    # Fallback: use pass/fail status
    return 8.0 if passed else 3.0


def evaluate_test(
    test_def: TestDefinition,
    metrics: dict[str, Any],
    health: HealthResult | None = None,
    applicability: bool = True,
    not_run_reason: str | None = None,
) -> RuntimeTestResult:
    """Evaluate a test definition against computed metrics.

    Flow:
    1. If not applicable → NOT_RUN
    2. If not_run_reason → NOT_RUN
    3. If health failed → FAIL (health override)
    4. Evaluate pass_if → passed bool
    5. Resolve score from score_if branches
    6. Return PASS or FAIL with score
    """
    # NOT_RUN conditions (no score!)
    if not applicability:
        return RuntimeTestResult(
            id=test_def.id,
            status=TestStatus.NOT_RUN,
            health=health,
        )

    if not_run_reason:
        return RuntimeTestResult(
            id=test_def.id,
            status=TestStatus.NOT_RUN,
            health=health,
        )

    # Informational tests
    if test_def.class_.value == "informational":
        score = resolve_score_branch(test_def.score_if, metrics, True)
        return RuntimeTestResult(
            id=test_def.id,
            status=TestStatus.INFO,
            score=score,
            health=health,
            metrics=metrics,
        )

    # Health check gate
    if health and not health.ok:
        score = min(3.0, resolve_score_branch(test_def.score_if, metrics, False))
        return RuntimeTestResult(
            id=test_def.id,
            status=TestStatus.FAIL,
            score=score,
            health=health,
            metrics=metrics,
        )

    # Evaluate pass_if
    passed = eval_block(test_def.pass_if, metrics)

    # Resolve score
    score = resolve_score_branch(test_def.score_if, metrics, passed)

    return RuntimeTestResult(
        id=test_def.id,
        status=TestStatus.PASS if passed else TestStatus.FAIL,
        score=score,
        health=health,
        metrics=metrics,
    )
