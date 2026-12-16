"""A filter control that moves under a held sine or a chord of sines: a jump of a hundredth and a stepped cutoff are found.

The recordings are computed here, with a two-pole low-pass of trapezoidal
integrators, one sample at a time. The step detector these tests had before
found nothing in any of them.
"""
import functools
import types

import numpy as np
import pytest

from audio_ears.analyzers.objective import detect_clicks, step_score
from audio_ears.suites import filters_v2, single_test
from audio_ears.suites.analyzers import _swept, CutModAtomicAnalyzer, PerformanceAtomicAnalyzer, SmoothnessAtomicAnalyzer, ZipperAtomicAnalyzer
from audio_ears.suites.test_registry import RECORDINGS

SR = 48000
C4 = 261.63
CUTMOD = RECORDINGS["cutmod"]


def lowpass(x: np.ndarray, cutoff: np.ndarray, reso: float = 0.3) -> np.ndarray:
    g = np.tan(np.pi * np.minimum(cutoff, 0.45 * SR) / SR)
    k = 2.0 - 1.9 * reso
    out = np.empty(len(x))
    s1 = s2 = 0.0
    for n, (v, a) in enumerate(zip(x.tolist(), g.tolist())):
        band = (s1 + a * (v - s2)) / (1.0 + a * (a + k))
        low = s2 + a * band
        s1, s2 = 2.0 * band - s1, 2.0 * low - s2
        out[n] = low
    return out


def glided(steps: np.ndarray, seconds: float = 0.02) -> np.ndarray:
    """A control that follows its steps in one pole of this length."""
    from scipy.signal import lfilter
    a = np.exp(-1.0 / (seconds * SR))
    return lfilter([1.0 - a], [1.0, -a], steps, zi=[a * steps[0]])[0]


def held(values, each_s: float, before_s: float = 0.3, seconds: float = 3.0) -> np.ndarray:
    """What a suite sends: one value after the other, each held this long."""
    at = np.clip(((np.arange(int(seconds * SR)) / SR - before_s) / each_s).astype(int), 0, len(values) - 1)
    return np.asarray(values, dtype=float)[at]


def lfo_take(cutoff: float, read_every_s: float = 0.0, depth: float = 0.8) -> np.ndarray:
    """20-CutMod: an LFO of 5 Hz on the cutoff, which the engine moves by 0.65 octaves at full depth.

    `read_every_s`: the LFO is read this often and not in between, so the cutoff goes in steps.
    """
    t = np.arange(int(2.0 * SR)) / SR
    at = np.floor(t / read_every_s + 1e-9) * read_every_s if read_every_s else t
    # The engine's damping at a resonance of 0.5 is 1, `lowpass` has 2 - 1.9 of it.
    return 0.2 * lowpass(np.sin(2 * np.pi * C4 * t), cutoff * 2.0 ** (0.65 * depth * np.sin(2 * np.pi * 5.0 * at)), 1.0 / 1.9)


ZIPPER = [*range(200, 8001, 200), *range(8000, 199, -200)]


@functools.cache
def take(name: str, smooth: bool) -> np.ndarray:
    t = np.arange(int(3.0 * SR)) / SR
    if name == "zipper":
        control, sound = held(ZIPPER, 0.025), np.sin(2 * np.pi * C4 * t)
    elif name == "sweep":
        control, sound = held(np.r_[np.linspace(200, 8000, 60), np.linspace(8000, 200, 60)], 0.03), np.sin(2 * np.pi * C4 * t)
    elif name == "lfo":
        # Far deeper than the suite's LFO (lfo_take), read every 10 ms: steps as large as those of the sweeps.
        control = held(1000.0 * 2.0 ** (1.6 * np.sin(2 * np.pi * 5.0 * np.arange(300) * 0.01)), 0.01, before_s=0.0)
        sound = np.sin(2 * np.pi * C4 * t)
    else:
        rng = np.random.default_rng(7)
        control = held(np.r_[np.geomspace(2000, 500, 30), np.geomspace(500, 2000, 30)], 0.02)
        sound = sum(np.sin(2 * np.pi * 440.0 * 2.0 ** ((note - 69) / 12) * t + rng.uniform(0, 2 * np.pi)) for note in range(48, 80)) / 16.0
    return 0.2 * lowpass(sound, glided(control) if smooth else control)


