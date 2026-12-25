"""The wavetable takes whose sound is known before, on takes computed as the engine plays them: a table of the user's, an import, the position on its way."""
import functools
import json
import re

import numpy as np
import pytest

from scipy.signal import lfilter

from audio_ears.analyzers import wt_way
from audio_ears.analyzers.wt_takes import read_course
from audio_ears.core import wav_import
from audio_ears.core.checks import LEAD_STEP_S
from audio_ears.core.take_events import MOVED_S
from audio_ears.suites.osc_analyzers import analyze_osc_recording
from audio_ears.suites.osc_test_registry import RECORDINGS, WT_COURSE_AT_S, WT_CUSTOM_SERIES, WT_IMPORT_SERIES
from audio_ears.suites.oscillators import _build_context
from audio_ears.suites.wt_morph import model_at

SR, HZ, PARTIALS = 48000, 110.0, 60
STRUCK_S = 0.15
SERIES = {"osc_wt_custom": WT_CUSTOM_SERIES, "osc_wt_import": WT_IMPORT_SERIES}
COURSES = ["osc_wt_morph_slow", "osc_wt_morph_fast"]


ROUNDED = 0.007  # cent: a phase in 32 bits that takes the step of 110 Hz at 48 kHz 2 s long runs 0.00044 Hz fast


def pitched(cents):
    return HZ * 2.0 ** (cents / 1200.0)


def additive(sizes, seconds, cents=0.0):
    """Partial k at sizes[k] (a number, or one for each sample), struck at 0.15 s."""
    t = np.arange(int(seconds * SR)) / SR - STRUCK_S
    x = sum(size * np.sin(2 * np.pi * k * pitched(cents) * t) for k, size in enumerate(sizes) if k and k * HZ < SR / 2)
    return 0.2 * np.clip(t / 0.005, 0.0, 1.0) * x


@functools.cache
def way():
    """The partials at 301 positions through the factory table."""
    grid = np.linspace(0.0, 1.0, 301)
    return grid, np.array([model_at("travel", float(p))[:PARTIALS + 1] for p in grid])


def course(name, late_s=0.0, moves=True, wrong=None, cents=0.0):
    """The factory table led from 0 to 1 as the take asks for it, `late_s` behind; `wrong`: a partial 10 % of the level too strong half way."""
    seconds = RECORDINGS[name].wanted["course"][1]
    length = RECORDINGS[name].dur
    t = np.arange(int(length * SR)) / SR - STRUCK_S - WT_COURSE_AT_S - late_s
    at = np.clip(t / seconds, 0.0, 1.0) if moves else np.zeros(len(t))
    grid, model = way()
    model = model.copy()
    if wrong is not None:
        there = (grid > 0.3) & (grid < 0.7)
        model[there, wrong] += 0.1 * np.sqrt(np.sum(model[there] ** 2, axis=1))
    return additive([np.interp(at, grid, model[:, k]) for k in range(model.shape[1])], length, cents)


@functools.cache
def played(late_s=0.013, glide=True, cents=0.0):
    """The slow way as the engine plays it: the position set every 25 ms from outside, gliding in 20 ms, read from frame to frame, `late_s` behind."""
    seconds, t = RECORDINGS["osc_wt_morph_slow"].wanted["course"][1], np.arange(int(RECORDINGS["osc_wt_morph_slow"].dur * SR)) / SR
    since = t - STRUCK_S - WT_COURSE_AT_S - late_s
    at = np.clip(np.floor(np.maximum(since, 0.0) / LEAD_STEP_S) * LEAD_STEP_S / seconds, 0.0, 1.0)
    if glide:
        a = np.exp(-1.0 / (0.02 * SR))
        at = lfilter([1 - a], [1, -a], at)
    wave = wt_way._read(wt_way.waves(wt_way.way_table()[:, :129]), at, pitched(cents) * (t - STRUCK_S))[0]
    return 0.2 * np.clip((t - STRUCK_S) / 0.005, 0.0, 1.0) * wave


def judged(name, x):
    return analyze_osc_recording(name, x, SR, RECORDINGS[name].group, **_build_context(name))


@pytest.mark.parametrize("name", SERIES)
def test_the_series_that_was_set_passes(name):
    result = judged(name, additive([0.0, *SERIES[name]], RECORDINGS[name].dur))
    assert result["score"] == 10.0, result["detail"]


@pytest.mark.parametrize("name", SERIES)
def test_the_factory_table_in_its_place_fails(name):
    # What a take gets whose table was never switched over: position 0 of the factory table, a sine.
    assert judged(name, additive(model_at("travel", 0.0)[:PARTIALS + 1], RECORDINGS[name].dur))["score"] < 9.0


@pytest.mark.parametrize("name", SERIES)
def test_one_partial_of_the_series_off_by_a_tenth_of_the_level_fails(name):
    series = [0.0, *SERIES[name]]
    series[4] += 0.1 * float(np.sqrt(np.sum(np.square(series))))
    assert judged(name, additive(series, RECORDINGS[name].dur))["score"] < 9.0


