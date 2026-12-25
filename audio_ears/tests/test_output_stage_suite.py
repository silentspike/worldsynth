"""The judgements of the output stage suite on recordings made up of what the stage should and should not do.

Each check is judged on takes written as the engine writes them: once as
the code's model of the stage says the stage sounds (it has to pass), once
as a stage that is wrong in the way the check is there for (it has to fail).
"""
import numpy as np
import pytest

from audio_ears.analyzers.objective import output_stage_model as model
from audio_ears.core import capture
from audio_ears.core.checks import INTERNAL, Takes
from audio_ears.core.reading import judge
from audio_ears.suites import output_stage as suite

SR = 48000
TAKE_S = 1.5  # what a take of 1.2 s holds (the engine records 0.3 s more)
REF = 0.3     # the level of every reference take (linear, at the suite's REF_VOLUME)


@pytest.fixture
def takes(tmp_path, monkeypatch):
    """Recordings land in a directory of the test; `write(name, left, right=None)` makes one."""
    monkeypatch.setattr(capture, "WAV_DIR", tmp_path)

    def write(name, left, right=None):
        right = left if right is None else right
        np.stack([left, right], axis=1).astype(np.float32).tofile(str(tmp_path / f"{name}.f32raw"))

    return write


def _t(seconds=TAKE_S):
    return np.arange(int(seconds * SR)) / SR


def _sine(hz, amplitude=REF, seconds=TAKE_S):
    return amplitude * np.sin(2 * np.pi * hz * _t(seconds))


