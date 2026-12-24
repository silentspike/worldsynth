"""A held note on stairs over the loop: what the converters do to its edges is no fault, a step or a wrong sample of 1 % is one."""
import numpy as np
import pytest
from scipy.signal import lfilter

from audio_ears.analyzers import off_copy as measure
from audio_ears.analyzers.off_copy import COUPLED_HZ, learn, loop_path, off_copy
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
GAIN = float(np.sum(loop_path()[0]))  # what the loop leaves of the level
ONE = 0.01 * np.max(np.abs(TAKE))
EDGES = np.flatnonzero(np.diff(STAIR)) + 1
EDGE = int(EDGES[EDGES > 60000][0])
# A stair of four samples: the second of them.
MIDDLE = int(next(a for a, b in zip(EDGES[:-1], EDGES[1:]) if a > 60000 and b - a == 4)) + 1


def over_loop(x, late=0, side=0, couplings=COUPLED_HZ):
    """A take through the loop: its capacitors, the path of its converters on this side, whole samples of delay, noise."""
    for hz in couplings:
        a = np.exp(-2 * np.pi * hz / SR)
        x = lfilter([(1 + a) / 2, -(1 + a) / 2], [1.0, -a], x)
    wide = np.concatenate([np.zeros(2000), x, np.zeros(2000)])
    came = np.convolve(wide, loop_path()[side], mode="same")[2000 - late:2000 - late + len(x)]
    return came + np.random.default_rng(5 + side).normal(0.0, 10.0 ** (-99 / 20), len(x))


def both(x, late=0):
    return np.column_stack([over_loop(x, late, side) for side in (0, 1)])


@pytest.mark.parametrize("side", [0, 1])
@pytest.mark.parametrize("late", [0, 5, -3, 734, -1418])
def test_a_clean_copy_reads_at_most_half_the_limit(late, side):
    copy = over_loop(TAKE, late, side)
    assert off_stairs(copy, SR, HZ, STAIRS)["worst"] > 10 * STEP_LIMIT  # the edges, which the converters round
    found = off_copy(copy, TAKE, SR, side, 14400)
    assert found["worst"] <= STEP_LIMIT / 2 and found["late"] == late


@pytest.mark.parametrize("by", [ONE, -ONE])
@pytest.mark.parametrize("at", [MIDDLE, EDGE], ids=["middle", "edge"])
@pytest.mark.parametrize("lasting", [True, False], ids=["step", "sample"])
@pytest.mark.parametrize("before_converter", [True, False], ids=["sent", "received"])
def test_one_percent_in_the_copy_alone_is_found(by, at, lasting, before_converter):
    fault = np.zeros(len(TAKE))
    fault[at:None if lasting else at + 1] = by
    copy = over_loop(TAKE + fault, 4) if before_converter else over_loop(TAKE, 4) + GAIN * fault
    found = off_copy(copy, TAKE, SR, 0)
    # A step stands out from its first sample on for as long as the stretch it is told from.
    assert found["worst"] > 1.2 * STEP_LIMIT and -0.0005 < found["at_s"] - at / SR < (0.0025 if lasting else 0.0005), found


def test_a_lost_sample_and_a_gap_are_found():
    copy = over_loop(TAKE)
    assert off_copy(np.delete(copy, 60000), TAKE, SR, 0)["worst"] > 0.1
    copy[60000:60048] = 0.0
    assert off_copy(copy, TAKE, SR, 0)["worst"] > 0.1


T = np.arange(int(1.5 * SR)) / SR
LET_GO = np.clip((T - 0.2) / 0.001, 0.0, 1.0) * np.clip((1.0 - T) / 0.001, 0.0, 1.0)
SQUARE = 0.2 * sum(np.sin(2 * np.pi * k * 65.4 * T) / k for k in range(1, 300, 2)) * LET_GO
SHORT = 0.2 * sum(np.sin(2 * np.pi * k * 110.0 * T) / k for k in range(1, 180)) * (T % 0.14 < 0.06)


