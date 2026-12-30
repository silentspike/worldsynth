"""The UR22 records every pass of a suite that is judged over it: a suite that ends the recorder and plays once more
gets it back, and a take without a running recorder is no measurement, said at once."""
import subprocess
from pathlib import Path

import numpy as np
import pytest

from audio_ears.core import capture, ur22, ur22_session
from audio_ears.core.overall import NOT_MEASURED
from audio_ears.core.transport import calibrate_until_valid, run_until_valid
from audio_ears.core.ui_ledger import UiLedger

SR = capture.SAMPLE_RATE
START = subprocess.Popen  # the real one: the bench puts its recorder there


class Recorder:
    """The process of arecord: runs until it is stopped, or dies."""
    def __init__(self):
        self.alive = True

    def poll(self):
        return None if self.alive else 1

    def wait(self, timeout=None):
        self.alive = False

    kill = wait


class Bench:
    """An engine and a UR22 without either: a take is a tone, and the loop holds it where the recorder ran."""
    window_only = False

    def __init__(self, folder):
        self.engine = folder.parent / "engine"
        self.folder, self.ledger, self.recorders, self.fails, self.passes = folder, UiLedger(), [], False, 0
        self.now, self.takes, self.window_spoilt = 1000.0, 0, {}

    def finish_ui(self):
        pass

    def spoilt(self):
        why, self.window_spoilt = {**capture.lost_to_the_loop(), **self.window_spoilt}, {}
        return why

    def start(self, *_args, **_kwargs):
        if self.fails:
            return None
        self.recorders.append(Recorder())
        path = Path(ur22.UR22_REMOTE_PATH)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(b"")
        Path(ur22_session.log_path(str(path))).write_text("1.0 overrun!!! (at least 1.000 ms long)\n")
        return self.recorders[-1]

    def take(self, name, hz=440.0):
        """What record_raw leaves of a take of one second, and what the loop got of it."""
        self.takes += 1
        n = SR
        # No two takes are the same wave: each begins at a phase of its own.
        tone = 0.5 * np.sin(2 * np.pi * hz * np.arange(n) / SR + self.takes) * np.linspace(1.0, 0.2, n)
        np.repeat(tone.astype(np.float32), 2).tofile(self.engine / f"{name}-{self.takes}.raw")
        capture._fetch_take(name, f"{name}-{self.takes}")
        (self.folder / f"{name}.run_id").write_text(f"{name}-{self.takes}")
        if self.recorders and self.recorders[-1].alive:
            path = Path(ur22.UR22_REMOTE_PATH)
            at = int((self.now - ur22._ur22_start_time) * SR)
            whole = np.fromfile(path, np.uint8).reshape(-1, 3)
            whole = np.concatenate([whole, np.zeros((max(0, 2 * at - len(whole)), 3), np.uint8)])
            piece = np.round(np.repeat(0.5 * tone, 2) * 2 ** 23).astype("<i4").view(np.uint8).reshape(-1, 4)[:, :3]
            np.concatenate([whole, piece]).tofile(path)
        capture._log_ur22_segment(name, 1.0, started_at=self.now)
        self.now += 2.0

    def level(self, name):
        """The level of the take in the loop; None where the loop does not hold it."""
        found = capture.load_ur22_segment(name)
        return None if found is None else round(float(np.sqrt(np.mean(found[0] ** 2))), 3)


