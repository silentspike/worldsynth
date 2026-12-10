"""The scoring core after the audit of 2026-11-25: what a score may not come from."""
from audio_ears.core.gates import GATE_E_KINDS, evaluate_gate_e, gate_e_results
from audio_ears.core.path_scoring import UI_PASS_SCORE, merge_path_results
from audio_ears.core.test_interpreter import _block_metrics


def test_the_ui_path_of_a_suite_that_plays_all_paths_is_its_ui_score():
    """K2: `objective_score` of such a suite's second call is the internal path once more."""
    base = [{"name": "t", "objective_score": 10}]
    ui_run = [{"name": "t", "objective_score": 10, "passed": True, "ui_score": 6, "ui_detail": "formant read 0 Hz"}]
    merged = merge_path_results(base, ui_run)[0]
    assert merged["internal_score"] == 10
    assert merged["ui_score"] == 6 and merged["ui_passed"] is False
    assert merged["ui_detail"] == "formant read 0 Hz"


def test_a_suite_that_says_it_has_no_ui_result_has_none():
    base = [{"name": "t", "objective_score": 10}]
    merged = merge_path_results(base, [{"name": "t", "objective_score": 10, "passed": True, "ui_score": None}])[0]
    assert merged["ui_score"] is None and merged["ui_passed"] is False


def test_the_ui_path_of_a_suite_that_plays_one_path_a_call_is_that_calls_score():
    base = [{"name": "t", "objective_score": 10}]
    merged = merge_path_results(base, [{"name": "t", "objective_score": 9, "passed": True, "detail": "via the UI"}])[0]
    assert merged["ui_score"] == 9 and merged["ui_passed"] is True and merged["ui_detail"] == "via the UI"


def test_the_ui_path_asks_for_the_target():
    assert UI_PASS_SCORE == 9.0


def test_the_metrics_a_block_reads_are_named():
    block = {"all": [{"metric": "click_count", "op": "eq", "value": 0},
                     {"metric": "level_db", "op": "lt", "value_from_metric": "limit_db"}]}
    assert _block_metrics(block) == {"click_count", "level_db", "limit_db"}
    assert _block_metrics({"any": [{"metric": "rms_db", "op": "gt", "value": -60}]}) == {"rms_db"}
    assert _block_metrics(None) == set()


def test_gate_e_reads_the_taste_tests():
    """H5: no gate read `taste`; a golden patch at 5 changed no decision."""
    assert "taste" in GATE_E_KINDS
    results = [{"name": "T-Reese Bass", "gate": "taste", "passed": False, "objective_score": 5},
               {"name": "q", "gate": "quality", "passed": True, "objective_score": 10}]
    chosen = gate_e_results(results)
    assert [r["name"] for r in chosen] == ["T-Reese Bass"]
    gate = evaluate_gate_e(chosen)
    assert gate.passed is False and "T-Reese Bass" in gate.blocker


def test_a_result_without_a_gate_is_a_quality_test():
    """H12: lfo_env's envelope tests, scene_morph, performance named no gate and no gate read them."""
    from audio_ears.core.gates import evaluate_gate_c, name_the_gate

    results = [{"name": "1-ADSR", "passed": True, "objective_score": 8},
               {"name": "S1", "gate": "rt_safety", "passed": True, "objective_score": 10}]
    assert name_the_gate(results) == ["1-ADSR"]
    assert results[0]["gate"] == "quality" and results[1]["gate"] == "rt_safety"
    gate = evaluate_gate_c([r for r in results if r["gate"] in ("hard", "quality", "digital")])
    assert gate.passed is False and "1-ADSR (8)" in gate.blocker


def test_the_branch_acceptable_scores_seven():
    from audio_ears.core.test_interpreter import SCORE_MAP, SCORE_PRIORITY

    assert SCORE_MAP["acceptable"] == 7
    assert SCORE_PRIORITY.index("pass_") < SCORE_PRIORITY.index("acceptable") < SCORE_PRIORITY.index("soft_fail")


def test_an_informational_test_blocks_no_gate():
    from audio_ears.core.gates import evaluate_gate_c

    results = [{"name": "q", "gate": "quality", "passed": True, "objective_score": 9.4},
               {"name": "22-NoiseFloor", "gate": "quality", "informational": True, "passed": False, "objective_score": 5}]
    gate = evaluate_gate_c(results)
    assert gate.passed is True and gate.blocker == "", gate
    assert [t["name"] for t in gate.tests] == ["q", "22-NoiseFloor"]
