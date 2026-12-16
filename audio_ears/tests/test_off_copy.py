"""A held note on stairs over the loop: what the converters do to its edges is no fault, a step or a wrong sample of 1 % is one."""
import numpy as np
import pytest

from audio_ears.analyzers.off_copy import off_copy
from audio_ears.analyzers.off_course import off_stairs
from audio_ears.core import capture, path_scoring
from audio_ears.suites import oscillators
from audio_ears.suites.osc_analyzers import STEP_LIMIT
from audio_ears.tests.test_off_course import saw

SR = 48000
SIDES = ("left", "right")
NAME = "osc_quantize_click"
STAIRS, HZ = (oscillators._build_context(NAME)[key] for key in ("held_stairs", "held_hz"))
STAIR = np.floor((HZ * np.arange(int(2.3 * SR)) / SR + 0.137) % 1.0 * STAIRS)
TAKE = 0.17 * (1.0 - 2.0 * STAIR / STAIRS)
GAIN = 10.0 ** (-5.0 / 20.0)
ONE = 0.01 * np.max(np.abs(TAKE))
EDGES = np.flatnonzero(np.diff(STAIR)) + 1
EDGE = int(EDGES[EDGES > 60000][0])
# A stair of four samples: the second of them.
MIDDLE = int(next(a for a, b in zip(EDGES[:-1], EDGES[1:]) if a > 60000 and b - a == 4)) + 1


def over_loop(x, late=0.0, lowest_hz=2.0):
    """Converters: a level, a delay of a part of a sample, a band limit, a coupling, and the noise of the UR22 (-99 dBFS)."""
    size = 2 * len(x)
    spectrum, hz = np.fft.rfft(x, size), np.fft.rfftfreq(size, 1 / SR)
    response = np.exp(-2j * np.pi * hz * late / SR) * np.clip((24000.0 - hz) / 2000.0, 0.0, 1.0) ** 0.5
    response *= 1j * hz / (1j * hz + lowest_hz)
    return GAIN * np.fft.irfft(spectrum * response, size)[:len(x)] + np.random.default_rng(5).normal(0.0, 10.0 ** (-99 / 20), len(x))


@pytest.mark.parametrize("late", [0.0, 0.1, 0.3, 0.5, 0.7, 0.9, 5.4, -3.3])
def test_a_clean_copy_reads_at_most_half_the_limit(late):
    copy = over_loop(TAKE, late)
    assert off_stairs(copy, SR, HZ, STAIRS)["worst"] > 10 * STEP_LIMIT  # the edges, which the converters round
    assert off_copy(copy[14400:], TAKE[14400:], SR)["worst"] <= STEP_LIMIT / 2


@pytest.mark.parametrize("by", [ONE, -ONE])
@pytest.mark.parametrize("at", [MIDDLE, EDGE], ids=["middle", "edge"])
@pytest.mark.parametrize("lasting", [True, False], ids=["step", "sample"])
@pytest.mark.parametrize("before_converter", [True, False], ids=["sent", "received"])
def test_one_percent_in_the_copy_alone_is_found(by, at, lasting, before_converter):
    fault = np.zeros(len(TAKE))
    fault[at:None if lasting else at + 1] = by
    copy = over_loop(TAKE + fault, 0.5) if before_converter else over_loop(TAKE, 0.5) + GAIN * fault
    found = off_copy(copy, TAKE, SR)
    # A step stands out from its first sample on for as long as the stretch it is told from.
    assert found["worst"] > 1.2 * STEP_LIMIT and -0.0005 < found["at_s"] - at / SR < (0.0025 if lasting else 0.0005), found


def test_a_lost_sample_and_a_gap_are_found():
    copy = over_loop(TAKE)
    assert off_copy(np.delete(copy, 60000), TAKE, SR)["worst"] > 0.1
    copy[60000:60048] = 0.0
    assert off_copy(copy, TAKE, SR)["worst"] > 0.1