def with_jump(x: np.ndarray, at_s: float, share: float = 0.01) -> np.ndarray:
    """A jump of this share of the highest sample that dies away in about a millisecond."""
    out, at = x.copy(), int(at_s * SR)
    out[at:at + 400] += share * np.max(np.abs(x)) * np.exp(-np.arange(400) / 40.0)
    return out


TESTS = [("zipper", ZipperAtomicAnalyzer()), ("sweep", SmoothnessAtomicAnalyzer()), ("lfo", CutModAtomicAnalyzer())]


@pytest.mark.parametrize("name, judge", TESTS, ids=[name for name, _ in TESTS])
def test_a_control_that_glides_leaves_no_step(name, judge):
    assert step_score(judge.analyze(take(name, True), SR)["worst_bend"]) == 10


@pytest.mark.parametrize("at_s", [0.45, 1.1, 1.73, 2.2, 2.71])
@pytest.mark.parametrize("name, judge", TESTS, ids=[name for name, _ in TESTS])
def test_a_jump_of_a_hundredth_fails_wherever_it_lies(name, judge, at_s):
    jumped = with_jump(take(name, True), at_s)
    assert detect_clicks(jumped, SR)["click_count"] == 0  # what stood here before
    found = judge.analyze(jumped, SR)
    assert step_score(found["worst_bend"]) < 8 and found["bend_at_s"] == pytest.approx(at_s, abs=0.005)


@pytest.mark.parametrize("name, judge", TESTS, ids=[name for name, _ in TESTS])
def test_a_cutoff_that_goes_in_steps_fails(name, judge):
    assert step_score(judge.analyze(take(name, False), SR)["worst_bend"]) < 8


@pytest.mark.parametrize("name, judge", [TESTS[0], TESTS[2]], ids=["zipper", "lfo"])
def test_a_cutoff_that_never_moved_is_no_pass(name, judge):
    still = 0.2 * np.sin(2 * np.pi * C4 * np.arange(3 * SR) / SR)
    assert judge.score(judge.analyze(still, SR)) == 0


def over_a_loop(x: np.ndarray) -> np.ndarray:
    """The level of the suite's note, and the floor of an interface loop as it was recorded without a note."""
    return x * 0.1575 / np.max(np.abs(x)) + np.random.default_rng(5).normal(0.0, 10.0 ** (-93.5 / 20.0), len(x))


def test_the_floor_of_a_loop_is_no_step_of_the_cutoff():
    looped, judge = over_a_loop(take("zipper", True)), ZipperAtomicAnalyzer()
    assert judge.score(judge.analyze(looped, SR)) >= 9
    # Against the middle of the whole recording, as it was, the quiet end of the sweep was a step.
    assert step_score(_swept(looped, SR)["worst_bend"]) == 8


def test_a_jump_of_a_hundredth_where_the_sweep_is_quietest_fails_over_a_loop():
    sound, judge = take("zipper", True), ZipperAtomicAnalyzer()
    level = np.convolve(np.square(sound), np.ones(960) / 960, "same")[int(0.3 * SR):int(2.7 * SR)]
    quiet = 0.3 + int(np.argmin(level)) / SR
    for phase in range(24):
        jumped = with_jump(sound, quiet + phase / 24.0 / C4)
        for path, heard in (("engine", jumped), ("loop", over_a_loop(jumped))):
            found = judge.analyze(heard, SR)
            assert judge.score(found) < 8, (path, phase, found)