@pytest.mark.parametrize("name", COURSES)
@pytest.mark.parametrize("late_s", [0.0, 0.009, 0.018, 0.02, 0.04])
def test_the_position_on_its_way_passes_also_when_it_comes_a_little_late(name, late_s):
    # On the slow way the whole wave is held against the take: it has to be the engine's, phases and all.
    result = judged(name, played(late_s) if name == "osc_wt_morph_slow" else course(name, late_s))
    assert result["score"] >= 9.0, result["detail"]


@pytest.mark.parametrize("name", COURSES)
def test_a_take_that_begins_as_late_as_it_may_reads_the_same(name):
    x = played() if name == "osc_wt_morph_slow" else course(name)
    late = np.concatenate([np.zeros(int(MOVED_S * SR)), x])[:len(x)]
    on_time, moved = judged(name, x), judged(name, late)
    assert on_time["score"] >= 9.0 and moved["score"] == pytest.approx(on_time["score"], abs=0.2), moved["detail"]


@pytest.mark.parametrize("name", COURSES)
def test_a_take_that_ends_before_its_way_is_read_is_no_measurement(name):
    x = course(name)
    seconds = RECORDINGS[name].wanted["course"][1]
    with pytest.raises(ValueError, match="the take ends at"):
        read_course(x[:int((STRUCK_S + WT_COURSE_AT_S + seconds + 0.1) * SR)], SR, HZ, STRUCK_S, WT_COURSE_AT_S, seconds)


@pytest.mark.parametrize("name", COURSES)
def test_a_position_that_stands_fails(name):
    assert judged(name, course(name, moves=False))["score"] < 9.0


@pytest.mark.parametrize("cents", [0.0, ROUNDED])
def test_a_partial_too_strong_on_the_way_fails(cents):
    result = judged("osc_wt_morph_slow", course("osc_wt_morph_slow", wrong=5, cents=cents))
    assert result["score"] < 9.0 and "partials on the way" in result["detail"], result["detail"]


def test_a_position_a_tenth_of_a_second_behind_fails():
    # Between the key frames that is 5 % of the way: more than the time of the take leaves open.
    assert judged("osc_wt_morph_slow", course("osc_wt_morph_slow", late_s=0.15))["score"] < 9.0


def pitch_off(result):
    return next(r["measured"] for r in result["readings"] if r["what"] == "the pitch off the note")


@pytest.mark.parametrize("cents", [0.0, ROUNDED, -ROUNDED])
def test_the_way_as_the_engine_plays_it_passes_also_with_a_phase_in_32_bits(cents):
    result = judged("osc_wt_morph_slow", played(cents=cents))
    assert result["score"] == 10.0, result["detail"]
    assert pitch_off(result) == pytest.approx(cents, abs=0.0002)


@pytest.mark.parametrize("cents", [0.05, -0.05])
def test_a_pitch_further_off_than_that_rounding_fails_and_is_named(cents):
    result = judged("osc_wt_morph_slow", played(cents=cents))
    assert result["score"] < 9.0, result["detail"]
    assert pitch_off(result) == pytest.approx(cents, rel=0.1)


# In the middle between two key frames, at a key frame, and near the ends.
@pytest.mark.parametrize("place", [0.03, 1 / 6, 1 / 3, 0.45, 2 / 3, 0.97])
@pytest.mark.parametrize("cents", [0.0, ROUNDED])
def test_a_jump_of_a_hundredth_of_the_peak_fails_wherever_it_lies(place, cents):
    x = played(cents=cents).copy()
    at = int((STRUCK_S + WT_COURSE_AT_S + place * 2.0) * SR)
    x[at:at + 200] += 0.01 * np.max(np.abs(x)) * np.exp(-np.arange(200) / 40.0)
    result = judged("osc_wt_morph_slow", x)
    assert result["score"] < 9.0 and "not the wave on its way" in result["detail"], result["detail"]


