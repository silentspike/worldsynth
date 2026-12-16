"""Every test passes from the same score, and gate D asks every test that needs a verdict over the loop."""
import re
from pathlib import Path

from audio_ears.core.gates import evaluate_gate_d, hold_to_target
from audio_ears.core.reading import TARGET

SUITES = Path(__file__).parents[1] / "suites"
CALIBRATION = {"ur22_noise_floor_db": -90.0}


def test_no_suite_has_a_passing_score_of_its_own():
    # More than 50 places said 8, which the quality gate calls a fail: a report read "passed" and ended red.
    own = [f"{path.name}:{n}" for path in sorted(SUITES.glob("*.py")) for n, line in enumerate(path.read_text().splitlines(), 1)
           if re.search(r"(?<![\w.])(score|min\(scores\)) >= \d+(?![\d.])", line)]
    assert not own, f"use core.reading.TARGET ({TARGET:g}): {own}"


def _test(name, **more):
    return {"name": name, "suite": "s", "gate": "quality", "objective_score": 10, "passed": True, **more}


def test_what_a_suite_lets_pass_below_the_target_does_not_pass():
    results = [_test("two of three", objective_score=8), _test("hard", gate="hard", objective_score=8.9), _test("good", objective_score=9),
               _test("shown", objective_score=3, informational=True), _test("material", objective_score=None),
               _test("counters", gate="rt_safety", objective_score=0), _test("red", objective_score=3, passed=False)]
    assert hold_to_target(results) == ["two of three", "hard"]
    assert [r["name"] for r in results if r["passed"]] == ["good", "shown", "material", "counters"]


def _gate_d(*results):
    return evaluate_gate_d(CALIBRATION, [], list(results))


def test_a_test_without_a_verdict_over_the_loop_is_not_passed_over():
    good = _test("a", ur22_score=10)
    assert _gate_d(good, _test("b", ur22_score=9)).passed
    found = _gate_d(good, _test("b"))
    assert not found.passed and "UR22 scores: 1/2" in found.summary
    assert [t["judges"] for t in found.tests if t.get("judges") and not t["passed"]] == ["b"]


def test_a_verdict_on_the_group_is_none_on_its_tests():
    # advanced_engines: five groups had one, their 16 tests none, and the report read 5/5.
    groups = [_test(f"AE{n}", ur22_score=9) for n in range(1, 6)]
    found = _gate_d(*groups, *[_test(f"ae_{n}", group="AE1") for n in range(16)])
    assert not found.passed and "UR22 scores: 5/21" in found.summary


def test_what_needs_no_verdict_over_the_loop_is_not_asked_for_one():
    assert _gate_d(_test("a", ur22_score=10), _test("i", informational=True), _test("t", gate="timing"), _test("r", gate="rt_safety")).passed