def test_the_lfo_of_the_suite_is_heard_at_the_cutoff_the_suite_sets():
    judge = CutModAtomicAnalyzer()
    setup = CUTMOD.setup
    assert setup["reso"] == 0.5 and setup["ftype"] == 0
    found = judge.analyze(lfo_take(setup["cutoff"]), SR)
    assert found["swing_db"] == pytest.approx(4.0, abs=0.1) and judge.score(found) == 10
    # Around 1000 Hz, as it was, the sine lies far below the cutoff and its level stands still: no verdict on the engine.
    assert judge.analyze(lfo_take(1000.0), SR)["swing_db"] == pytest.approx(0.43, abs=0.02)
    assert judge.score(judge.analyze(lfo_take(setup["cutoff"], depth=0.0), SR)) == 0


def test_the_lfo_of_the_suite_in_steps_is_marked_down():
    # The gate asks for 9. Steps of a block of 128 samples are too small at this depth: 10 points, the measure does not see them.
    judge, cutoff = CutModAtomicAnalyzer(), CUTMOD.setup["cutoff"]
    assert judge.score(judge.analyze(lfo_take(cutoff, 0.01), SR)) == 8
    assert judge.score(judge.analyze(lfo_take(cutoff, 0.02), SR)) < 8


def test_a_chord_of_32_sines_under_a_moving_cutoff():
    judge = PerformanceAtomicAnalyzer()
    found = judge.analyze(take("chord", True), SR)
    assert found["click_count"] == 0 and judge.score(found) == 10
    assert judge.analyze(take("chord", False), SR)["click_count"] >= 3
    for at_s in (0.45, 1.1, 1.73, 2.2):
        found = judge.analyze(with_jump(take("chord", True), at_s), SR)
        assert found["click_count"] == 1 and judge.score(found) == 8


@pytest.mark.parametrize("every, at_most", [(64, 9), (128, 8), (256, 8)])
@pytest.mark.parametrize("start", [0, 1, 2, 3])
def test_a_cutoff_read_once_in_a_block_is_told_from_one_that_glides(every, at_most, start):
    """The ride of 17-Zipper, its glide read every `every` samples. Every window steps alike and yet it shows: where the
    ride turns, the steps of one window are larger than those beside it. Every 64 samples it is no 10, but passes."""
    control = glided(held(ZIPPER, 0.025))
    first = start * every // 4
    read = np.concatenate([np.full(first, control[0]), np.repeat(control[first::every], every)])[:len(control)]
    sound = 0.2 * lowpass(np.sin(2 * np.pi * C4 * np.arange(len(control)) / SR), read)
    assert step_score(ZipperAtomicAnalyzer().analyze(sound, SR)["worst_bend"]) <= at_most


class Engine:
    """Keeps what a capture sends it, in order."""
    client = ws_send = None
    fixture = {}

    def __init__(self):
        self.sent = []

    def set_param(self, name_or_id, value):
        self.sent.append(("master_volume" if name_or_id == 5 else name_or_id, value))

    def note_on(self, *_):
        self.sent.append(("note", 1))

    def __getattr__(self, name):
        return lambda *a, **k: None


@pytest.mark.parametrize("name, single", [("zipper", "zipper"), ("cutmod", "cutmod"), ("sweep_cutoff", "smoothness")])
@pytest.mark.parametrize("way", ["suite", "single test"])
def test_the_sine_is_played_at_the_volume_of_its_entry(monkeypatch, tmp_path, name, single, way):
    """The setup puts the master back to 0.8, so the entry has to come after it, and before the note."""
    module = filters_v2 if way == "suite" else single_test
    for what in ("record_raw", "record_and_load"):
        monkeypatch.setattr(module, what, lambda *a, **k: None)
    monkeypatch.setattr(module, "time", types.SimpleNamespace(sleep=lambda s: None))
    monkeypatch.setattr(filters_v2, "_PROGRESS_LOG", str(tmp_path / "progress.log"))
    engine = Engine()
    if way == "suite":
        filters_v2._capture_all(engine, test_filter={RECORDINGS[name].group})
    else:
        getattr(single_test, f"_capture_{single}")(engine)
    notes = [i for i, sent in enumerate(engine.sent) if sent == ("note", 1)]
    assert notes
    for at in notes:
        assert [v for what, v in engine.sent[:at] if what == "master_volume"][-1] == RECORDINGS[name].extra_setup["master_volume"] > 0.8
