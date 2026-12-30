"""Gate B on a desktop instance is measured and not judged; on the appliance and over the UR22 loop it is judged."""
import pytest

from audio_ears.core import site
from audio_ears.core.gates import GateID, GateResult, build_release_decision, evaluate_gate_b
from audio_ears.core.overall import overall_line

PASSED_C = GateResult(gate=GateID.C, passed=True, tests=[{"name": "c", "passed": True, "objective_score": 10}])
FAILED_C = GateResult(gate=GateID.C, passed=False, tests=[{"name": "c", "passed": False, "objective_score": 3}], blocker="quality")


def test_an_overrun_on_the_desktop_is_reported_not_decided():
    gate = evaluate_gate_b(xrun_count=1, decides=False)
    assert gate.undecided and not gate.passed and gate.blocker == ""
    assert "not decided (desktop): 1 XRuns" == gate.summary
    decision = build_release_decision(gate_b=gate, gate_c=PASSED_C)
    assert decision.verdict == "TIMING UNCHECKED"
    assert decision.blockers == []
    assert not decision.release_allowed


def test_the_desktop_never_says_go():
    decision = build_release_decision(gate_b=evaluate_gate_b(xrun_count=0, decides=False), gate_c=PASSED_C)
    assert decision.verdict == "TIMING UNCHECKED"


def test_on_the_appliance_an_overrun_is_still_no_go():
    # The counter-proof: the same count where timing is decided.
    gate = evaluate_gate_b(xrun_count=1, decides=True)
    assert not gate.undecided and not gate.passed
    decision = build_release_decision(gate_b=gate, gate_c=PASSED_C)
    assert decision.verdict == "NO-GO"
    assert decision.blockers == ["Gate B: RT safety violation"]


def test_the_appliance_without_overruns_says_go():
    decision = build_release_decision(gate_b=evaluate_gate_b(xrun_count=0, decides=True), gate_c=PASSED_C)
    assert decision.verdict == "GO" and decision.release_allowed


def test_a_failed_quality_gate_on_the_desktop_stays_no_go():
    decision = build_release_decision(gate_b=evaluate_gate_b(xrun_count=0, decides=False), gate_c=FAILED_C)
    assert decision.verdict == "NO-GO"
    assert decision.blockers == ["Gate C: quality"]


@pytest.mark.parametrize("instance, recordings_are_here, over_the_loop, why_not", [
    ("ui", True, False, "instance ui runs beside others"),  # a desktop, whose recordings are local files as well
    ("", True, False, ""),                                  # the appliance
    ("ui", True, True, ""),                                 # over the loop it always decides,
    ("ui", False, True, ""),
    ("", False, True, ""),                                  # also from elsewhere
    ("", False, False, "desktop"),
])
def test_who_decides_by_timing(monkeypatch, instance, recordings_are_here, over_the_loop, why_not):
    monkeypatch.setenv("WORLDSYNTH_EARS_SITE", "local" if recordings_are_here else "remote")
    monkeypatch.setenv("WORLDSYNTH_INSTANCE", instance)
    assert site.timing_not_decided(over_the_loop) == why_not


def test_the_last_line_names_the_count_and_why_it_does_not_decide():
    results = [{"name": "a", "gate": "hard", "objective_score": 10, "passed": True}]
    gate = evaluate_gate_b(xrun_count=8, decides=False, why_not="instance ui runs beside others")
    line = overall_line(results, build_release_decision(gate_b=gate, gate_c=PASSED_C), None)
    assert "Gate B not decided (instance ui runs beside others): 8 XRuns" in line and "RED" not in line
    assert "instance ui runs beside others" in gate.tests[0]["detail"]
    # Where it decides, the same count is red.
    line = overall_line(results, build_release_decision(gate_b=evaluate_gate_b(xrun_count=8), gate_c=PASSED_C), None)
    assert "RED: Gate B" in line and "not decided" not in line