@pytest.fixture
def bench(tmp_path, monkeypatch):
    wav = tmp_path / "wav"
    wav.mkdir()
    (tmp_path / "session").mkdir()
    (tmp_path / "engine").mkdir()
    bench = Bench(wav)
    monkeypatch.setattr(capture, "APPLIANCE_EARS_DIR", str(tmp_path / "engine"))
    monkeypatch.setattr(capture, "_is_local_appliance", lambda: True)
    monkeypatch.setattr(ur22, "UR22_LOCAL_SESSION", wav / "_ur22_session.raw")
    monkeypatch.setattr(ur22, "UR22_LOCAL_START_STAMP", wav / "_ur22_session.raw.start")
    monkeypatch.setattr(capture, "WAV_DIR", wav)
    monkeypatch.setattr(capture, "_raw_mtime_for", lambda _name: None)
    monkeypatch.setattr(capture, "_UR22_PLACES", {})
    monkeypatch.setattr(capture, "_UR22_TAKES", {})
    monkeypatch.setattr(capture, "_UR22_LOST", {})
    for name, value in (("_is_local", lambda: True), ("_new_session_folder", lambda label: str(tmp_path / "session")),
                        ("_kill_arecord", lambda **_: None), ("_wait_for_capture_file", lambda: not bench.fails),
                        ("_is_remote", False), ("_ur22_proc", None), ("_ur22_start_time", None), ("UR22_REMOTE_PATH", None),
                        ("_part", 1), ("_ended", False)):
        monkeypatch.setattr(ur22, name, value)
    monkeypatch.setattr(ur22_session, "last_overruns", None)
    monkeypatch.setattr(ur22.time, "sleep", lambda _s: None)
    monkeypatch.setattr(ur22.time, "time", lambda: bench.now)
    monkeypatch.setattr(ur22.subprocess, "Popen", bench.start)
    ur22.ur22_capture_start("oscillators")
    return bench


def suite(bench, *, die_in=0, ends_it=True, window_late_in=0, red=()):
    """A suite as the oscillators': its direct takes, the end of the recorder, and the verdict over the loop."""
    def run():
        bench.passes += 1
        for name, hz in (("a", 440.0), ("b", 330.0)):
            if bench.passes == die_in and name == "b":
                bench.recorders[-1].alive = False
            bench.take(name, hz)
        if ends_it:
            ur22.ur22_capture_stop()
        if bench.passes == window_late_in:
            bench.window_spoilt = {"ui_x": "the window stood still"}
        return [{"name": name, "passed": name not in red, "loop": bench.level(name), "pass": bench.passes} for name in ("a", "b")]

    takes = lambda: ({"a": ["a"], "b": ["b"]}, capture.get_run_id, capture.set_run_id)  # noqa: E731
    return {test["name"]: test for test in run_until_valid(bench, run, takes)}


def test_a_suite_that_plays_once_more_is_in_the_loop_again(bench):
    tests = suite(bench, window_late_in=1)
    assert bench.passes == 2 and [test["pass"] for test in tests.values()] == [2, 2]
    assert [test["loop"] for test in tests.values()] == [pytest.approx(0.115, abs=0.005)] * 2
    assert len(bench.recorders) == 2 and len(ur22.session_copies()) == 2


def test_the_calibration_of_the_first_part_is_still_found(bench):
    bench.take("cal_level_ref")
    first = bench.level("cal_level_ref")
    suite(bench, window_late_in=1)
    assert first is not None and bench.level("cal_level_ref") == first


def test_a_take_after_the_recorder_died_is_no_measurement_and_said_at_once(bench, capsys):
    bench.take("a")
    bench.recorders[-1].alive = False
    bench.take("a")
    assert "a: NOT MEASURED over the UR22: its recorder has stopped" in capsys.readouterr().out
    assert bench.level("a") is None  # and not the place of the take before
    assert list(bench.spoilt()) == ["a-2"] and bench.spoilt() == {}


def test_what_a_dead_recorder_missed_is_played_again(bench):
    tests = suite(bench, die_in=1, ends_it=False)
    assert bench.passes == 2 and (tests["a"]["pass"], tests["b"]["pass"]) == (1, 2)
    assert all(test["loop"] is not None for test in tests.values())
    # What is judged after the run finds the kept take where it was recorded.
    assert (capture._part_of("a"), capture._part_of("b")) == (1, 2)
    assert bench.level("a") is not None


