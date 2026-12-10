"""Gate B on a desktop instance is measured and not judged; on the appliance it is judged as before."""
from audio_ears.core.gates import GateID, GateResult, build_release_decision, evaluate_gate_b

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
