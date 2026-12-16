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


def test_only_a_test_that_says_why_is_left_out_and_the_report_names_it():
    judged = _test("a", ur22_score=10)
    silent = _gate_d(judged, _test("load", gate="digital"))
    assert not silent.passed and "UR22 scores: 1/2" in silent.summary
    for nothing in ("", "  ", None):
        assert not _gate_d(judged, _test("load", gate="digital", not_over_the_loop=nothing)).passed
    said = _gate_d(judged, _test("load", gate="digital", not_over_the_loop="counts voices"), _test("late", gate="rt_safety"))
    assert said.passed and "UR22 scores: 1/1 | 2 not over the loop" in said.summary
    named = {test["name"]: test["detail"] for test in said.tests if test["name"].startswith("D-NotOverTheLoop-")}
    assert named["D-NotOverTheLoop-load"] == "counts voices" and "no sound to judge" in named["D-NotOverTheLoop-late"]


def test_no_kind_of_test_is_left_out_without_a_word():
    judged = _test("a", ur22_score=10)
    for kind in ("listening", "qualty", "", None):
        assert not _gate_d(judged, _test("b", gate=kind)).passed, kind
    nameless = _test("b")
    del nameless["name"]
    assert not _gate_d(judged, nameless).passed
    plugin = _gate_d(judged, _test("b", gate="plugin"))
    assert plugin.passed and "1 not over the loop" in plugin.summary


def test_the_harshness_of_the_drive_is_judged_on_the_copies(monkeypatch):
    import numpy as np

    import audio_ears.core.capture as capture
    from audio_ears.suites import distortion

    t = np.arange(72000) / 48000
    noise = np.random.default_rng(1)
    saw = 0.15 * sum(np.sin(2 * np.pi * k * 261.626 * t) / k for k in range(1, 70))
    # 13 narrow peaks between 2 and 6 kHz, fizz; 3 dB over the height from which one counts, so that
    # none of them counted on a copy read at the level of the loop.
    fizz = saw + 0.05 * sum(np.sin(2 * np.pi * hz * t) for hz in range(2100, 5900, 300))
    copies = {}
    monkeypatch.setattr(capture, "load_ur22_segment", lambda name, calibration=None: (copies[name], copies[name], 48000) if name in copies else None)

    def score(driven, prefix="", gain_db=-5.92):
        copies.clear()
        for name, x in (("dist_harshness_clean", saw), ("dist_harshness", driven)):
            copies[prefix + name] = x * 10 ** (-5.92 / 20) + 1e-5 * noise.standard_normal(len(x))
        result = _test("4-Harshness", ur22_recordings=[{"name": f"{prefix}dist_harshness"}])
        distortion.score_ur22_semantic([result], {"gain_offset_db": gain_db, "ur22_ref_db": -26.0, "ur22_noise_floor_db": -99.5})
        return result["ur22_score"], distortion.judge_harshness([(saw, 48000), (driven, 48000)])["objective_score"]

    assert score(saw) == (10.0, 10) and score(saw, "ui_") == (10.0, 10)
    # The copy says what the capture says, though it is 6 dB quieter.
    on_copy, inside = score(fizz)
    assert on_copy == inside < 9
    assert score(fizz, gain_db=0.0)[0] != inside
    assert distortion.GATES["4-Harshness"] == "quality" and "4-Harshness" in distortion.get_result_recording_map()
    copies.clear()
    missing, no_level = _test("4-Harshness"), _test("4-Harshness")
    distortion.score_ur22_semantic([missing], {"gain_offset_db": -5.92, "ur22_ref_db": -26.0})
    distortion.score_ur22_semantic([no_level], {"gain_offset_db": 0.0})
    assert missing["ur22_score"] == 0.0 and no_level["ur22_score"] == 0.0 and "not calibrated" in no_level["ur22_detail"]
