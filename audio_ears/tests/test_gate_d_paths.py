"""Gate D asks for the UR22 judgement of every kind of test whose sound counts (#538, 2026-12-02).

taste (the taste gate, the golden patches) and regression were left out of it as 'digital-only', and
performance, whose tests no recording was mapped to, read 'UR22: 0/0'. rt_safety (gate B) and timing
stay without the analog path, as they have no sound. "digital" is no reason by itself.
"""
from audio_ears.core.gates import evaluate_gate_d

CAL = {"ur22_noise_floor_db": -96.0}


def results(gate: str, n: int = 3) -> list[dict]:
    return [{"name": f"t{i}", "gate": gate, "passed": True, "objective_score": 10} for i in range(n)]


def test_taste_and_regression_need_the_analog_path_and_say_how_many_lack_it():
    for gate in ("taste", "regression", "quality"):
        result = evaluate_gate_d(CAL, [], results(gate))
        assert result.passed is False, gate
        assert "skipped" not in result.summary and "of 3 test(s) needing it" in result.summary, result.summary


def test_rt_safety_and_timing_do_not():
    for gate in ("rt_safety", "timing"):
        result = evaluate_gate_d(CAL, [], results(gate))
        assert result.passed is True and "skipped" in result.summary, (gate, result.summary)
        assert sum("no sound to judge" in test["detail"] for test in result.tests) == 3, result.tests


def test_a_taste_test_with_its_ur22_copy_judged_passes():
    judged = [dict(r, ur22_verify_score=10.0, ur22_verify_min=10.0) for r in results("taste")]
    result = evaluate_gate_d(CAL, [], judged)
    assert result.passed is True and "UR22 scores: 3/3" in result.summary, result.summary


def test_the_three_suites_map_their_tests_to_their_recordings():
    from audio_ears.suites import filters, golden_runner, performance
    assert performance.get_result_recording_map() == {
        "8v-Stability": ["perf_8v"], "32v-Stability": ["perf_32v"], "64v-Stability": ["perf_64v"],
        "8v-ClickFree": ["perf_8v_sine"], "32v-ClickFree": ["perf_32v_sine"], "64v-ClickFree": ["perf_64v_sine"]}
    taste = filters.get_result_recording_map()
    assert taste and all(len(takes) == 2 and takes[0].endswith("_int") for takes in taste.values())
    golden_runner._RENDERS[:] = ["gp_silky_pad_dry"]
    assert golden_runner.get_result_recording_map() == {"gp_silky_pad_dry": ["gp_silky_pad_dry"]}
