"""The recordings made through the window are judged by the analysis of the engine's own, group by group."""
import ast
import inspect

import numpy as np
import pytest

from audio_ears.core import capture, window_takes
from audio_ears.core.path_scoring import ui_path_line, ui_path_summary
from audio_ears.suites import filters_v2, oscillators
from audio_ears.suites.osc_test_registry import AGGREGATES as OSC_GROUPS

SR = 48000
T = np.arange(int(1.5 * SR)) / SR
CLEAN = 0.2 * np.sin(2 * np.pi * 440.0 * T)
DRIVEN = 0.15 * np.tanh(6.0 * np.sin(2 * np.pi * 440.0 * T))


def write(folder, name, left, right=None, run=None):
    np.column_stack([left, left if right is None else right]).astype(np.float32).tofile(folder / f"{name}.f32raw")
    if run is not None:
        (folder / f"{name}.run_id").write_text(f"run_20261216T160000_{run:04d}")


@pytest.fixture
def takes(tmp_path, monkeypatch):
    """The two recordings of the drive test, on both paths, as a healthy run leaves them."""
    for module in (filters_v2, oscillators, capture):
        monkeypatch.setattr(module, "WAV_DIR", tmp_path)
    for suite in (filters_v2, oscillators):  # the folder of the progress is not in a fresh clone
        monkeypatch.setattr(suite, "_plog", lambda line: None)
    for run, (name, signal) in enumerate([("drive_clean", CLEAN), ("drive_07", DRIVEN),
                                          ("ui_drive_clean", CLEAN), ("ui_drive_07", DRIVEN)]):
        write(tmp_path, name, signal, run=run)
    return tmp_path


def through_the_window():
    results = filters_v2._analyze_all([], {}, test_filter={"6-Drive"})
    filters_v2._add_ui_same_analysis(results, {}, {"6-Drive"})
    return next(r for r in results if r["name"] == "6-Drive")


def test_the_drive_test_compares_its_two_recordings_through_the_window_too(takes):
    # One at a time, as they were judged, each got a 5: the ratio it is judged by was never there.
    r = through_the_window()
    assert r["objective_score"] == r["ui_score"] == 10 and r["ui_passed"] is True, r
    assert r["ui_detail"] == r["detail"]


def test_the_window_is_judged_by_its_own_recordings(takes):
    write(takes, "ui_drive_07", CLEAN)
    r = through_the_window()
    assert r["objective_score"] == 10 and r["ui_score"] < 9 and r["ui_passed"] is False, r


@pytest.mark.parametrize("side", [0, 1])
def test_one_side_silent_through_the_window_is_red(takes, side):
    both = [DRIVEN, DRIVEN]
    both[side] = np.zeros_like(DRIVEN)
    write(takes, "ui_drive_07", *both)
    r = through_the_window()
    assert r["ui_score"] == 0 and r["ui_passed"] is False, r
    assert f"silent on the {('left', 'right')[side]} through the window" in r["ui_detail"]


@pytest.mark.parametrize("side", [0, 1])
def test_one_side_spoilt_through_the_window_is_judged_by_that_side(takes, side):
    # The clean recording with an octave of 20 % on one side: 10 % in the mean of both, which the test lets pass.
    spoilt = CLEAN + 0.2 * 0.2 * np.sin(2 * np.pi * 880.0 * T)
    scores = {}
    for what, signal in (("mean", 0.5 * (CLEAN + spoilt)), ("side", spoilt)):
        write(takes, "drive_clean", signal)
        scores[what] = filters_v2._analyze_all([], {}, test_filter={"6-Drive"})[-1]["objective_score"]
    assert scores["side"] < 9 <= scores["mean"], scores
    write(takes, "drive_clean", CLEAN)
    both = [CLEAN, CLEAN]
    both[side] = spoilt
    write(takes, "ui_drive_clean", *both)
    r = through_the_window()
    assert r["ui_score"] == scores["side"] and r["ui_passed"] is False, r
    assert r["ui_detail"].startswith(f"{('left', 'right')[side]} side alone: "), r


def judged(takes, analyze, names=("a", "b")):
    results = [{"name": name, "objective_score": 10, "passed": True} for name in names]
    for run, name in enumerate([*names, *(f"ui_{name}" for name in names)]):
        write(takes, name, CLEAN, run=run)
    window_takes.judge(results, lambda test: [test], lambda name: (CLEAN, CLEAN), analyze)
    return results