@pytest.mark.parametrize("key", [64, 128])
@pytest.mark.parametrize("side", [-1, 1])
def test_a_place_on_the_wrong_side_of_a_key_frame_finds_back(key, side):
    """The fit left one moment a tenth of a frame on the other side of a key frame, and that was the largest rest of the take."""
    table, step = wt_way.waves(wt_way.way_table()[:, :129]), wt_way.KNOT_S * SR
    frames, knots = len(table) - 1, 61
    true = (key + side * 0.06 + 0.12 * (np.arange(knots) - knots // 2)) / frames
    seat = np.arange(int((knots - 1) * step)) / step
    phase = HZ * np.arange(len(seat)) / SR
    x = wt_way._read(table, np.interp(seat, np.arange(knots), true), phase)[0]
    wrong = true.copy()
    wrong[knots // 2] = (key - side * 0.08) / frames
    found = wt_way._over_the_bend(x, table, phase, wrong, step)
    assert np.max(np.abs(found - true)) * frames < 0.05, (found - true)[knots // 2 - 2:knots // 2 + 3] * frames


@pytest.mark.parametrize("cents", [0.0, ROUNDED])
def test_a_position_that_goes_in_steps_fails(cents):
    result = judged("osc_wt_morph_slow", played(glide=False, cents=cents))
    assert result["score"] < 9.0 and "not the wave on its way" in result["detail"], result["detail"]


@pytest.mark.parametrize("name", [*SERIES, *COURSES])
def test_silence_is_no_take(name):
    assert judged(name, np.zeros(int(RECORDINGS[name].dur * SR)))["score"] < 5.0


def the_file(tmp_path):
    wav_import.write_wav(tmp_path / "t.wav", WT_IMPORT_SERIES)
    return tmp_path / "t.wav"


def test_the_import_of_the_ui_gives_back_the_series_of_the_file(tmp_path):
    """With a Node by the code of the UI itself, and what is kept for a machine without one is what that reads."""
    assert wav_import.why_not() is None and RECORDINGS["osc_wt_import"].not_built is None
    got = wav_import.read_as_the_ui_does(the_file(tmp_path))
    assert np.allclose(got, np.pad(WT_IMPORT_SERIES, (0, 32 - len(WT_IMPORT_SERIES))), atol=1e-4), json.dumps(got)
    assert got == json.loads(wav_import.READ.read_text())["series"]


def test_without_a_node_what_was_read_before_counts_for_this_reader_and_this_file_only(tmp_path, monkeypatch):
    monkeypatch.setattr(wav_import, "node", lambda: None)
    path = the_file(tmp_path)
    assert wav_import.why_not() is None
    assert wav_import.read_as_the_ui_does(path) == json.loads(wav_import.READ.read_text())["series"]
    path.write_bytes(path.read_bytes()[:-1] + b"\1")
    with pytest.raises(RuntimeError, match="not run on this file"):
        wav_import.read_as_the_ui_does(path)
    # One character of the reader is another.
    other = tmp_path / "wav.ts"
    other.write_text(wav_import.READER.read_text().replace("32768", "32769", 1))
    assert other.read_bytes() != wav_import.READER.read_bytes()
    monkeypatch.setattr(wav_import, "READER", other)
    assert "another version" in wav_import.why_not()
    with pytest.raises(RuntimeError, match="not run on this file"):
        wav_import.read_as_the_ui_does(the_file(tmp_path))


def test_no_program_is_started_to_load_the_suite(monkeypatch):
    def asked():
        raise AssertionError("asked for Node, though what is kept is of this reader")
    monkeypatch.setattr(wav_import, "node", asked)
    assert wav_import.why_not() is None


def test_without_a_node_and_without_the_reader_the_take_says_so_and_the_suite_loads(monkeypatch):
    monkeypatch.setattr(wav_import, "node", lambda: None)
    monkeypatch.setattr(wav_import, "READER", wav_import.ROOT / "ui" / "gone.ts")
    assert "ui/gone.ts is not here" in wav_import.why_not()


def test_a_node_that_is_not_where_it_is_said_to_be_is_none(monkeypatch, tmp_path):
    monkeypatch.setenv("WORLDSYNTH_NODE", str(tmp_path / "node"))
    assert wav_import.node() is None


SIGNED = [0.4, -0.3, 0.0, 0.2, 0.0, 0.1]  # the takes have no partial that swings the other way round: the sign is asked for here


def signs_kept(tmp_path) -> bool:
    wav_import.write_wav(tmp_path / "signed.wav", SIGNED)
    return np.allclose(wav_import.read_as_the_ui_does(tmp_path / "signed.wav"), np.pad(SIGNED, (0, 32 - len(SIGNED))), atol=1e-4)


def test_the_import_keeps_the_way_a_partial_swings_and_one_that_loses_it_fails(tmp_path, monkeypatch):
    assert signs_kept(tmp_path)
    text = wav_import.READER.read_text()
    assert text.count("(sine < 0 ? -1 : 1)") == 1
    (tmp_path / "wav.ts").write_text(text.replace("(sine < 0 ? -1 : 1)", "1"))
    monkeypatch.setattr(wav_import, "READER", tmp_path / "wav.ts")
    assert not signs_kept(tmp_path)


def test_the_file_is_read_at_the_size_the_editor_reads_it_at():
    lib = wav_import.ROOT / "ui" / "src" / "lib"
    editor = (lib / "components" / "WavetableEditor.svelte").read_text()
    assert re.findall(r"const SAMPLES = (\d+);", editor) == [str(wav_import.SAMPLES)]
    assert re.findall(r"WT_USER_HARMONICS = (\d+);", (lib / "params" / "engine.ts").read_text()) == [str(wav_import.PARTIALS)]
    assert "firstCycle(wav, SAMPLES)" in editor and "sineSeries(wave, WT_USER_HARMONICS)" in editor


def test_the_log_says_whether_the_file_was_read_now_or_before(monkeypatch):
    reader = wav_import._sha256(wav_import.READER)[:12]
    assert wav_import.read_by().startswith("read now") and reader in wav_import.read_by()
    monkeypatch.setattr(wav_import, "node", lambda: None)
    assert wav_import.read_by().startswith("no Node here") and reader in wav_import.read_by()
