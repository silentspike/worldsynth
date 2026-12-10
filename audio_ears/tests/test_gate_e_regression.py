"""Gate E holds the regression next to the premium tests, as the catalog says (#538, A10)."""
from audio_ears.core.gates import evaluate_gate_e, gate_e_results


def test_a_changed_sound_blocks_gate_e():
    results = [
        {"name": "P1-Smoothness", "gate": "premium", "objective_score": 10, "passed": True},
        {"name": "R-Reese Bass", "gate": "regression", "objective_score": 5, "passed": False},
        {"name": "S1-HighVoice", "gate": "rt_safety", "objective_score": 10, "passed": True},
    ]
    chosen = gate_e_results(results)
    assert [r["name"] for r in chosen] == ["P1-Smoothness", "R-Reese Bass"]
    gate = evaluate_gate_e(chosen)
    assert not gate.passed and "R-Reese Bass" in gate.blocker


def test_a_regression_without_a_baseline_blocks_it_too():
    results = [{"name": "R-Acid Lead", "gate": "regression", "objective_score": 0, "passed": False}]
    assert not evaluate_gate_e(gate_e_results(results)).passed


def test_the_material_of_a_test_is_not_judged_by_gate_e():
    """A recording that is only material for a premium test has no score (#27)."""
    results = [
        {"name": "P6-TopoMorph", "gate": "premium", "passed": True, "objective_score": 10},
        {"name": "topo_SVF", "gate": "premium", "passed": True, "objective_score": None,
         "informational": True, "material_of": "P6-TopoMorph"},
    ]
    chosen = gate_e_results(results)
    assert [r["name"] for r in chosen] == ["P6-TopoMorph"]
    assert evaluate_gate_e(chosen).passed
