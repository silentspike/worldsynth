"""A take that is compared with another one, when that one is missing or silent: not measured, on every path."""
import numpy as np
import pytest

from audio_ears.core import calibrate, capture
from audio_ears.suites import advanced_engines as advanced
from audio_ears.suites import oscillators
from audio_ears.suites.osc_analyzers import analyze_osc_recording
from audio_ears.suites.osc_test_registry import RECORDINGS

SR = 48000
COMPARED = {name: other for name, spec in RECORDINGS.items() if spec.group != "O27-SampleRateSens"
            and spec.not_built is None and (other := oscillators._reference_of(name, spec.group)) is not None}
# One of each group that is compared.
ONE_EACH = list({RECORDINGS[name].group: name for name in COMPARED}.values())
TONE = (0.2 * np.sin(2 * np.pi * 261.6256 * np.arange(4 * SR) / SR)).astype(np.float32)
OTHERS = {"missing": None, "silent": np.zeros(4 * SR, dtype=np.float32)}


def result_of(name):
    return {"name": name, "group": RECORDINGS[name].group, "objective_score": 10.0, "suite": "oscillators"}


def engine_takes(monkeypatch, takes):
    """`takes`: what the engine's captures hold; any other is missing."""
    monkeypatch.setattr(oscillators, "_load", lambda name, **_: (takes.get(name, np.zeros(0, dtype=np.float32)), SR))


def test_every_group_with_a_comparison_is_here():
    assert {RECORDINGS[name].group for name in ONE_EACH} >= {"O13-Warp", "O15c-WTShape", "O17-Noise", "O24-MPECombo", "O26-BufSizeSens"}


@pytest.mark.parametrize("name", COMPARED)
@pytest.mark.parametrize("why", OTHERS)
def test_the_engines_own_take_is_not_measured(monkeypatch, name, why):
    engine_takes(monkeypatch, {name: TONE} | ({} if OTHERS[why] is None else {COMPARED[name]: OTHERS[why]}))
    found = analyze_osc_recording(name, TONE, SR, RECORDINGS[name].group, **oscillators._build_context(name))
    assert found["score"] == 0.0 and f"{COMPARED[name]}, the take to compare with, is {why}" in found["detail"], found


@pytest.mark.parametrize("name", ONE_EACH)
@pytest.mark.parametrize("why", OTHERS)
def test_the_take_through_the_window_is_not_measured(monkeypatch, tmp_path, name, why):
    # The engine's own reference is there: it is not taken in the place of the window's.
    takes = {name: TONE, COMPARED[name]: TONE, f"ui_{name}": TONE} | ({} if OTHERS[why] is None else {f"ui_{COMPARED[name]}": OTHERS[why]})
    for module in (oscillators, capture):
        monkeypatch.setattr(module, "WAV_DIR", tmp_path)
    monkeypatch.setattr(oscillators, "_PROGRESS_LOG", tmp_path / "progress.log")  # its folder is not in a fresh clone
    for take, signal in takes.items():
        np.stack([signal, signal], axis=1).astype(np.float32).tofile(tmp_path / f"{take}.f32raw")
    monkeypatch.setattr(oscillators, "_read_capture_sr", lambda _name: SR)
    result = result_of(name)
    oscillators._add_ui_scores([result], {}, {name})
    assert result["ui_passed"] is False and COMPARED[name] in result["ui_detail"], result
    if why == "missing":
        assert result["ui_score"] is None and "no recording through the window of" in result["ui_detail"], result
    else:
        assert result["ui_score"] == 0.0 and "is silent" in result["ui_detail"], result


@pytest.mark.parametrize("name", ONE_EACH)
@pytest.mark.parametrize("why", OTHERS)
def test_the_take_over_the_loop_is_not_measured(monkeypatch, name, why):
    engine_takes(monkeypatch, {name: TONE, COMPARED[name]: TONE})
    copies = {name: (TONE, TONE, SR)} | ({} if OTHERS[why] is None else {COMPARED[name]: (OTHERS[why], OTHERS[why], SR)})
    monkeypatch.setattr(capture, "load_ur22_segment", lambda rec, sr=SR, calibration=None: copies.get(rec))
    monkeypatch.setattr(calibrate, "recalibrate_ur22", lambda calibration, *a, **k: calibration)
    result = result_of(name)
    oscillators._add_ur22_scores([result], {"ur22_level_offset": 0.0, "ur22_noise_floor_db": -90.0})
    assert result["ur22_score"] == 0.0 and f"is {why}" in result["ur22_detail"], result


