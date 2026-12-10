"""The overview of every test below its target (what to work on next)."""
import json

from audio_ears.core.overview import below_target, overview, render


def _summary():
    return {
        "suite": "demo", "timestamp": "2026-11-25T21:07:00", "release_allowed": False,
        "tests": [
            {"name": "good", "passed": True, "objective_score": 10, "internal_score": 10, "ui_score": 9, "ur22_score": 9},
            {"name": "ui_low", "passed": True, "objective_score": 10, "internal_score": 10, "ui_score": 8,
             "ui_detail": "attack off by 5.0 % of the peak"},
            {"name": "bare", "passed": True, "objective_score": 8},
            {"name": "blind", "passed": True, "objective_score": None},
            {"name": "failed_at_nine", "passed": False, "objective_score": 9, "internal_score": 9},
        ],
        "results": [
            {"name": "bare", "detail": "centroid=306Hz", "missing_metrics": ["click_count"]},
        ],
    }


def test_a_test_is_listed_for_its_worst_path_with_what_that_path_measured():
    rows = {r["name"]: r for r in below_target(_summary())}
    assert "good" not in rows
    assert rows["ui_low"]["path"] == "ui" and rows["ui_low"]["worst"] == 8
    assert rows["ui_low"]["detail"] == "attack off by 5.0 % of the peak"
    # A test that names no path is judged by its objective score, with the detail of its result.
    assert rows["bare"]["path"] == "objective" and rows["bare"]["detail"] == "centroid=306Hz"
    assert rows["bare"]["missing_metrics"] == ["click_count"]


def test_a_test_without_a_score_and_one_that_did_not_pass_are_listed():
    rows = {r["name"]: r for r in below_target(_summary())}
    assert rows["blind"]["worst"] is None and rows["blind"]["detail"] == "no score"
    assert rows["failed_at_nine"]["worst"] == 9


def test_the_overview_is_worst_first_over_all_files(tmp_path):
    first = tmp_path / "demo.json"
    first.write_text(json.dumps(_summary()))
    other = {"suite": "other", "tests": [{"name": "three", "passed": False, "objective_score": 3}], "results": []}
    second = tmp_path / "other.json"
    second.write_text(json.dumps(other))

    suites, rows = overview([first, second])
    assert [(s["suite"], s["tests"], s["below"]) for s in suites] == [("demo", 5, 4), ("other", 1, 1)]
    assert [r["name"] for r in rows] == ["blind", "three", "bare", "ui_low", "failed_at_nine"]
    text = render(suites, rows)
    assert "6 tests, 5 below 9 on some path" in text
    assert "not measured: click_count" in text


def test_what_is_not_built_is_listed_apart_and_not_counted_as_below():
    summary = {"suite": "osc", "tests": [{"name": "O24-MPECombo", "passed": False, "objective_score": 0.0, "informational": True},
                                         {"name": "fine", "passed": True, "objective_score": 9.6}],
               "results": [{"name": "O24-MPECombo", "not_run": "MPE per voice is not in the engine (#541)"}]}
    import json as _json
    import tempfile
    with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as file:
        _json.dump(summary, file)
    suites, rows = overview([file.name])
    assert suites[0]["below"] == 0 and [r["name"] for r in rows] == ["O24-MPECombo"]
    text = render(suites, rows)
    assert "2 tests, 0 below 9" in text
    assert "not run, the engine does not do it yet (1):" in text and "(#541)" in text
