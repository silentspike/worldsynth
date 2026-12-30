"""A baseline is written only by a run that was asked to: no suite passes against its own last recording."""
import json
import threading
from types import SimpleNamespace

import numpy as np
import pytest

from audio_ears.core import baselines, capture
from audio_ears.core.gates import evaluate_gate_e
from audio_ears.core.overview import overview, render
from audio_ears.core.path_scoring import merge_path_results, ui_path_summary
from audio_ears.core.report_html_v2 import _result_matrix_row, _test_row
from audio_ears.core.report_json import save_json_report
from audio_ears.suites import filters, golden_runner, regression

SR = 48000
ENGINE = {"commit": "0123456789ab", "build": "ReleaseFast"}


def _tone(seconds: float, level: float = 0.2) -> np.ndarray:
    """The first partials of a saw at 110 Hz: a sound with a centroid and a shape."""
    t = np.arange(int(SR * seconds)) / SR
    return (level * sum(np.sin(2 * np.pi * 110 * k * t) / k for k in range(1, 30))).astype(np.float32)


class _Adapter:
    """What the suites ask of the engine; nothing sounds here."""
    fixture = {"sample_rate": SR}
    internal_mode = True
    ws_send = None

    def __getattr__(self, name):
        return lambda *args, **kwargs: None


@pytest.fixture
def suites(tmp_path, monkeypatch):
    """The three suites in an empty directory, each recording the same tone every time."""
    monkeypatch.chdir(tmp_path)
    still = SimpleNamespace(sleep=lambda s: None, time=lambda: 0.0)
    for module in (filters, golden_runner, regression):
        monkeypatch.setattr(module, "time", still)
    level = SimpleNamespace(value=0.2, struck=0)
    level.spoil = lambda x: x

    def sound():
        return level.spoil(_tone(4.0, level.value))
    for module in (capture, filters):
        monkeypatch.setattr(module, "load_capture", lambda path: (sound(), sound(), SR))
    monkeypatch.setattr(regression, "record_and_load", lambda send, name, dur: (sound(), SR))
    (tmp_path / "wav").mkdir()
    monkeypatch.setattr(golden_runner, "WAV_DIR", tmp_path / "wav")

    def played(adapter, pattern, name, warmup=300):
        (tmp_path / "wav" / f"{name}.f32raw").write_bytes(b"x")
    monkeypatch.setattr(golden_runner, "_play_midi_pattern", played)
    # What the engine writes beside a recording: the first note, struck with the take.
    monkeypatch.setattr(filters.take_events, "fetch", lambda run_id, folder, name: {
        "sample_rate": SR, "dropped": 0, "events": [{"kind": "note_on", "note": 60, "frame": level.struck}]})
    for name in ("hard_reset", "apply_patch", "apply_variant"):
        monkeypatch.setattr(golden_runner, name, lambda *args: None)
    monkeypatch.setattr(golden_runner, "load_pack", lambda: {
        "patches": [{"id": "one"}], "midi_patterns": {}, "render_variants": {"dry": {}, "slow_mod": {}}})
    yield SimpleNamespace(level=level, run={
        "taste": lambda: filters.run_taste_gate(_Adapter(), {}),
        "golden": lambda: golden_runner.run_golden_patches(_Adapter(), {}),
        "regression": lambda: regression.run_regression_suite(_Adapter(), {}),
    })
    baselines.record_with(None)
    assert threading.active_count() < 10


def _stored(tmp_path) -> list:
    return sorted(p.name for p in (tmp_path / "quality_results").rglob("*.json"))


TESTS = {"taste": 3, "golden": 2, "regression": 8}


@pytest.mark.parametrize("suite", TESTS)
def test_two_runs_without_a_baseline_are_both_not_checked(suites, tmp_path, suite, capsys):
    for _ in range(2):
        results = suites.run[suite]()
        assert len(results) == TESTS[suite]
        assert [r["not_checked"] for r in results] == ["no baseline"] * TESTS[suite]
        assert not any(r["passed"] for r in results)
        assert all("not checked: no baseline" in r["detail"] for r in results)
        assert f"0/0 passed, {TESTS[suite]} not checked" in capsys.readouterr().out
        assert _stored(tmp_path) == []


@pytest.mark.parametrize("suite", TESTS)
def test_a_run_asked_to_keeps_them_with_the_engine_and_the_day(suites, tmp_path, suite, monkeypatch):
    monkeypatch.setattr(baselines, "REGISTRY", tmp_path / "registry.yaml")
    baselines.REGISTRY.write_text('version: "1.0"\nbaselines: []\n')
    baselines.record_with(ENGINE)
    results = suites.run[suite]()
    assert not any(r["passed"] for r in results) and all("new baseline" in r["not_checked"] for r in results)
    files = list((tmp_path / "quality_results").rglob("*.json"))
    assert len(files) == TESTS[suite]
    for file in files:
        kept = json.loads(file.read_text())
        assert kept["engine_commit"] == ENGINE["commit"] and len(kept["recorded"]) == 10 and "bands_db" in kept
    # Until they are approved nothing is compared with them.
    baselines.record_with(None)
    assert all("not in the registry" in r["not_checked"] for r in suites.run[suite]())
    baselines.approve(files, "a test")
    # The runs after it compare, write nothing, and hear a level that moved by 3 dB.
    before = {f: f.read_bytes() for f in files}
    same = suites.run[suite]()
    assert all(r["passed"] and r["not_checked"] is None for r in same)
    assert all("0123456789ab" in r["detail"] for r in same)
    suites.level.value *= 10 ** (-3 / 20)
    assert not any(r["passed"] or r["not_checked"] for r in suites.run[suite]())
    assert {f: f.read_bytes() for f in files} == before