def test_eight_is_not_passed_through_the_window_either(takes):
    # The catalog passes some tests from 8 on: the target of every test is 9.
    results = judged(takes, lambda only: [{"name": n, "objective_score": s, "passed": True} for n, s in (("a", 8), ("b", 9))])
    assert [r["ui_passed"] for r in results] == [False, True]
    assert ui_path_line(ui_path_summary(results)) == "1/2 passed through the UI; failed: a (8)"


def test_a_group_that_cannot_be_analyzed_costs_the_run_that_group_only(takes):
    def analyze(only):
        if only is None or "a" in only:
            raise ValueError("a recording of 100 frames")
        return [{"name": n, "objective_score": 10, "passed": True} for n in only]
    a, b = judged(takes, analyze)
    assert a["ui_score"] is None and a["ui_passed"] is False and "a recording of 100 frames" in a["ui_detail"]
    assert b["ui_score"] == 10 and b["ui_passed"] is True
    assert not window_takes.active()


def test_every_group_of_the_filters_without_its_recordings_is_without_a_verdict(takes):
    from audio_ears.suites.test_registry import AGGREGATES
    for path in takes.glob("*"):
        path.unlink()
    results = [{"name": name, "objective_score": 10, "passed": True} for name in AGGREGATES]
    filters_v2._add_ui_same_analysis(results, {}, set(AGGREGATES))
    assert all(r["ui_score"] is None and r["ui_passed"] is False for r in results)


def test_the_load_of_the_engine_is_read_from_the_path_it_was_measured_on(takes):
    import json
    for name, load in (("osc_perf_cpu", 0.10), ("ui_osc_perf_cpu", 0.25)):
        (takes / f"{name}_cpu.json").write_text(json.dumps({"latency_ms_avg": 2.0, "cpu_load_avg": load}))
        write(takes, name, 0.2 * np.sin(2 * np.pi * 261.63 * T))
    results = oscillators._analyze_all([], {}, test_filter={"osc_perf_cpu"})
    oscillators._add_ui_scores(results, {}, {"osc_perf_cpu"})
    assert "load=10.0%" in results[0]["detail"] and "load=25.0%" in results[0]["ui_detail"], results[0]


def test_a_missing_recording_is_no_verdict_and_the_run_is_not_green(takes):
    (takes / "ui_drive_07.f32raw").unlink()
    r = through_the_window()
    assert r["ui_score"] is None and r["ui_passed"] is False
    assert r["ui_detail"] == "no recording through the window of: drive_07"
    summary = ui_path_summary([r, {"name": "other", "ui_score": 10, "ui_passed": True}])
    assert (summary["passed"], summary["count"]) == (1, 2)
    assert ui_path_line(summary) == "1/2 passed through the UI; failed: 6-Drive (no verdict)"


def test_the_direct_recording_under_the_windows_name_is_red(takes):
    direct, window = takes / "drive_07", takes / "ui_drive_07"
    a, b = (p.with_suffix(".run_id").read_text() for p in (direct, window))
    direct.with_suffix(".run_id").write_text(b)
    window.with_suffix(".run_id").write_text(a)
    r = through_the_window()
    assert r["ui_score"] == 0 and r["ui_passed"] is False and "not made after the direct one" in r["ui_detail"], r


def test_after_the_window_the_engines_recordings_are_read_again(takes):
    with pytest.raises(ZeroDivisionError):
        with window_takes.through_the_window("left"):
            assert window_takes.file_name("x") == "ui_x"
            1 / 0
    assert window_takes.file_name("x") == "x" and not window_takes.active()
    assert np.allclose(window_takes.mono(np.ones(4), np.zeros(4)), 0.5)


def test_no_copy_of_the_loop_is_read_for_the_window(takes, monkeypatch):
    asked = []
    monkeypatch.setattr(capture, "load_ur22_segment", lambda name, *a, **k: asked.append(name))
    results = [{"name": "6-Drive"}]
    filters_v2._add_ui_same_analysis(results, {}, {"6-Drive"})
    assert asked == [] and results[0]["ui_score"] == 10