def test_a_control_that_failed_on_the_take_compared_with_is_charged_to_the_tests_compared():
    # The take without expression is no test of O24: what its controls did not set was charged to nobody.
    judged = oscillators.get_judged_recordings()
    assert "osc_mpe_plain" in judged["O24-MPECombo"] and "osc_mpe_plain" in judged["osc_mpe_bend"]
    assert judged["O2-SineTHD"] == ["osc_thd_sine_440", "osc_thd_sine_1000"]


def test_a_single_take_is_recorded_with_the_one_it_is_compared_with():
    for name, other in COMPARED.items():
        assert other in oscillators.expand_test_filter({name}), name


@pytest.mark.parametrize("asked", [None, {"O24-MPECombo"}, {"osc_mpe_bend"}])
def test_every_take_that_is_needed_is_recorded_once(asked):
    # The take without expression is no test of O24: the loop went by the list of the tests, and it was never recorded.
    needed = set(RECORDINGS) if asked is None else oscillators.expand_test_filter(asked)
    assert "osc_mpe_plain" in needed
    recorded = [name for group in dict.fromkeys(spec.group for spec in RECORDINGS.values()) for name in oscillators.takes_of_group(group, needed)]
    assert sorted(recorded) == sorted(needed)
    assert recorded.index("osc_mpe_plain") < recorded.index("osc_mpe_bend")


# ── The advanced engines: one rule for every kind of analysis, in one place. ──

ENGINES = {name: other for name in advanced.RECORDINGS if (other := advanced.reference_of(name)) is not None}


def engine_run(monkeypatch, tmp_path, name, others=None):
    """The analysis of `name` in a run that recorded it, and what it is compared with as `others` has it (None: not at all)."""
    monkeypatch.setattr(advanced, "WAV_DIR", tmp_path)
    monkeypatch.setattr(advanced, "_plog", lambda _line: None)
    takes = {name: TONE} | ({} if others is None else {ENGINES[name]: others})
    for take, signal in takes.items():
        np.stack([signal, signal], axis=1).astype(np.float32).tofile(tmp_path / f"{take}.f32raw")
    captures = [{"name": take, "file_name": take, "sr": SR} for take in takes]
    return next(r for r in advanced._analyze_all(captures, {name}) if r["name"] == name)


@pytest.mark.parametrize("name", ENGINES)
@pytest.mark.parametrize("why", OTHERS)
def test_an_advanced_engine_without_its_comparison_is_not_measured(monkeypatch, tmp_path, name, why):
    found = engine_run(monkeypatch, tmp_path, name, OTHERS[why])
    assert found["detail"] == f"NOT MEASURED: {ENGINES[name]}, the take to compare with, is {why}"
    assert found["objective_score"] == 0 and found["passed"] is False


@pytest.mark.parametrize("name", ENGINES)
def test_a_comparison_left_over_from_another_run_is_none(monkeypatch, tmp_path, name):
    np.stack([TONE, TONE], axis=1).tofile(tmp_path / f"{ENGINES[name]}.f32raw")
    assert "is missing" in engine_run(monkeypatch, tmp_path, name)["detail"]


@pytest.mark.parametrize("name", ENGINES)
def test_an_advanced_engine_with_its_comparison_is_judged(monkeypatch, tmp_path, name):
    assert "NOT MEASURED" not in engine_run(monkeypatch, tmp_path, name, TONE)["detail"]


def test_a_single_advanced_take_is_recorded_with_the_one_it_is_compared_with():
    assert {"ae_spectral_freeze", "ae_granular_density", "ae_pd_warp_bypass"} <= set(ENGINES)
    for name, other in ENGINES.items():
        assert advanced.expand_test_filter({name}) == {name, other}, name


def test_a_test_left_over_from_another_run_is_no_recording(monkeypatch, tmp_path):
    engine_run(monkeypatch, tmp_path, "ae_spectral_freeze", TONE)
    found = advanced._analyze_all([], {"ae_spectral_freeze"})
    assert {(r["detail"], r["passed"]) for r in found} == {("no recording found", False)}