def _gap(x):
    x[2 * SR:2 * SR + 2400] = 0.0
    return x


def _nan(x):
    x[2 * SR] = np.nan
    return x


@pytest.mark.parametrize("spoil", [_gap, _nan])
def test_a_sick_recording_becomes_no_baseline(suites, tmp_path, spoil):
    baselines.record_with(ENGINE)
    suites.level.spoil = spoil
    results = suites.run["regression"]()
    assert len(results) == 8 and not any(r["passed"] or r["not_checked"] for r in results)
    assert _stored(tmp_path) == []


@pytest.mark.parametrize("bad", [{"rms": float("nan")}, {"bands_db": [-20.0, float("inf")]}])
def test_what_is_no_number_is_neither_stored_nor_compared(tmp_path, bad):
    fingerprint = {"rms": -20.0, "centroid": 400.0, "flatness": 0.1, "bands_db": [-20.0, -30.0], **bad}
    for engine in (None, ENGINE):
        baselines.record_with(engine)
        try:
            verdict = filters.judge_against_baseline(fingerprint, tmp_path / "bass.json")
        finally:
            baselines.record_with(None)
        assert not verdict["passed"] and "not finite" in verdict["note"]
        assert list(tmp_path.iterdir()) == []


def test_nothing_is_stored_behind_the_option(tmp_path):
    with pytest.raises(RuntimeError, match="--new-baselines"):
        baselines.store(tmp_path / "bass.json", {"rms": -20.0})
    assert list(tmp_path.iterdir()) == []


def test_which_runs_may_record():
    assert baselines.refusal(["golden"], False, ENGINE) is None
    assert "compare with a baseline" in baselines.refusal(["filters"], False, ENGINE)
    assert "--path internal" in baselines.refusal(["golden"], True, ENGINE)
    assert "engine_info" in baselines.refusal(["golden"], False, None)
    assert "ReleaseFast" in baselines.refusal(["golden"], False, {**ENGINE, "build": "Debug"})
    for commit in (None, "unknown", "0123456789ab-dirty"):
        assert "commit" in baselines.refusal(["golden"], False, {**ENGINE, "commit": commit})


def test_gate_e_holds_and_names_them_apart():
    good = {"name": "P1", "gate": "premium", "objective_score": 10, "passed": True}
    open_one = {"name": "R-Pad", "gate": "regression", "objective_score": 0, "passed": False, "not_checked": "no baseline"}
    gate = evaluate_gate_e([good, open_one])
    assert not gate.passed and gate.blocker == "not checked: R-Pad"
    assert gate.summary == "1/1 premium tests, 1 not checked"
    low = {**open_one, "name": "R-Bass", "not_checked": None, "objective_score": 5}
    assert evaluate_gate_e([good, open_one, low]).blocker == "Premium below minimum: R-Bass; not checked: R-Pad"


def test_the_overview_lists_them_apart_from_what_is_below(tmp_path):
    file = tmp_path / "regression.json"
    file.write_text(json.dumps({"suite": "regression", "tests": [
        {"name": "R-Pad", "passed": False, "objective_score": 0, "not_checked": "no baseline"},
        {"name": "R-Bass", "passed": False, "objective_score": 5}], "results": []}))
    made, rows = overview([file])
    assert made[0]["below"] == 1
    text = render(made, rows)
    assert "not checked (1):" in text and "no baseline" in text


OPEN = {"name": "R-Pad", "gate": "regression", "passed": False, "objective_score": 0, "ui_score": 0,
        "not_checked": "no baseline", "detail": "not checked: no baseline"}
GOOD = {"name": "R-Bass", "gate": "regression", "passed": True, "objective_score": 10, "ui_score": 10, "ui_passed": True}


def test_the_reports_count_them_neither_as_passed_nor_as_failed(tmp_path):
    summary = json.loads(save_json_report(tmp_path, "regression", {}, {}, [dict(OPEN), dict(GOOD)], []).read_text())
    assert (summary["total_tests"], summary["passed"], summary["failed"], summary["not_checked"]) == (1, 1, 0, 1)
    assert summary["average_objective_score"] == 10
    assert [t["not_checked"] for t in summary["tests"]] == ["no baseline", None]
    for row in (_result_matrix_row(OPEN), _test_row(OPEN, "#fff")):
        assert "NOT CHECKED" in row and "FAIL" not in row


def test_the_pass_through_the_ui_does_not_call_them_failed():
    through = [{**OPEN, "ui_score": 0}, dict(GOOD)]
    line = ui_path_summary(merge_path_results([dict(OPEN), dict(GOOD)], through))
    assert (line["count"], line["passed"], line["failed"]) == (1, 1, [])
