"""O11: the lines of cross modulation (analyzers/cross_mod_lines.py), on modulations computed as the engine plays them."""
import numpy as np
import pytest

from audio_ears.analyzers import cross_mod_lines as cm
from audio_ears.analyzers.unison_voices import VOICE_PEAK
from audio_ears.core import calibrate, capture, path_scoring
from audio_ears.core.engine_defaults import engine_ranges
from audio_ears.core.fixtures import load_fixture
from audio_ears.core.gates import evaluate_gate_d
from audio_ears.suites import oscillators
from audio_ears.suites.osc_analyzers import analyze_osc_recording
from audio_ears.suites.osc_test_registry import RECORDINGS
from audio_ears.suites.oscillators import _build_context

SR = 48000
TAKES = [name for name, spec in RECORDINGS.items() if spec.group == "O11-CrossMod"]
MODULATED = [name for name in TAKES if _build_context(name)["xmod_mode"]]


def play(name, leak=0.0, **changed):
    """The take as src/dsp/cross_mod.zig makes it: the modulator a sample late, its level as `leak`."""
    ctx = {**_build_context(name), **changed}
    t = np.arange(int(RECORDINGS[name].dur * SR)) / SR
    modulator = np.sin(2 * np.pi * ctx["modulator_hz"] * (t - 1.0 / SR) + 0.7)
    mode, amount = ctx["xmod_mode"], ctx["xmod_amount"]
    turn = ctx["carrier_hz"] * t
    if mode == 1:
        turn = turn + 0.5 * amount * modulator
    sound = np.sin(2 * np.pi * turn)
    if mode == 2:
        sound *= 1.0 - amount + amount * modulator
    if mode == 3:
        sound *= 1.0 - amount + amount * (modulator + 1.0) * 0.5
    return (VOICE_PEAK * ctx["voice_gain"] * (sound + leak * modulator)).astype(np.float32)


def judged(name, sound, path="internal"):
    return analyze_osc_recording(name, sound, SR, RECORDINGS[name].group, **{**_build_context(name), "path": path})


def test_the_bessel_functions_are_those_of_the_tables():
    assert cm.bessel(0, 1.0) == pytest.approx(0.7651976866, abs=1e-9)
    assert cm.bessel(1, 2.5) == pytest.approx(0.4970941025, abs=1e-9)
    assert cm.bessel(5, 2.5) == pytest.approx(0.0195016251, abs=1e-9)


@pytest.mark.parametrize("name", TAKES)
def test_a_take_as_the_engine_computes_it_scores_a_ten(name):
    result = judged(name, play(name))
    assert result["line_off_db"] < 0.01 and result["foreign_db"] > 110.0
    assert result["score"] == 10.0


@pytest.mark.parametrize("name", MODULATED)
def test_a_modulation_that_does_nothing_fails(name):
    # Until 2026-12-16 this was a 9 for two of the four modulations.
    assert judged(name, play(name, xmod_mode=0))["score"] < 5.0


@pytest.mark.parametrize("name", MODULATED)
def test_a_depth_a_tenth_off_misses_the_nine(name):
    amount = _build_context(name)["xmod_amount"]
    assert judged(name, play(name, xmod_amount=0.9 * amount))["score"] < 9.0


@pytest.mark.parametrize("name", TAKES)
def test_a_modulator_that_is_heard_itself_fails(name):
    # The modulator's own pitch carries no line: 60 dB down it stands alone.
    result = judged(name, play(name, leak=1e-3))
    assert result["score"] < 9.0
    assert result["foreign_hz"] == pytest.approx(_build_context(name)["modulator_hz"], abs=3.0)


@pytest.mark.parametrize("name", ["osc_xmod_pm", "osc_xmod_pm_deep"])
@pytest.mark.parametrize("beside_hz", [0.0, 2.0])
def test_a_tone_on_or_beside_a_weak_line_of_the_modulation_is_heard(name, beside_hz):
    # Lines 40 dB under the strongest and weaker were left out of both readings: a tone on one scored a 10.
    ctx = _build_context(name)
    lines = cm.lines(ctx["xmod_mode"], ctx["xmod_amount"], ctx["carrier_hz"], ctx["modulator_hz"])
    strongest = max(lines.values())
    t = np.arange(int(RECORDINGS[name].dur * SR)) / SR
    weak = {hz: a for hz, a in lines.items() if a < strongest * 10.0 ** (-40.0 / 20.0)}
    assert weak
    for hz, amplitude in weak.items():
        # Against the line's phase a tone of twice its height leaves the level as it is: what is
        # over that is all there is to hear of it: 85 dB under the strongest line, and on a line that
        # is held to its level 1 dB of it, twice what a 9 allows there.
        heard = max(strongest * 10.0 ** (-85.0 / 20.0), amplitude * (10.0 ** (1.0 / 20.0) - 1.0))
        tone = 2.0 * amplitude + heard
        extra = VOICE_PEAK * ctx["voice_gain"] * tone * np.sin(2 * np.pi * (hz + beside_hz) * t)
        assert judged(name, play(name) + extra.astype(np.float32))["score"] < 9.0, f"{hz:.0f} Hz"