@pytest.mark.parametrize("suite", [filters_v2, oscillators])
def test_every_recording_bears_the_prefix_of_its_path(suite):
    # Five recordings of the filters did not: the window's lay over the direct ones, and its tests found none.
    calls = [c for c in ast.walk(ast.parse(inspect.getsource(suite._capture_all))) if isinstance(c, ast.Call)]
    made = [c.args for c in calls if getattr(c.func, "id", "") in ("record_raw", "record_and_load")]
    made += [k.value.elts for c in calls for k in c.keywords if k.arg == "args" and isinstance(k.value, ast.Tuple)]
    assert len(made) >= 2
    source = inspect.getsource(suite._capture_all)
    for args in made:
        name = args[1]
        if isinstance(name, ast.Name):  # named above, in a line of its own or as the default of the thread's function
            assert f"{name.id} = f\"{{name_prefix}}" in source or f"({name.id}=f\"{{name_prefix}}" in source, ast.dump(name)
        else:
            assert ast.unparse(name).startswith("f'{name_prefix}"), ast.unparse(name)


def test_a_control_that_failed_in_the_load_test_is_charged_to_it():
    from audio_ears.__main__ import _judged_on
    assert set(_judged_on(filters_v2)["21-Performance"]) == {"perf_16v", "perf_32v", "perf_32v_auto"}


def osc(name, group, **more):
    return {"name": name, "group": group, "objective_score": 10, "passed": True, "ui_score": 10, "ui_passed": True, **more}


def test_a_group_of_oscillators_without_one_of_its_recordings_has_no_verdict():
    # The worst of those that were there counted: the group passed without the one that was not.
    group = "O2-SineTHD"
    takes = [osc(name, group) for name in OSC_GROUPS[group].recordings]
    takes[-1].update(ui_score=None, ui_passed=False)
    found = oscillators._aggregate_to_groups(takes, OSC_GROUPS)[0]
    assert found["ui_score"] is None and found["ui_passed"] is False, found
    assert takes[-1]["name"] in found["ui_detail"]
    takes[-1].update(ui_score=8.9)
    found = oscillators._aggregate_to_groups(takes, OSC_GROUPS)[0]
    assert found["ui_score"] == 8.9 and found["ui_passed"] is False


def test_a_wave_that_is_no_recording_of_the_window_is_not_scored_by_its_distance_from_the_others(takes):
    # Phase distortion has no series of its own: told apart from the other waves, it got a 9 again.
    group, saw = "O9-WaveChar", 0.2 * (2 * ((440.0 * T) % 1.0) - 1)
    waves = {"osc_char_sine": CLEAN, "osc_char_saw": saw, "osc_char_pd": DRIVEN}
    assert set(waves) <= set(OSC_GROUPS[group].recordings), OSC_GROUPS[group].recordings
    for name, signal in waves.items():
        write(takes, name, signal)
        write(takes, f"ui_{name}", signal, np.zeros_like(signal) if name == "osc_char_pd" else None)
    results = oscillators._analyze_all([], {}, test_filter=set(waves))
    oscillators._add_ui_scores(results, {}, set(waves))
    oscillators._aggregate_to_groups(results, OSC_GROUPS)
    pd = next(r for r in results if r["name"] == "osc_char_pd")
    assert pd["ui_score"] == 0 and pd["ui_passed"] is False and "silent on the right" in pd["ui_detail"], pd


def spread(cents, seed=1):
    """Saws a few cents apart, the lower ones to the left: two sides as the unison voices make them."""
    phases = np.random.default_rng(seed).random(len(cents))
    voices = [0.1 * (2 * ((261.63 * 2 ** (c / 1200) * np.arange(2 * SR) / SR + p) % 1.0) - 1) for c, p in zip(cents, phases)]
    half = len(voices) // 2
    return sum(voices[:half]) + 0.3 * sum(voices[half:]), 0.3 * sum(voices[:half]) + sum(voices[half:])


STEREO_TAKES = ["osc_supersaw_C4_wide", "osc_uni_8_default", "osc_stereo_wide", "osc_noise_stereo"]