@pytest.mark.parametrize("wrong", [0.0, np.nan, np.inf])
def test_nothing_and_what_is_no_number_are_no_clean_copy(wrong):
    for copy, take in ((TAKE * wrong, TAKE), (TAKE, TAKE * wrong), (TAKE[:SR // 3], TAKE)):
        assert off_copy(copy, take, SR)["worst"] == float("inf")


def judged(folder, monkeypatch, take, copy, name=NAME):
    """The take and its copy in a session of the loop, judged as a run judges them. One channel stands for both."""
    take, copy = (x if x is None or x.ndim == 2 else np.column_stack([x, x]) for x in (take, copy))
    monkeypatch.setattr(capture, "WAV_DIR", folder)
    monkeypatch.setattr(path_scoring, "WAV_DIR", folder)
    monkeypatch.setattr(oscillators, "WAV_DIR", folder)
    if take is not None:
        take.astype("<f4").tofile(folder / f"{name}.f32raw")
    before = SR // 2
    session = np.concatenate([np.zeros((before, 2)), copy, np.zeros((SR, 2))])
    whole = np.round(session * (2 ** 23 - 1)).astype("<i4").ravel()
    whole.view(np.uint8).reshape(-1, 4)[:, :3].tofile(folder / "_ur22_session.raw")
    (folder / f"{name}.ur22").write_text(f"{before * 6},{(before + len(copy)) * 6}")
    cal = {"ur22_ref_db": -20.0, "gain_offset_db": -5.0, "ur22_level_offset": -5.0, "ur22_noise_floor_db": -99.0}
    takes = [{"name": name}]
    oscillators._add_ur22_scores(takes, cal)
    return takes[0]["ur22_score"], takes[0]["ur22_detail"]


def test_a_run_passes_the_clean_copy_and_fails_a_fault_on_either_side(tmp_path, monkeypatch):
    score, detail = judged(tmp_path, monkeypatch, TAKE, over_loop(TAKE, 0.4))
    assert score == 10, detail
    fault = np.zeros(len(TAKE))
    fault[MIDDLE] = ONE
    score, detail = judged(tmp_path, monkeypatch, TAKE, over_loop(TAKE, 0.4) + GAIN * fault)
    assert score <= 8, detail
    # In the sound of the engine: the copy holds it as the capture does, and the stairs of the capture tell.
    score, detail = judged(tmp_path, monkeypatch, TAKE + fault, over_loop(TAKE + fault, 0.4))
    assert score <= 8, detail


@pytest.mark.parametrize("side", [0, 1], ids=["left", "right"])
def test_a_fault_on_one_side_of_the_copy_fails(side, tmp_path, monkeypatch):
    """In the mean of the two sides it is half as large and would pass."""
    copy = np.column_stack([over_loop(TAKE, 0.4)] * 2)
    copy[MIDDLE, side] += GAIN * ONE
    score, detail = judged(tmp_path, monkeypatch, TAKE, copy)
    assert score <= 8 and SIDES[side] in detail, detail


def held(name):
    """Two like sides of the take `name`, as the engine plays it."""
    if name == NAME:
        return np.column_stack([TAKE, TAKE])
    x = 0.2 * saw(oscillators._build_context(name)["held_hz"])
    return np.column_stack([x, x])


@pytest.mark.parametrize("name", [NAME, "osc_perf_cpu"])
@pytest.mark.parametrize("path", ["internal", "ui", "ur22"])
def test_every_path_asks_each_side_alone(path, name, tmp_path, monkeypatch):
    """The stairs and the comb: clean on both sides passes, 1 % on the left or on the right alone does not."""
    monkeypatch.setattr(oscillators, "_PROGRESS_LOG", tmp_path / "progress.log")  # its folder is not in a fresh clone

    def ask(x):
        monkeypatch.setattr(oscillators, "WAV_DIR", tmp_path)
        x.astype("<f4").tofile(tmp_path / f"{'ui_' if path == 'ui' else ''}{name}.f32raw")
        if path == "ur22":
            return judged(tmp_path, monkeypatch, x, np.column_stack([over_loop(side, 0.4) for side in x.T]), name)
        if path == "internal":
            result = oscillators._analyze_all([], {}, {name})
            return next((r["objective_score"], r["detail"]) for r in result if r["name"] == name)
        result = [{"name": name}]
        oscillators._add_ui_scores(result, {})
        return result[0]["ui_score"], result[0]["ui_detail"]

    clean = held(name)
    score, detail = ask(clean)
    assert score == 10, detail
    for side in (0, 1):
        for until in (MIDDLE + 1, None):
            wrong = clean.copy()
            wrong[MIDDLE:until, side] += 0.01 * np.max(np.abs(clean))
            score, detail = ask(wrong)
            assert score <= 8 and SIDES[side] in detail, (side, until, detail)


def test_a_copy_without_its_capture_is_not_measured(tmp_path, monkeypatch):
    score, detail = judged(tmp_path, monkeypatch, None, over_loop(TAKE, 0.4))
    assert score is None and "not measured" in detail
