"""A reading: what was measured, against what it should be, and the score that follows."""
import math

import pytest

from audio_ears.core.reading import NotMeasured, at_least, at_most, judge, near, not_built


def test_a_value_near_its_target_scores_by_its_distance():
    def pitch(cents):
        return near("pitch", 440 * 2 ** (cents / 1200), 440.0, nine=0.0254, ten=0.0051, unit="Hz")  # 0.1 and 0.02 ct
    assert pitch(0).score == 10.0
    assert pitch(0.02).score == pytest.approx(10.0, abs=0.01)
    assert 9.0 < pitch(0.05).score < 10.0
    assert pitch(0.1).score == pytest.approx(9.0, abs=0.01)
    assert pitch(0.2).score == pytest.approx(7.0, abs=0.02)      # twice the limit: two points
    assert pitch(0.4).score == pytest.approx(5.0, abs=0.02)
    assert pitch(50).score == 0.0
    assert pitch(-0.2).score == pytest.approx(pitch(0.2).score, abs=0.01)


def test_a_limit_scores_a_point_a_step():
    def alias(db):
        return at_least("alias distance", db, nine=90, ten=100, unit="dB")
    assert [alias(db).score for db in (120, 100, 95, 90, 80, 76.4, 40, -5)] == [10, 10, 9.5, 9, 8, pytest.approx(7.64), 4, 0]

    def floor(db):
        return at_most("idle noise", db, nine=-110, ten=-120, unit="dBFS")
    assert [floor(db).score for db in (-300, -120, -110, -100, -65)] == [10, 10, 9, 8, 4.5]


def test_a_reading_that_is_no_number_scores_nothing():
    assert near("x", math.nan, 1.0, nine=0.1, ten=0.01, unit="").score == 0.0
    assert at_most("x", math.inf, nine=1, ten=0, unit="").score == 0.0


def test_limits_the_wrong_way_round_are_refused():
    with pytest.raises(ValueError):
        near("x", 1, 1, nine=0.1, ten=0.2, unit="")
    with pytest.raises(ValueError):
        at_least("x", 1, nine=100, ten=90, unit="dB")
    with pytest.raises(ValueError):
        at_most("x", 1, nine=-120, ten=-110, unit="dB")


def test_a_test_is_as_good_as_its_worst_reading_and_says_which_and_where():
    readings = [
        near("left repeat", 18000.0, 18000.0, nine=0.5, ten=0.1, unit="samples"),
        at_most("tape: change from repeat to repeat", 1.6, nine=-7.46, ten=-7.86, unit="dB",
                where="src/dsp/effects/delay.zig", hint="the saturation raises small signals"),
    ]
    result = judge("4-CharactersDecay", "quality", readings)
    assert result["objective_score"] == 0.0 and result["passed"] is False
    assert result["detail"].startswith("tape: change from repeat to repeat 1.6 dB")
    assert "9.06 dB over" in result["detail"]
    assert result["detail"].endswith("look in src/dsp/effects/delay.zig: the saturation raises small signals")
    assert result["where"] == "src/dsp/effects/delay.zig"
    assert [r["what"] for r in result["readings"]] == ["tape: change from repeat to repeat", "left repeat"]
    assert result["readings"][1]["off_by"] == 0.0


def test_a_test_at_its_target_names_the_reading_nearest_to_its_limit():
    result = judge("t", "hard", [near("a", 1.0, 1.0, nine=0.1, ten=0.01, unit="V"),
                                 near("b", 1.05, 1.0, nine=0.1, ten=0.01, unit="V")])
    assert result["passed"] is True and 9.0 < result["objective_score"] < 10.0
    assert result["detail"].startswith("2 readings, the nearest to its limit: b 1.05 V, target 1 V")
    assert result["where"] == ""


def test_a_question_without_an_answer_is_named_with_its_reason_in_a_ten_too_and_alone_is_no_result():
    gone = NotMeasured("A4 in the chord", "no partial of its own")
    for value, passed in ((1.0, True), (2.0, False)):
        result = judge("t", "hard", [near("a", value, 1.0, nine=0.1, ten=0.01, unit="V"), gone])
        assert result["passed"] is passed and result["not_measured"] == ["A4 in the chord"]
        assert result["detail"].endswith("NOT MEASURED: A4 in the chord (no partial of its own)")
        assert [r["what"] for r in result["readings"]] == ["a"]
    with pytest.raises(ValueError):
        judge("t", "hard", [gone])


def test_an_unhealthy_recording_caps_the_score():
    result = judge("t", "quality", [near("a", 1.0, 1.0, nine=0.1, ten=0.01, unit="V")],
                   health_issues=["take: clipped, peak 1.000"])
    assert result["objective_score"] == 3.0 and result["passed"] is False
    assert result["detail"].startswith("RECORDING UNHEALTHY (take: clipped")


def test_a_test_without_a_reading_is_refused():
    with pytest.raises(ValueError, match="measured nothing"):
        judge("t", "quality", [])


def test_what_is_not_built_is_shown_and_decides_nothing():
    from audio_ears.core.gates import evaluate_gate_c

    result = not_built("O24-MPECombo", "quality", "MPE per voice is not in the engine", 541)
    assert result["informational"] is True and result["not_run"] == "MPE per voice is not in the engine (#541)"
    gate = evaluate_gate_c([result, {"name": "q", "gate": "quality", "passed": True, "objective_score": 9.2}])
    assert gate.passed is True