@pytest.mark.parametrize("take", [SQUARE, SHORT], ids=["let go", "short notes"])
@pytest.mark.parametrize("couplings", [1.0, 0.95, 1.05])
def test_what_the_capacitors_leave_after_a_note_is_no_fault_and_one_percent_is(take, couplings):
    def over(x):
        return over_loop(x, couplings=[couplings * hz for hz in COUPLED_HZ])

    assert off_copy(over(take), take, SR, 0)["worst"] <= 0.7 * STEP_LIMIT
    # In the sound, and where the note ends: a wrong sample, a step of 10 ms, one that stays.
    for at in (int(0.45 * SR), int(1.0 * SR)):
        for until in (at + 1, at + SR // 100, None):
            wrong = take.copy()
            wrong[at:until] += 0.01 * np.max(np.abs(take))
            found = off_copy(over(wrong), take, SR, 0)
            assert found["worst"] > 1.2 * STEP_LIMIT and found["fits"], (at, until, found)
    copy = over(take)
    copy[int(0.45 * SR):int(0.46 * SR)] = 0.0
    found = off_copy(copy, take, SR, 0)
    assert found["worst"] > 0.1 and found["fits"]


@pytest.mark.parametrize("take", [SQUARE, SHORT, TAKE], ids=["let go", "short notes", "held"])
@pytest.mark.parametrize("couplings", [0.5, 0.8, 1.2, 2.0])
def test_couplings_that_are_others_are_another_loop_and_no_click(take, couplings):
    found = off_copy(over_loop(take, couplings=[couplings * hz for hz in COUPLED_HZ]), take, SR, 0)
    assert found["worst"] > STEP_LIMIT and not found["fits"], found


@pytest.mark.parametrize("hz", [65.4, 440.0, 3520.0])
def test_one_percent_in_a_pure_tone_is_found_and_so_is_its_end(hz):
    """A path learnt from the tone itself bends to the fault: a tone tells it two of its 513 values."""
    take = 0.2 * np.sin(2 * np.pi * hz * T) * LET_GO
    assert off_copy(over_loop(take), take, SR, 0)["worst"] <= STEP_LIMIT / 2
    for at in (int(0.6 * SR) + 7, int(0.999 * SR), int(1.001 * SR)):
        for until in (at + 1, None):
            copy = over_loop(take)
            copy[at:until] += 0.01 * np.max(np.abs(take)) * GAIN
            assert off_copy(copy, take, SR, 0)["worst"] > 1.2 * STEP_LIMIT, (at, until)


def test_a_path_that_is_another_is_named_and_one_click_is_not_taken_for_it():
    other = 0.5 * np.roll(loop_path()[0], 1) + 0.5 * loop_path()[0]
    found = off_copy(np.convolve(TAKE, other, mode="same"), TAKE, SR, 0)
    assert found["worst"] > STEP_LIMIT and not found["fits"], found
    copy = over_loop(TAKE)
    copy[60000:60005] += 0.1
    found = off_copy(copy, TAKE, SR, 0)
    assert found["worst"] > 0.1 and found["fits"], found


@pytest.mark.parametrize("side", [0, 1])
def test_a_path_learnt_from_noise_reads_a_clean_copy_clean(side, monkeypatch):
    noise = np.random.default_rng(3).normal(0.0, 0.05, 2 * SR)
    noise[:SR // 10] = 0.0  # a take begins before its note
    learnt = learn(over_loop(noise, side=side), noise)
    monkeypatch.setattr(measure, "loop_path", lambda: [learnt, learnt])
    assert off_copy(over_loop(TAKE, side=side), TAKE, SR, side)["worst"] <= STEP_LIMIT / 2


def test_the_couplings_are_numbers_and_never_learnt_from_the_take():
    """Fitted to each copy they would swallow its faults."""
    assert COUPLED_HZ == (0.98, 7.4)


@pytest.mark.parametrize("wrong", [0.0, np.nan, np.inf])
def test_nothing_and_what_is_no_number_are_no_clean_copy(wrong):
    for copy, take in ((TAKE * wrong, TAKE), (TAKE, TAKE * wrong), (TAKE[:SR // 3], TAKE)):
        assert off_copy(copy, take, SR, 0)["worst"] == float("inf")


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
    score, detail = judged(tmp_path, monkeypatch, TAKE, both(TAKE, 4))
    # What is left of a clean copy lies everywhere, as with another loop, but it is within the limit: that is a verdict.
    assert score == 10 and "no verdict" not in detail and "of the peak off its capture" in detail, detail
    fault = np.zeros(len(TAKE))
    fault[MIDDLE] = ONE
    score, detail = judged(tmp_path, monkeypatch, TAKE, both(TAKE, 4) + GAIN * fault[:, None])
    assert score <= 8, detail
    # In the sound of the engine: the copy holds it as the capture does, and the stairs of the capture tell.
    score, detail = judged(tmp_path, monkeypatch, TAKE + fault, both(TAKE + fault, 4))
    assert score <= 8, detail


@pytest.mark.parametrize("side", [0, 1], ids=["left", "right"])
def test_a_fault_on_one_side_of_the_copy_fails(side, tmp_path, monkeypatch):
    """In the mean of the two sides it is half as large and would pass."""
    copy = both(TAKE, 4)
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
            return judged(tmp_path, monkeypatch, x, np.column_stack([over_loop(x[:, side], 4, side) for side in (0, 1)]), name)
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
    score, detail = judged(tmp_path, monkeypatch, None, both(TAKE, 4))
    assert score is None and "not measured" in detail


@pytest.mark.parametrize("late", [0, 734, -734, 1400])
def test_what_is_read_of_a_copy_is_said(late):
    take = np.r_[np.zeros(SR // 20), TAKE]
    found = off_copy(over_loop(take, late), take, SR, 0)
    assert found["from_s"] == pytest.approx(max(late, 0) / SR + 0.002, abs=0.001)
    assert found["to_s"] == pytest.approx((len(take) + min(late, 0) - 256) / SR, abs=0.001)


def test_a_take_under_the_noise_of_the_loop_is_called_quiet_and_not_another_loop():
    quiet = TAKE * 10.0 ** (-55 / 20) / np.max(np.abs(TAKE))
    assert off_copy(over_loop(quiet), quiet, SR, 0)["quiet"] and not off_copy(over_loop(TAKE), TAKE, SR, 0)["quiet"]


def test_a_path_is_kept_only_if_its_own_take_passes(tmp_path):
    import os
    import subprocess
    import sys
    from pathlib import Path

    noise = np.random.default_rng(3).normal(0.0, 0.05, 2 * SR)
    noise[:SR // 10] = 0.0
    torn = np.r_[noise[:SR], noise[SR + 500:], np.zeros(500)]
    root = Path(__file__).resolve().parents[2]
    folder = tmp_path / "audio_ears" / "analyzers"
    folder.mkdir(parents=True)
    for package in (folder.parent, folder):
        (package / "__init__.py").write_text("")
    (folder / "off_copy.py").write_text((root / "audio_ears/analyzers/off_copy.py").read_text())
    for name, sent, works in (("clean", noise, True), ("torn", torn, False)):
        np.column_stack([sent, sent]).astype("<f4").tofile(tmp_path / f"{name}.f32raw")
        sides = both(noise)
        np.savez(tmp_path / f"{name}.ur22copy.npz", left=sides[:, 0], right=sides[:, 1])
        (folder / "loop_path.json").unlink(missing_ok=True)
        ran = subprocess.run([sys.executable, "-m", "audio_ears.analyzers.off_copy", str(tmp_path / name), "0000000"], cwd=tmp_path,
                             env={**os.environ, "PYTHONPATH": str(tmp_path)}, capture_output=True, text=True)
        assert (ran.returncode == 0) == works == (folder / "loop_path.json").exists(), ran.stderr
