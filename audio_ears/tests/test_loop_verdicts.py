"""lfo_env, macro_modmatrix and vocoder_formant judged on the UR22 copies: by the rules of the capture, and as strict.

The copies are made here: a delay by part of a sample, the converters' band
limit, a gain and the loop's floor.
"""
import numpy as np
import pytest

import audio_ears.core.capture as capture
import audio_ears.suites.lfo_env as lfo_env
import audio_ears.suites.macro_modmatrix as macro
import audio_ears.suites.vocoder_formant as vowels

SR = 48000


def _copy(x, shift=0.25, floor_db=-96.0, gain=0.9):
    """What the loop makes of a take: flat to 20 kHz, nothing from 22 kHz on."""
    n = 2 * len(x)
    f = np.fft.rfftfreq(n, 1.0 / SR)
    response = gain * np.clip((22000.0 - f) / 2000.0, 0.0, 1.0) * np.exp(-2j * np.pi * f * shift / SR)
    y = np.fft.irfft(np.fft.rfft(x, n) * response, n)[:len(x)]
    return y + np.random.default_rng(3).standard_normal(len(x)) * 10.0 ** (floor_db / 20.0)


def _wobbled(seconds=2.0, step_db=0.0):
    """A sine of 1047 Hz whose level swings by 8 dB at 6 Hz, with a step of the level at a crest."""
    t = np.arange(int(seconds * SR)) / SR
    x = 0.1 * 10.0 ** (-4.0 * (1.0 + np.sin(2 * np.pi * 6.0 * t)) / 20.0) * np.sin(2 * np.pi * 1046.5 * t)
    at = len(x) // 2
    at += int(np.argmax(np.abs(x[at:at + 46])))
    x[at:] *= 10.0 ** (-step_db / 20.0)
    return x


def _largest_step(x):
    return np.abs(np.diff(x)).max() / np.abs(x).max()


def _rapid(jump=0.0, late=0.0, fades=True, quicker=1.0, struck=0.0):
    """Ten notes of 30 ms at 262 Hz with fades of 1 ms, each let go at another place of its wave; the fifth jumps
    at a crest. `late`: a jump that long after the key of the first, let go at a crest; `fades` False: cut off;
    `quicker`: the fade so many times as fast as it is set; `struck`: the second begins with a click that high."""
    out = np.zeros(int(1.0 * SR))
    for k in range(10):
        t = np.arange(int(0.036 * SR)) / SR
        held = round((0.03 + (k - 2.0) / 10.0 / lfo_env.RAPID_HZ) * SR) / SR  # a key is let go on a sample
        level = np.minimum(t / 0.001, 1.0) * (lfo_env.fade_out(quicker * (t - held)) if fades else t <= held)
        at = int((0.1 + 0.06 * k) * SR)
        out[at:at + len(t)] = 0.2 * level * np.cos(2 * np.pi * lfo_env.RAPID_HZ * (t - held) + 2 * np.pi * k / 10.0)
        if struck and k == 1:
            out[at:at + 40] += struck * 0.2 * np.linspace(1, 0, 40)
        if late and k == 0:
            out[at + int(held * SR) + 4:][:40] -= late * 0.2 * np.linspace(1, 0, 40)
    at = int(0.35 * SR) + 400 + int(np.argmax(out[int(0.35 * SR) + 400:int(0.35 * SR) + 600]))
    out[at:at + 300] -= jump * 0.2 * np.linspace(1, 0, 300)
    return out


def _adsr_note(stretch=1.0):
    t = np.arange(int(1.9 * SR)) / SR - 0.3
    a = {key: value * (stretch if key != "sustain" else 1.0) for key, value in lfo_env.ADSR.items()}
    return 0.15 * lfo_env.adsr_model(t, **a, held=lfo_env.ADSR_HELD_S) * np.sin(2 * np.pi * 1046.5 * t)


def _note(attacked=True):
    t = np.arange(int(0.9 * SR)) / SR - 0.1
    peak = lfo_env.adsr_model(t, 0.01, 0.1, 0.5, 0.05, 0.6)
    return 0.15 * (peak if attacked else np.minimum(peak, 0.5)) * np.sin(2 * np.pi * 261.6 * t)


@pytest.mark.parametrize("shift", [0.0, 0.25, 0.5])
@pytest.mark.parametrize("step_db, score", [(0.0, (9, 10)), (0.1, (8, 8)), (0.3, (5, 5)), (6.0, (0, 0))])
def test_a_step_of_the_level_reads_in_the_copy_as_in_the_capture(step_db, score, shift):
    x = _wobbled(step_db=step_db)
    judged = [lfo_env.judge_smooth([(x, SR)], "n", "w")["objective_score"],
              lfo_env.judge_smooth([(_copy(x, shift), SR)], "n", "w", copy=True)["objective_score"]]
    assert all(score[0] <= got <= score[1] for got in judged), judged