def _saw(hz, seconds=TAKE_S):
    t = _t(seconds)
    k = np.arange(1, int(20000 // hz) + 1)
    return sum((-1) ** (n + 1) * np.sin(2 * np.pi * n * hz * t) / n for n in k) * 2 / np.pi


def _through_stage(amplitude, hz, seconds=TAKE_S):
    """A steady sine through the code's model of the stage; the limiter holds its peak at the limit (over a
    take the highest sample of a tone not locked to the rate is the peak of its wave)."""
    tone = model.stage_tone(amplitude, hz)
    t = _t(seconds)
    y = np.zeros(len(t))
    for k, c in zip(tone["harmonics"], tone["phasors"]):
        y += abs(c) * np.sin(k * 2 * np.pi * hz * t + np.angle(c))
    return y * min(1.0, model.LIMIT / np.abs(y).max())


def _hard_clip(amplitude, hz, seconds=TAKE_S):
    return np.clip(_sine(hz, amplitude, seconds), -model.LIMIT, model.LIMIT)


def _score(name, readings):
    return judge(name, "quality", readings)["objective_score"]


def test_every_check_names_its_recordings():
    names = suite.get_result_recording_map()
    assert set(names) == {check.name for check in suite.CHECKS}
    assert names["5-Release"] == ["os_release_ref", "os_release"]
    assert len(names["1-Curve"]) == 2 + 2 * len(suite.CURVE_DRIVES)


def _curve_takes(write, stage):
    for note, key in suite.CURVE_TONES:
        hz = suite.note_hz(note)
        write(f"os_curve_{key}_ref", _sine(hz))
        for i, drive in enumerate(suite.CURVE_DRIVES):
            write(suite._curve_name(key, i), stage(drive, hz))


def test_the_curve_passes_the_stage_of_the_code(takes):
    _curve_takes(takes, _through_stage)
    readings = suite.judge_curve(Takes(INTERNAL))
    assert _score("1-Curve", readings) >= 9.0, [r.text() for r in readings if r.score < 9.0]


def test_the_curve_fails_a_hard_clipper(takes):
    # Bounded at 0.985 as well, but the level is the clipper's, not the curve's.
    _curve_takes(takes, _hard_clip)
    assert _score("1-Curve", suite.judge_curve(Takes(INTERNAL))) < 9.0


def _under_takes(write, colour_db=None):
    for note, key, wave in suite.UNDER:
        hz = suite.note_hz(note)
        shape = _saw(hz) if wave == suite.WAVE_SAW else np.sin(2 * np.pi * hz * _t())
        shape = shape / np.abs(shape).max()
        write(f"os_under_{key}_ref", REF * shape)
        under = suite.UNDER_PEAK * shape
        if colour_db is not None and key == "a3":
            under = under + 10 ** (colour_db / 20) * suite.UNDER_PEAK * np.sin(2 * np.pi * 3 * hz * _t())
        write(f"os_under_{key}", under)


def test_under_the_knee_a_stage_that_is_not_there_passes(takes):
    _under_takes(takes)
    readings = suite.judge_under(Takes(INTERNAL))
    assert _score("2-UnderKnee", readings) >= 9.0, [r.text() for r in readings if r.score < 9.0]


def test_under_the_knee_a_third_partial_60_db_down_is_found(takes):
    _under_takes(takes, colour_db=-60.0)
    assert _score("2-UnderKnee", suite.judge_under(Takes(INTERNAL))) < 9.0


def _harmonic_takes(write, stage):
    for note, key in suite.HARMONIC_TONES:
        hz = suite.note_hz(note)
        write(f"os_harm_{key}_ref", _sine(hz))
        for db in suite.HARMONIC_DRIVES_DB:
            write(suite._harmonic_name(key, db), stage(10 ** (db / 20), hz))


def test_the_partials_pass_the_stage_of_the_code(takes):
    _harmonic_takes(takes, _through_stage)
    readings = suite.judge_harmonics(Takes(INTERNAL))
    assert _score("3-Harmonics", readings) >= 9.0, [r.text() for r in readings if r.score < 9.0]


def _through_stage_of_before(amplitude, hz, seconds=TAKE_S):
    """The stage with the mean over one step and one lift of 0.13367 behind the curve for all of it: the third
    partial of a C8 0.08 to 0.11 dB over the curve's."""
    tone = model.ideal_tone(amplitude * np.sinc(hz / 192000.0) ** 2, hz)
    t = _t(seconds)
    y = np.zeros(len(t))
    for k, b in zip(tone["harmonics"], model.curve_partials(amplitude * np.sinc(hz / 192000.0) ** 2)[tone["harmonics"]]):
        w = 2 * np.pi * k * hz / 192000.0
        y += b * np.sinc(k * hz / 192000.0) * (1 + 2 * 0.13367 * (1 - np.cos(w))) * np.sin(k * 2 * np.pi * hz * t)
    return y * min(1.0, model.LIMIT / np.abs(y).max())


def test_the_partials_of_the_stage_of_before_are_not_the_curves(takes):
    # The target had the same lift in it and gave this stage full marks.
    _harmonic_takes(takes, _through_stage_of_before)
    readings = suite.judge_harmonics(Takes(INTERNAL))
    off = [r for r in readings if "THD" in r.text() and r.score < 10.0]
    assert off and all("4186" in r.text() for r in off), [r.text() for r in readings]
    assert min(r.score for r in off) < 9.0


def test_the_partials_fail_a_hard_clipper_at_the_sample_rate(takes):
    # Its partials are not the curve's, and those above half the rate fold back.
    _harmonic_takes(takes, _hard_clip)
    assert _score("3-Harmonics", suite.judge_harmonics(Takes(INTERNAL))) < 9.0


def test_the_true_peak_passes_a_low_tone_at_the_limit_and_fails_one_that_peaks_between_samples(takes):
    for key, _note, _wave in suite.TRUE_PEAK:
        takes(f"os_tp_{key}", _sine(997.0, model.LIMIT))
    assert _score("4-TruePeak", suite.judge_true_peak(Takes(INTERNAL))) >= 9.0
    # Every sample at the limit, the wave between them 3 dB over it.
    n = np.arange(int(TAKE_S * SR))
    for key, _note, _wave in suite.TRUE_PEAK:
        takes(f"os_tp_{key}", model.LIMIT / np.sin(np.pi / 4) * np.sin(np.pi * n / 2 + np.pi / 4))
    assert _score("4-TruePeak", suite.judge_true_peak(Takes(INTERNAL))) < 9.0


def _release_takes(write, hold_s):
    hz = suite.note_hz(suite.RELEASE_NOTE)
    write("os_release_ref", _sine(hz))
    level = model.drop_envelope(suite.RELEASE_TOP, suite.RELEASE_LOW, hz, before_s=0.35, after_s=0.95, hold_s=hold_s)
    write("os_release", level * np.sin(2 * np.pi * hz * np.arange(len(level)) / SR))


def test_the_release_passes_the_limiter_of_the_code(takes):
    _release_takes(takes, model.HOLD_S)
    readings = suite.judge_release(Takes(INTERNAL))
    assert _score("5-Release", readings) >= 9.0, [r.text() for r in readings if r.score < 9.0]


def test_the_release_fails_a_limiter_without_a_hold(takes):
    _release_takes(takes, 0.0)
    assert _score("5-Release", suite.judge_release(Takes(INTERNAL))) < 9.0


def _in_and_out(hz, high, late, step_db=None, seconds=2.0):
    """Under the knee, over it from 0.3 s to 0.8 s; the stage fades in over the signal as it is, and out half a second later."""
    t = _t(seconds)
    up = np.clip((t - 0.3) / 0.02, 0.0, 1.0)
    down = np.clip((t - 0.8) / 0.005, 0.0, 1.0)
    level = suite.FADE_LOW + (high - suite.FADE_LOW) * (up * up * (3 - 2 * up)) * (1 - down * down * (3 - 2 * down))
    direct = level * np.sin(2 * np.pi * hz * t)
    g = complex(model.stage_response(hz)) if late else 1.0
    stage = level * abs(g) * np.sin(2 * np.pi * hz * t + np.angle(g))
    over = np.nonzero(np.abs(direct) > model.KNEE)[0]
    came, leaves = int(over[0]), int(over[-1]) + int(model.STAY_S * SR)
    through = np.zeros(len(t))
    through[came:leaves] = model.fade_through(leaves - came)
    through[leaves:] = model.fade_through(len(t) - leaves, entering=False)
    out = direct + through * (stage - direct)
    if step_db is not None:
        out[came:] += 10 ** (step_db / 20) * high
    return out


def _fade_takes(write, late):
    for note, key in suite.FADE_TONES:
        hz = suite.note_hz(note)
        write(f"os_fade_{key}_ref", _sine(hz))
        write(f"os_fade_{key}", _in_and_out(hz, suite.FADE_HIGH, late))


def test_a_stage_that_fades_in_without_being_late_keeps_the_level(takes):
    _fade_takes(takes, late=False)
    readings = suite.judge_fade(Takes(INTERNAL))
    assert _score("6-FadeComb", readings) >= 9.0, [r.text() for r in readings if r.score < 9.0]


def test_a_stage_that_fades_in_late_dips_the_tone(takes):
    # The suspected comb: at C7 2.6 dB, at C#8 next to the notch nearly all of it.
    _fade_takes(takes, late=True)
    readings = suite.judge_fade(Takes(INTERNAL))
    dips = [r for r in readings if "deepest dip" in r.what]
    measured = sorted(r.measured for r in dips)
    # The tones dip by more than a 9 allows (0.5 dB), the one next to the
    # notch nearly to nothing. (Not every reading: in the model one of the
    # four crossings shows 0.004 dB, as one did on the appliance.)
    assert len(dips) == 4 and sum(m > 0.5 for m in measured) >= 2, measured
    assert measured[-1] > 15.0, measured
    assert _score("6-FadeComb", readings) < 9.0


def test_the_stage_coming_and_going_without_a_step_passes_and_with_one_fails(takes):
    hz = suite.note_hz(suite.STEP_NOTE)
    takes("os_step", _in_and_out(hz, suite.STEP_HIGH, late=True))
    assert _score("7-InOutStep", suite.judge_step(Takes(INTERNAL))) >= 9.0
    takes("os_step", _in_and_out(hz, suite.STEP_HIGH, late=True, step_db=-40.0))
    assert _score("7-InOutStep", suite.judge_step(Takes(INTERNAL))) < 9.0