def test_the_loop_is_held_against_the_take_it_heard(bench):
    # "a" keeps its result of the first pass; the second pass played it again and left its own file under the name.
    suite(bench, die_in=1, ends_it=False)
    assert capture.get_run_id("a") == "a-1" and bench.takes == 4
    engine = np.fromfile(bench.folder / "a.f32raw", np.float32)[::2]
    loop = capture.load_ur22_segment("a")[0]
    n = min(len(engine), len(loop))
    left_over = loop[:n] - engine[:n] * np.dot(loop[:n], engine[:n]) / np.dot(engine[:n], engine[:n])
    assert np.sqrt(np.mean(left_over ** 2)) < 1e-3 * np.sqrt(np.mean(loop[:n] ** 2))


def test_a_take_of_the_loops_own_goes_back_with_the_engines(bench, tmp_path, monkeypatch):
    # As at 44.1 and 96 kHz, where the loop is recorded beside each take, not in one session.
    monkeypatch.setattr(ur22, "UR22_TAKE_DIR", str(tmp_path / "session"))
    monkeypatch.setattr(ur22.subprocess, "Popen", START)
    held = {}
    for start in ("5.000000", "9.000000"):
        own = ur22.Ur22Take("a", 96000, bench.folder)  # what arecord leaves of it, and its end
        for path, text in ((own.path, f"heard from {start}"), (own.log, "  rate         : 96000\n"), (own.start_stamp_path, start)):
            Path(path).write_text(text)
        bench.take("a")
        own.__exit__(None, None, None)
        number = capture.get_run_id("a")
        held[number] = (bench.engine / f"{number}.raw").read_bytes(), f"heard from {start}", f"take,96000,{start}"
    assert (bench.folder / "a.ur22take").read_text() == held["a-2"][1]
    capture.set_run_id("a", "a-1")
    engine, loop, place = held["a-1"]
    assert (bench.folder / "a.f32raw").read_bytes() == engine
    assert (bench.folder / "a.ur22take").read_text() == loop and (bench.folder / "a.ur22").read_text() == place


def test_a_kept_take_that_is_gone_has_no_verdict_over_the_loop(bench, capsys):
    bench.take("a")
    bench.take("a")
    (bench.engine / "a-1.raw").unlink()
    capture.set_run_id("a", "a-1")
    assert "a: NOT MEASURED over the UR22: the recording a-1 is not there any more" in capsys.readouterr().out
    assert bench.level("a") is None and not (bench.folder / "a.f32raw").exists()


def test_a_test_that_failed_beside_the_loop_stays_failed(bench):
    tests = suite(bench, die_in=1, ends_it=False, red=("b",))
    assert not tests["b"]["passed"] and bench.ledger.unmeasured == {}
    # It goes by its recording of the first pass, which the loop does not hold: not by the place of the second.
    assert capture.get_run_id("b") == "b-2" and bench.level("b") is None


def test_a_window_pass_of_a_suite_that_ended_it_starts_no_recorder(bench, capsys):
    ur22.ur22_capture_stop()
    bench.window_only = True
    run_until_valid(bench, lambda: bench.take("ui_a") or [{"name": "a", "passed": True}])
    assert len(bench.recorders) == 1 and "NOT MEASURED" not in capsys.readouterr().out
    assert not (bench.folder / "ui_a.ur22").exists()


def test_a_recorder_that_does_not_come_back_ends_the_run_as_not_measured(bench, capsys):
    bench.recorders[-1].alive, bench.fails = False, True
    for begin in (lambda: run_until_valid(bench, lambda: []), lambda: calibrate_until_valid(bench, dict)):
        ur22._ur22_start_time, ur22._ended = 1.0, True
        with pytest.raises(SystemExit) as end:
            begin()
        assert end.value.code == NOT_MEASURED and "NOT MEASURED: UR22 capture failed to start" in capsys.readouterr().out


def test_the_overruns_of_all_parts_count(bench):
    suite(bench, window_late_in=1)
    ur22.ur22_capture_stop()
    assert ur22_session.last_overruns == 2


def test_a_run_without_the_loop_starts_none(bench, monkeypatch):
    monkeypatch.setattr(ur22, "_ur22_start_time", None)
    assert not ur22.ur22_capture_resume() and len(bench.recorders) == 1