@pytest.mark.parametrize("partial", [3, 4, 5, 8])
def test_a_quiet_partial_of_the_sine_is_no_step_and_hides_none(partial):
    """A filter near its resonance gives the held sine partials, here 30 dB under it wherever it stands, and an LFO moves them."""
    t = np.arange(2 * SR) / SR
    level = 0.1 * 10.0 ** (-4.0 * (1.0 + np.sin(2 * np.pi * 6.0 * t)) / 20.0)
    quiet = level * 10.0 ** (-30.0 / 20.0) * (1.0 + 0.9 * np.sin(2 * np.pi * 20.0 * t)) * np.sin(2 * np.pi * partial * 1046.5 * t)
    scores = [lfo_env.judge_smooth([(_copy(_wobbled(step_db=step) + quiet), SR)], "n", "w", copy=True)["objective_score"]
              for step in (0.0, 0.3)]
    assert scores[0] >= 9 and scores[1] <= 5, scores


@pytest.mark.parametrize("copy", [False, True])
@pytest.mark.parametrize("seconds", [0.0, 0.01, 0.045, 0.2])
def test_a_recording_too_short_to_read_was_not_measured(seconds, copy):
    judged = lfo_env.judge_smooth([(_wobbled()[:int(seconds * SR)], SR)], "n", "w", copy=copy)
    assert judged["objective_score"] == 0 and "not measured" in judged["detail"]