@pytest.mark.parametrize("side", [0, 1])
@pytest.mark.parametrize("name", STEREO_TAKES)
def test_a_stereo_take_with_one_side_only_is_red_through_the_window(takes, name, side):
    both = list(spread([-15, -8, -3, 3, 8, 15]))
    write(takes, name, *both)
    both[side] = np.zeros_like(both[side])
    write(takes, f"ui_{name}", *both)
    results = oscillators._analyze_all([], {}, test_filter={name})
    oscillators._add_ui_scores(results, {}, {name})
    assert results[0]["ui_score"] == 0 and results[0]["ui_passed"] is False, results[0]
    assert f"silent on the {('left', 'right')[side]}" in results[0]["ui_detail"]


def test_the_width_of_two_sides_is_judged_on_both_through_the_window(takes):
    # The window's recordings were mixed to one side first: a wide sound read "width 0" there.
    noise = np.random.default_rng(3).standard_normal((2, 2 * SR)) * 0.1
    for name in ("osc_stereo_decorr", "ui_osc_stereo_decorr"):
        write(takes, name, noise[0], noise[1])
    results = oscillators._analyze_all([], {}, test_filter={"osc_stereo_decorr"})
    oscillators._add_ui_scores(results, {}, {"osc_stereo_decorr"})
    assert results[0]["ui_score"] == results[0]["objective_score"], results[0]
    assert results[0]["ui_detail"] == results[0]["detail"]


class Adapter:
    client = object()
    ws_send = None

    def __getattr__(self, name):  # silence, set_param, ...: nothing to play on
        if name == "window_only":
            raise AttributeError(name)
        return lambda *a, **k: None


@pytest.mark.parametrize("suite, run", [(filters_v2, filters_v2.run_filter_suite), (oscillators, oscillators.run_oscillator_suite)])
@pytest.mark.parametrize("window_only, passes", [(False, ["", "ui_"]), (True, ["ui_"])])
def test_the_rerun_through_the_window_records_the_window_only(monkeypatch, suite, run, window_only, passes):
    # Its scores of the direct recordings are thrown away (merge_path_results): they were recorded twice for nothing.
    import socket
    import subprocess
    import types
    from audio_ears.core import ur22
    made = []
    monkeypatch.setattr(ur22, "_ur22_start_time", None)  # no session: with one a suite looks for the device first
    monkeypatch.setattr(subprocess, "run", lambda *a, **k: types.SimpleNamespace(returncode=1, stdout="", stderr=""))
    monkeypatch.setattr(socket, "socket", lambda *a, **k: types.SimpleNamespace(settimeout=lambda t: None, connect=lambda a: None, close=lambda: None))
    monkeypatch.setattr(suite, "time", types.SimpleNamespace(sleep=lambda s: None))
    monkeypatch.setattr(suite, "_capture_all", lambda adapter, use_ui=False, name_prefix="", **k: made.append(name_prefix) or [{"name": "x"}])
    monkeypatch.setattr(suite, "_analyze_all", lambda captures, calibration, test_filter=None: [])
    adapter = Adapter()
    if window_only:
        adapter.window_only = True
    run(adapter, {}, use_ui=True)
    assert made == passes


@pytest.mark.parametrize("suite, score_them, name", [(filters_v2, filters_v2._add_ui_same_analysis, "17-Zipper"),
                                                     (oscillators, oscillators._add_ui_scores, "osc_thd_sine_440")])
@pytest.mark.parametrize("score, passed", [(8, False), (9, True)])
def test_both_suites_ask_nine_of_the_window(takes, monkeypatch, suite, score_them, name, score, passed):
    from audio_ears.core.path_scoring import UI_PASS_SCORE
    assert window_takes.TARGET == UI_PASS_SCORE == 9
    recording = "zipper" if suite is filters_v2 else name
    write(takes, recording, CLEAN, run=1)
    write(takes, f"ui_{recording}", CLEAN, run=2)
    monkeypatch.setattr(suite, "_analyze_all", lambda *a, **k: [{"name": name, "objective_score": score, "passed": True, "detail": ""}])
    results = [{"name": name, "group": "O2-SineTHD", "objective_score": 10, "passed": True}]
    score_them(results, {}, {name})
    assert results[0]["ui_score"] == score and results[0]["ui_passed"] is passed
    assert len(ui_path_summary(results)["failed"]) == (0 if passed else 1)
    if suite is oscillators:
        assert oscillators._aggregate_to_groups(results, OSC_GROUPS)[0]["ui_passed"] is passed