@pytest.mark.parametrize("name", TAKES)
def test_the_level_of_the_loop_is_not_the_modulations(name):
    # A loop is calibrated to a few tenths of a dB, and that lies in every line alike.
    quieter = play(name) * np.float32(10.0 ** (-0.7 / 20.0))
    assert judged(name, quieter)["score"] < 9.0
    over_loop = judged(name, quieter, path="ur22")
    assert over_loop["score"] == 10.0
    assert over_loop["level_off_db"] == pytest.approx(-0.7, abs=0.01)


@pytest.mark.parametrize("name", MODULATED)
def test_over_the_loop_too_a_wrong_or_missing_modulation_fails(name):
    amount = _build_context(name)["xmod_amount"]
    assert judged(name, play(name, xmod_mode=0), path="ur22")["score"] < 5.0
    assert judged(name, play(name, xmod_amount=0.9 * amount), path="ur22")["score"] < 9.0


def over_the_loop(name, folder, monkeypatch, quieter_db):
    """The take recorded over a loop of -5 dB that is `quieter_db` below its calibration, judged as a run judges it:
    the group's result and gate D over it."""
    monkeypatch.setattr(capture, "WAV_DIR", folder)
    monkeypatch.setattr(path_scoring, "WAV_DIR", folder)
    monkeypatch.setattr(calibrate, "recalibrate_ur22", lambda _cal: None)
    sound = play(name)
    np.repeat(sound, 2).astype("<f4").tofile(folder / f"{name}.f32raw")
    before = SR // 2
    loop = np.concatenate([np.zeros(before), sound * 10.0 ** ((-5.0 - quieter_db) / 20.0), np.zeros(SR)])
    whole = np.repeat(np.round(loop * (2 ** 23 - 1)).astype("<i4"), 2)
    whole.view(np.uint8).reshape(-1, 4)[:, :3].tofile(folder / "_ur22_session.raw")
    (folder / f"{name}.ur22").write_text(f"{before * 6},{(before + len(sound)) * 6}")
    cal = {"ur22_ref_db": -20.0, "gain_offset_db": -5.0, "ur22_level_offset": -5.0, "ur22_noise_floor_db": -96.0}
    takes = [{"name": name}]
    oscillators._add_ur22_scores(takes, cal)
    group = {"name": "O11-CrossMod", "gate": "quality", "objective_score": 10.0, "passed": True, "ur22_score": takes[0]["ur22_score"]}
    path_scoring.attach_ur22_scores([group], {"O11-CrossMod": [name]}, cal, SR)
    return group, evaluate_gate_d(cal, [], [group])


@pytest.mark.parametrize("name", TAKES)
def test_a_loop_far_off_its_calibration_fails_the_run(name, tmp_path, monkeypatch):
    # The lines are held against each other there, so their own score cannot tell: the comparison of the copy with
    # the capture does (path_scoring.UR22_LEVEL_TOLERANCE_DB), and gate D takes the lower one.
    (tmp_path / "well").mkdir()
    (tmp_path / "quiet").mkdir()
    group, gate = over_the_loop(name, tmp_path / "well", monkeypatch, quieter_db=0.3)
    assert group["ur22_score"] == 10.0 and group["ur22_verify_min"] == 10.0 and gate.passed, (group, gate.summary)
    group, gate = over_the_loop(name, tmp_path / "quiet", monkeypatch, quieter_db=20.0)
    assert group["ur22_verify_min"] <= 5.0 and "level off by 20.0dB" in group["ur22_verify_worst"], group
    assert not gate.passed


def test_another_pitch_than_asked_for_fails():
    ctx = _build_context("osc_xmod_rm")
    # What the old take played: a semitone where a fifth was asked for.
    assert judged("osc_xmod_rm", play("osc_xmod_rm", carrier_hz=ctx["modulator_hz"] * 2 ** (1 / 12)))["score"] < 3.0


def test_every_value_a_take_of_the_suite_sets_is_one_its_control_reaches():
    """The engine cuts a value off at the end of its range without a word: the take then plays something else."""
    number_of, ranges = load_fixture("worldsynth"), engine_ranges()
    beyond = []
    for name, spec in RECORDINGS.items():
        for param, value in (spec.extra_setup or {}).items():
            if param not in number_of or number_of[param] not in ranges:
                continue
            least, most = ranges[number_of[param]]
            if not least <= float(value) <= most:
                beyond.append(f"{name}: {param} {value}, reaches {least:g} to {most:g}")
    assert not beyond, "\n".join(beyond)