def test_the_loops_floor_under_a_quiet_stretch_is_no_step():
    # The sweep starts with the sine 30 dB down: the floor is louder there than a step may be.
    x = _wobbled()
    x[: SR // 3] *= 10.0 ** (-30.0 / 20.0) * np.linspace(1.0, 31.6, SR // 3)
    judged = macro.judge("1-CutoffSweep", [(_copy(x), SR)], copy=True)
    assert judged["objective_score"] >= 9, judged["detail"]


@pytest.mark.parametrize("shift", [0.0, 0.25, 0.5])
@pytest.mark.parametrize("jump, score", [(0.0, 10), (0.4, 4), (1.0, 4)])
def test_a_jump_in_mid_wave_reads_in_the_copy_as_in_the_capture(jump, score, shift):
    x = _rapid(jump)
    assert lfo_env.judge_rapid([(x, SR)])["objective_score"] == score
    assert lfo_env.judge_rapid([(_copy(x, shift), SR)], copy=True)["objective_score"] == score


def test_where_in_its_wave_a_key_is_let_go_does_not_count_but_a_jump_there_does():
    x = _rapid()
    # The set fade by itself: at a crest, where the first note is let go, 10 % of the peak in its first sample.
    assert 0.095 < _largest_step(x) < 0.107
    for signal, copy in ((x, False), (_copy(x, 0.3), True)):
        assert lfo_env.jump_beside_the_fade(signal, SR, 8 if copy else 1) < 0.07
        assert lfo_env.judge_rapid([(signal, SR)], copy=copy)["objective_score"] == 10
    # A jump that the fade's own step covered: half a per cent of the peak more than without it, now 3 %.
    covered, held = _rapid(late=0.03), slice(int(0.11 * SR), int(0.15 * SR))
    assert _largest_step(covered) - _largest_step(x) < 0.006
    assert lfo_env.jump_beside_the_fade(covered[held], SR) - lfo_env.jump_beside_the_fade(x[held], SR) > 0.025


@pytest.mark.parametrize("fault", [{"late": 0.2}, {"fades": False}, {"quicker": 2.0}, {"struck": 0.2}], ids=lambda f: next(iter(f)))
def test_a_fault_where_a_key_is_let_go_or_struck_fails(fault):
    broken = _rapid(**fault)
    for signal, copy in ((broken, False), (_copy(broken, 0.3), True)):
        judged = lfo_env.judge_rapid([(signal, SR)], copy=copy)
        assert judged["objective_score"] < 9 and not judged["passed"], judged["detail"]


def test_a_jump_reads_the_same_wherever_the_copys_samples_fall():
    x = _rapid(0.4)
    read = [lfo_env.jump_beside_the_fade(_copy(x, shift), SR, 8) for shift in np.arange(0.0, 1.0, 0.125)]
    assert max(read) - min(read) < 0.02 * max(read)


def test_the_envelope_of_the_copy_is_held_against_the_controls():
    assert lfo_env.judge_adsr([(_copy(_adsr_note()), SR)])["objective_score"] >= 9
    assert lfo_env.judge_adsr([(_copy(_adsr_note(1.15)), SR)])["objective_score"] < 8


def test_a_second_note_without_its_attack_fails_in_the_copy():
    assert lfo_env.judge_retrigger([(_copy(_note()), SR), (_copy(_note()), SR)])["passed"]
    assert not lfo_env.judge_retrigger([(_copy(_note()), SR), (_copy(_note(False)), SR)])["passed"]


def _turned(way_db=18.0, jump=0.0, drop=0.0):
    """A sine of 1047 Hz whose level a knob raises by `way_db`; a jump in mid-wave, or a drop of the level, by a share of it."""
    t = np.arange(int(2.0 * SR)) / SR
    x = 0.3 * 10.0 ** (-way_db * np.clip(1.0 - (t - 0.2) / 1.6, 0.0, 1.0) / 20.0) * np.sin(2 * np.pi * 1046.5 * t)
    at = int(1.5 * SR)
    at += int(np.argmax(np.abs(x[at:at + 46])))
    size = abs(x[at])
    x[at:] *= 1.0 - drop
    x[at:at + 300] -= np.sign(x[at]) * jump * size * np.linspace(1, 0, 300)
    return x


KNOBS = {"2-ResoSweep": lambda takes, copy: macro.judge("2-ResoSweep", takes, copy),
         "3-VolSweep": lambda takes, copy: macro.judge("3-VolSweep", takes, copy),
         "4-ClickFree": vowels.judge_transitions}


@pytest.mark.parametrize("copy", [False, True])
@pytest.mark.parametrize("name", list(KNOBS))
@pytest.mark.parametrize("fault, passes", [({}, True), ({"jump": 0.2}, False), ({"drop": 0.2}, False), ({"way_db": 0.0}, False)])
def test_a_turned_knob_moves_the_level_and_leaves_no_jump(name, fault, passes, copy):
    x = _turned(**fault)
    judged = KNOBS[name]([(_copy(x) if copy else x, SR)], copy)
    assert judged["passed"] == passes, judged["detail"]


@pytest.mark.parametrize("name", list(KNOBS))
@pytest.mark.parametrize("step_db, capture, copy", [(0.015, (9, 10), (9, 10)), (0.04, (8, 8), (9, 10)), (0.3, (0, 5), (5, 5))])
def test_the_recording_allows_a_quarter_of_the_step_the_copy_does(name, step_db, capture, copy):
    # 0.02 dB for a 9, as under a sine of 523 Hz; the copy's floor allows 0.08.
    x = _turned(drop=1.0 - 10.0 ** (-step_db / 20.0))
    got = KNOBS[name]([(x, SR)], False), KNOBS[name]([(_copy(x), SR)], True)
    assert capture[0] <= got[0]["objective_score"] <= capture[1], got[0]["detail"]
    assert copy[0] <= got[1]["objective_score"] <= copy[1], got[1]["detail"]


def _planted(x, at_s, step_db):
    x = x.copy()
    at = int(at_s * SR)
    at += int(np.argmax(np.abs(x[at:at + 46])))
    x[at:] *= 10.0 ** (-step_db / 20.0)
    return x


SWEPT = {"3-Smoothness": lambda takes: lfo_env.judge_smooth(takes, *lfo_env.SMOOTH, copy=True),
         "1-CutoffSweep": lambda takes: macro.judge("1-CutoffSweep", takes, copy=True),
         "4-MatrixLfoCutoff": lambda takes: macro.judge("4-MatrixLfoCutoff", takes, copy=True),
         **{name: (lambda takes, rule=rule: rule(takes, True)) for name, rule in KNOBS.items()}}


@pytest.mark.parametrize("name", list(SWEPT))
def test_a_step_planted_in_the_part_that_is_read_is_red_in_the_copy(name):
    x = _turned()
    at_s = 1.5
    # It lies in the part that is read: less than 12 dB under the loudest.
    level = np.abs(x[int(at_s * SR):int(at_s * SR) + 46]).max() / np.abs(x).max()
    assert level > 10.0 ** (-lfo_env.STEPS_DOWN_TO_DB / 20.0)
    clean = SWEPT[name]([(_copy(x), SR)])
    planted = SWEPT[name]([(_copy(_planted(x, at_s, 0.3)), SR)])
    assert clean["objective_score"] >= 9, clean["detail"]
    assert not planted["passed"], planted["detail"]


def test_a_copy_of_which_nothing_can_be_read_was_not_measured(monkeypatch):
    monkeypatch.setattr(lfo_env, "step_in_copy", lambda sig, sr: (0.0, 0.0))
    for judged in (SWEPT[name]([(_copy(_turned()), SR)]) for name in SWEPT):
        assert judged["objective_score"] == 0 and "not measured" in judged["detail"]


@pytest.mark.parametrize("name", ["2-ResoSweep", "3-VolSweep"])
def test_a_knob_that_hardly_does_anything_did_not_arrive(name):
    x = _turned(way_db=4.0)
    assert not macro.judge(name, [(x, SR)])["passed"] and not macro.judge(name, [(_copy(x), SR)], copy=True)["passed"]


@pytest.mark.parametrize("copy", [False, True])
@pytest.mark.parametrize("name", list(KNOBS))
def test_silence_is_no_turned_knob_without_a_step(name, copy):
    assert KNOBS[name]([(np.zeros(2 * SR), SR)], copy)["objective_score"] == 0


def test_a_vowel_is_told_in_the_copy_as_in_the_capture():
    from audio_ears.tests.test_vocoder_formant_suite import vowel
    # Five vowels by their first two formants; then five times the A.
    table = {"A": (730, 1090), "E": (530, 1840), "I": (270, 2290), "O": (570, 840), "U": (300, 870)}
    takes = [0.05 * vowel(table[v], (2.0, 1.2), seed=k) for k, v in enumerate(vowels.VOWELS)]
    assert vowels.judge_vowels([(_copy(x), SR) for x in takes])["objective_score"] == 10
    stuck = [(_copy(takes[0]), SR)] * 5
    assert vowels.judge_vowels(stuck)["objective_score"] < 9


SUITES = [lfo_env, macro, vowels]


@pytest.mark.parametrize("suite", SUITES)
def test_every_test_of_the_suite_has_a_verdict_on_its_copy(suite, monkeypatch):
    results = [{"name": name, "objective_score": 10} for name in suite.get_result_recording_map()]
    monkeypatch.setattr(capture, "load_ur22_segment", lambda name, calibration=None: None)
    suite.score_ur22_semantic(results, {})
    # A copy that is not there is 0 and named, never the capture's score.
    for result in results:
        assert result["ur22_score"] == 0.0 and result["ur22_semantic"]
        assert suite.get_result_recording_map()[result["name"]][0] in result["ur22_detail"]


def test_the_lower_of_the_verdict_and_the_comparison_stands(monkeypatch):
    x = _wobbled()
    monkeypatch.setattr(capture, "load_ur22_segment", lambda name, calibration=None: (_copy(x), _copy(x), SR))
    result = {"name": "3-Smoothness", "objective_score": 10, "ur22_verify_score": 6.0}
    lfo_env.score_ur22_semantic([result], {})
    assert result["ur22_score"] == 6.0


@pytest.mark.parametrize("what, take", [
    ("silent", np.zeros(2 * SR)),
    ("silent", np.random.default_rng(1).standard_normal(2 * SR) * 1e-5),
    ("0.05 s long", 0.1 * np.sin(np.arange(int(0.05 * SR)))),
    ("0.00 s long", np.zeros(0)),
])
@pytest.mark.parametrize("suite", SUITES)
def test_a_silent_or_short_copy_passes_no_test(suite, what, take, monkeypatch):
    # A rule that looks for a fault (no harsh peaks, no step) finds none in silence.
    results = [{"name": name, "objective_score": 10} for name in suite.get_result_recording_map()]
    monkeypatch.setattr(capture, "load_ur22_segment", lambda name, calibration=None: (take, take, SR))
    suite.score_ur22_semantic(results, {})
    for result in results:
        assert result["ur22_score"] == 0.0 and what in result["ur22_detail"] and "not measured" in result["ur22_detail"], result


def test_one_silent_copy_among_several_is_enough(monkeypatch):
    takes = {name: _note() for name in lfo_env.RECORDINGS["2-Retrigger"]}
    monkeypatch.setattr(capture, "load_ur22_segment", lambda name, calibration=None: (takes[name], takes[name], SR))
    result = {"name": "2-Retrigger", "objective_score": 10}
    lfo_env.score_ur22_semantic([result], {})
    assert result["ur22_score"] == 10.0, result["ur22_detail"]
    takes["env_retrig_2"] = np.zeros(SR)
    lfo_env.score_ur22_semantic([result], {})
    assert result["ur22_score"] == 0.0 and "env_retrig_2 silent" in result["ur22_detail"]


@pytest.mark.parametrize("verify, own, passes", [(10.0, 5.0, False), (5.0, 10.0, False), (10.0, 9.0, True), (10.0, None, True), (None, 5.0, False)])
def test_gate_d_reads_the_suites_own_verdict_on_the_copy(verify, own, passes):
    from audio_ears.core.gates import evaluate_gate_d
    result = {"name": "t", "suite": "s", "gate": "quality", "objective_score": 10, "passed": True,
              "ur22_verify_score": verify, "ur22_score": own, "ur22_detail": "a step of 0.3 dB"}
    gate = evaluate_gate_d({"ur22_noise_floor_db": -90.0}, [], [result])
    assert gate.passed is passes, gate.summary
    if own == 5.0:
        assert "a step of 0.3 dB" in next(t for t in gate.tests if t.get("judges") == "t")["detail"]
