"""A recording during which the machine did not run is made again, and is neither passed nor failed."""
import json
import os
import signal
import sys
import threading
import time
from pathlib import Path

import pytest

import audio_ears.__main__
from audio_ears.__main__ import _open_code
from audio_ears.core import capture, machine
from audio_ears.core.gates import GateID, GateResult
from audio_ears.core.machine import Machine, stalls
from audio_ears.core.overall import NOT_MEASURED
from audio_ears.core.path_scoring import ui_path_summary
from audio_ears.core.transport import REPEATS, TransportAdapter, calibrate_until_valid, run_until_valid
from audio_ears.core.ui_ledger import UiLedger
from audio_ears.tests.ui_desk import Desk, Ran


# ── what is a stall, and how much the host may take ──────────────────

def test_the_machine_stood_still_only_where_every_processor_did():
    together = {0: [(1.0, 2.0)], 1: [(1.1, 1.9)], 2: [(0.9, 1.6)]}
    assert stalls(together, 3) == [(1.1, 1.6)]
    assert stalls({**together, 2: [(1.85, 3.0)]}, 3) == []  # 50 ms in common
    assert stalls({0: [(1.0, 9.0)]}, 3) == []  # one processor was busy
    assert stalls({0: [(1.0, 2.0)]}, 0) == []


def watched(*lines: str, awake=(9.0, 9.0)) -> Machine:
    """What the child said; `awake`: when each of its sleepers was last heard of."""
    told = Machine()
    for line in (*lines, *(f"awake {cpu} {last}" for cpu, last in enumerate(awake))):
        told.note(line)
    return told


@pytest.fixture
def at_once(monkeypatch):
    monkeypatch.setattr(machine, "CLOSES_S", 0.0)


@pytest.mark.parametrize("stolen, says", [(0, None), (50, None), (51, "the host took 5% of the processors' time"),
                                          (400, "the host took 40% of the processors' time")])
def test_more_than_a_twentieth_taken_by_the_host_is_no_measurement(at_once, stolen, says):
    # What was taken before and after the recording (0.9 and 3.1) is not counted.
    told = watched("cpus 2", "stat 0.9 700 5000", f"stat 1.5 {700 + stolen} 5500", f"stat 3.0 {700 + stolen} 6000", "stat 3.1 2000 7300")
    assert told.verdict(1.0, 3.0) == says


def test_a_stall_counts_where_it_meets_the_recording(at_once):
    told = watched("cpus 2", "stat 0.0 0 0", "late 0 1.0 2.5", "late 1 1.2 2.6", "stat 3.0 0 600", "stat 9.0 0 1800")
    assert told.verdict(2.0, 3.0) == "the machine stood still for 1.30 s"
    assert told.verdict(3.0, 8.0) is None


def test_a_sleeper_not_heard_of_since_is_held_up_still(at_once):
    lines = ("cpus 2", "stat 0.9 0 100", "stat 3.1 0 600")
    # Both silent from 2.2 on: the recording ends in a stall that nobody has reported yet.
    assert watched(*lines, awake=(2.0, 2.2)).verdict(1.0, 3.0) == "the machine stood still for 0.80 s"
    assert watched(*lines, awake=(2.0, 3.0)).verdict(1.0, 3.0) is None  # one was awake: a busy processor, no stall
    assert watched(*lines, awake=(3.0,)).verdict(1.0, 3.0) == "the machine was not watched from its beginning"


def test_the_verdict_waits_for_the_sleepers_that_tell_late():
    told = watched("cpus 2", "stat 0.9 0 100", "stat 3.1 0 600", awake=(2.0, 2.0))
    late = ("late 0 2.0 2.9", "late 1 2.1 2.9", "awake 0 3.0", "awake 1 3.0")
    threading.Timer(0.3, lambda: [told.note(line) for line in late]).start()
    assert told.verdict(1.0, 3.0) == "the machine stood still for 0.80 s"


@pytest.mark.parametrize("begin, end, excused", [(1.2, 2.5, True), (1.1, 2.5, True), (1.0, 2.5, False),  # 0.10, 0.20 and 0.30 s of its own
                                                 (4.0, 5.0, False)])
def test_only_a_stall_that_explains_the_whole_wait_excuses_a_late_window(at_once, begin, end, excused):
    told = watched("cpus 2", "stat 0.0 0 0", "late 0 1.2 2.45", "late 1 1.25 2.5", "stat 9.0 0 1800")
    assert told.excuses(begin, end) is excused


def test_a_host_that_took_time_excuses_a_late_window_and_a_watch_that_says_nothing_does_not(at_once):
    assert watched("cpus 2", "stat 0.9 0 100", "stat 3.1 60 600").excuses(1.0, 3.0) is True
    assert watched("cpus 2", "stat 0.9 0 100", "stat 3.1 10 600").excuses(1.0, 3.0) is False
    assert watched("cpus 2").excuses(1.0, 3.0) is False


def test_a_recording_nobody_watched_is_none(at_once):
    told = watched("cpus 2", "stat 1.0 0 100", "stat 2.0 0 300")
    assert told.verdict(1.2, 2.5) == "the machine was not watched to its end"
    assert told.verdict(0.5, 2.0) == "the machine was not watched from its beginning"


def test_the_watch_hears_of_sleepers_that_are_held():
    """The child itself: its sleepers are stopped together for half a second, as a machine that stands still would."""
    watch = Machine()
    watch.start()
    try:
        main = watch._child.pid
        sleepers = [int(pid) for pid in Path(f"/proc/{main}/task/{main}/children").read_text().split()]
        assert len(sleepers) == len(os.sched_getaffinity(0)) == watch._cpus
        start = time.monotonic()
        for pid in sleepers:
            os.kill(pid, signal.SIGSTOP)
        time.sleep(0.5)
        for pid in sleepers:
            os.kill(pid, signal.SIGCONT)
        assert watch.verdict(start, time.monotonic()).startswith("the machine stood still for")
    finally:
        watch._child.kill()


def test_the_watch_hears_of_sleepers_held_between_waking_and_the_next_sleep(tmp_path):
    """Every sleeper stops itself there, on a sign: no part of its round goes unwatched."""
    sign = tmp_path / "stop"
    code = machine._WATCH.replace("LATE", repr(machine.STALL_S))
    for before, line in (("        told", "        held = False\n"),
                         ("            due = ", f"            if not held and os.path.exists({str(sign)!r}): held = True; os.kill(os.getpid(), {int(signal.SIGSTOP)})\n")):
        assert code.count(before) >= 1
        code = code.replace(before, line + before, 1)
    watch = Machine([sys.executable, "-I", "-S", "-c", code])
    watch.start()
    try:
        main = watch._child.pid
        sleepers = [int(pid) for pid in Path(f"/proc/{main}/task/{main}/children").read_text().split()]
        assert len(sleepers) == watch._cpus
        start = time.monotonic()
        sign.touch()
        while any(Path(f"/proc/{pid}/stat").read_text().rsplit(") ", 1)[1][0] != "T" for pid in sleepers):
            assert time.monotonic() - start < 10, "a sleeper did not stop"
            time.sleep(0.01)
        time.sleep(0.5)
        for pid in sleepers:
            os.kill(pid, signal.SIGCONT)
        assert (watch.verdict(start, time.monotonic()) or "nothing").startswith("the machine stood still for")
    finally:
        watch._child.kill()


# ── a suite runs again for what is spoilt, and for nothing else ──────

RECORDINGS = {"Level": ["a"], "Sweep": ["b", "c"]}


class Suite:
    """Two tests on three recordings; `results` says which run each result comes from."""

    def __init__(self, spoils, shape=list, recordings=RECORDINGS):
        self.desk = Desk({}, {})
        self.desk.machine = Ran(spoils)
        self.adapter = TransportAdapter(self.desk.send, client=self.desk, fixture={}, read_layer=self.desk.read, arrivals=self.desk,
                                        defaults=dict, machine=self.desk.machine)
        self.adapter._ui_layer = 0
        self.shape, self.recordings, self.ids, self.runs = shape, recordings, {}, 0

    def run(self):
        self.runs += 1
        for name in "abc":
            self.ids[name] = f"{name}{self.runs}"
            self.adapter.ws_send(json.dumps({"cmd": "record", "val": 0.0, "id_str": self.ids[name]}))
        tests = [{"name": "Level", "run": self.runs}, {"name": "Sweep", "run": self.runs}]
        return tests if self.shape is list else {"head": self.runs, "tests": {test["name"]: test for test in tests}}

    def until_valid(self):
        return run_until_valid(self.adapter, self.run, lambda: (self.recordings, self.ids.get, self.ids.__setitem__))


def test_an_undisturbed_suite_runs_once():
    suite = Suite(lambda nth: False)
    assert suite.until_valid() == [{"name": "Level", "run": 1}, {"name": "Sweep", "run": 1}]
    assert suite.adapter.ledger.lines() == []


@pytest.mark.parametrize("shape", [list, dict])
def test_a_test_keeps_the_result_of_the_run_its_recordings_were_good_in(shape):
    # Run 1 spoils c, run 2 spoils a: the level is of run 1, the sweep of run 2, each with its own recordings.
    suite = Suite(lambda nth: nth in (3, 4), shape)
    results = suite.until_valid()
    tests = results if shape is list else list(results["tests"].values())
    assert tests == [{"name": "Level", "run": 1}, {"name": "Sweep", "run": 2}]
    assert suite.runs == 2 and suite.ids == {"a": "a1", "b": "b2", "c": "c2"}
    (line,) = suite.adapter.ledger.lines()[1:]
    assert line.startswith("ran again 1 times for recordings that are no measurement: 1 recordings, the first c1: the machine stood still")


def test_what_is_spoilt_every_time_is_not_measured_and_not_failed():
    suite = Suite(lambda nth: nth % 3 == 2)  # b, in every run
    results = suite.until_valid()
    ledger = suite.adapter.ledger
    assert suite.runs == 1 + REPEATS == 4 and len(ledger.repeats) == REPEATS
    assert list(ledger.unmeasured) == [("", "Sweep")] and ledger.errors == []
    ledger.charge(results, RECORDINGS, suite.ids.get)
    assert "ui_not_measured" not in results[0] and "the machine stood still" in results[1]["ui_not_measured"]
    assert any(line.startswith("NOT MEASURED Sweep: b4") for line in ledger.lines())


# ── the calibration before the suites ─

@pytest.fixture
def written(monkeypatch, tmp_path):
    """The file a calibration leaves, which a run of single tests takes instead of one of its own."""
    monkeypatch.setattr(capture, "WAV_DIR", tmp_path)
    return tmp_path / "calibration.json"


def calibrated(suite: Suite, written: Path) -> dict:
    """Two recordings, as a session makes them before its first suite; `made` says which calibration this is."""
    made = suite.calibrations = getattr(suite, "calibrations", 0) + 1
    for name in ("cal_silence", "cal_burst"):
        suite.adapter.ws_send(json.dumps({"cmd": "record", "val": 0.0, "id_str": f"{name}{made}"}))
    assert not written.exists()  # a spoilt one before it is gone, also for a run that is cut off here
    written.write_text(json.dumps({"made": made}))
    return {"made": made}


def test_a_spoilt_calibration_is_made_again_and_the_suite_runs_once(written):
    suite = Suite(lambda nth: nth == 2)  # the second recording of the first calibration
    assert calibrate_until_valid(suite.adapter, lambda: calibrated(suite, written)) == {"made": 2}
    assert json.loads(written.read_text()) == {"made": 2}
    assert suite.until_valid() == [{"name": "Level", "run": 1}, {"name": "Sweep", "run": 1}] and suite.runs == 1
    (line,) = suite.adapter.ledger.lines()[1:]
    assert line.startswith("ran again 1 times for recordings that are no measurement: 1 recordings, the first cal_burst1:")


def test_a_good_calibration_is_made_once_and_kept(written):
    suite = Suite(lambda nth: False)
    assert calibrate_until_valid(suite.adapter, lambda: calibrated(suite, written)) == {"made": 1}
    assert written.exists() and suite.adapter.ledger.lines() == []


def test_a_calibration_that_never_was_good_ends_the_run_as_not_measured(written, capsys):
    suite = Suite(lambda nth: nth % 2 == 1)
    with pytest.raises(SystemExit) as end:
        calibrate_until_valid(suite.adapter, lambda: calibrated(suite, written))
    assert end.value.code == NOT_MEASURED and "NOT MEASURED: the calibration was spoilt 4 times, last cal_silence4" in capsys.readouterr().out
    assert suite.calibrations == 1 + REPEATS and len(suite.adapter.ledger.repeats) == REPEATS
    assert not written.exists()  # or the next run of single tests would be judged against it


def test_both_ways_to_run_calibrate_so():
    source = Path(audio_ears.__main__.__file__).read_text()
    assert source.count("calibrate_session(adapter, marker)") == source.count("calibrate_until_valid(adapter, lambda: calibrate_session(adapter, marker))") == 2


# ── what failed on good recordings stays, whatever a later run brings ─

def run_again(runs, spoilt, recordings):
    """The results of `runs` (one list each), with the recordings `spoilt` names in each run."""
    class Adapter:
        ledger = UiLedger()
        finish_ui = staticmethod(lambda: None)
        spoilt = staticmethod(lambda: {f"{name}{len(made)}": "stood still" for name in spoilt[len(made) - 1]})
    made = []

    def run():
        made.append(1)
        return [{"name": name, "passed": passed} for name, passed in runs[len(made) - 1].items()]

    results = run_until_valid(Adapter, run, lambda: (recordings, lambda name: f"{name}{len(made)}", lambda name, take: None))
    return {result["name"]: result["passed"] for result in results}, Adapter.ledger


@pytest.mark.parametrize("what, runs, spoilt", [
    ("the next run does not name it", [{"A": False, "B": True}, {"B": True}], ["b", ""]),
    ("a recording of no test was spoilt beside it", [{"A": False, "B": True}, {"A": True, "B": True}], ["x", ""]),
    ("the next run passes it", [{"A": False, "B": True}, {"A": True, "B": True}], ["b", ""]),
    ("only the next run fails it", [{"A": True, "B": True}, {"A": False, "B": True}], ["b", ""])])
def test_a_test_that_failed_on_good_recordings_has_failed(what, runs, spoilt):
    results, ledger = run_again(runs, spoilt, {"A": ["a"], "B": ["b"]})
    assert results == {"A": False, "B": True} and ledger.unmeasured == {}


def test_a_test_that_fails_later_on_a_spoilt_recording_keeps_what_it_had():
    results, ledger = run_again([{"A": True, "B": True}, {"A": False, "B": True}, {"A": True, "B": True}], ["b", "ab", ""], {"A": ["a"], "B": ["b"]})
    assert results == {"A": True, "B": True} and ledger.unmeasured == {}


def test_a_test_never_good_and_gone_in_the_last_run_is_not_measured():
    results, ledger = run_again([{"A": False, "B": True}, {"B": True}], ["a", ""], {"A": ["a"], "B": ["b"]})
    assert results["B"] is True and list(ledger.unmeasured) == [("", "A")]
    # It was red in a run that does not count: that is said.
    assert "failed in that run and judged anew: A" in ledger.repeats[0]


@pytest.mark.parametrize("results, errors, unmeasured, unjudged, code", [
    ([{"name": "A", "passed": True}], [], {}, 0, None),
    ([{"name": "A", "passed": False}], [], {}, 0, None),  # nothing is open: the run ends as it always did
    ([{"name": "A", "passed": True}, {"name": "B", "passed": False}], [], {"B": "stood still"}, 0, 76),
    ([{"name": "A", "passed": False}, {"name": "B", "passed": True}], [], {"B": "stood still"}, 0, 1),
    ([{"name": "A", "ui_score": 8.9, "passed": True}], [], {"B": "stood still"}, 0, 1),
    ([{"name": "A", "passed": True}], ["a control did not set"], {"B": "stood still"}, 0, 1),
    ([{"name": "A", "passed": True}], [], {}, 1, 76), ([{"name": "A", "passed": False}], [], {}, 1, 1),
    ([{"name": "A", "passed": False}], [], {"all": "stood still"}, 0, 76)])
def test_what_was_not_measured_hides_nothing_that_failed(results, errors, unmeasured, unjudged, code):
    ledger = UiLedger()
    ledger.errors, ledger.unjudged = errors, unjudged
    for test, why in unmeasured.items():
        ledger.not_measured([test], why)
    assert _open_code(results, ledger) == code


@pytest.mark.parametrize("test", ["all", "Level"])
def test_a_suite_that_was_not_measured_hides_nothing_of_another(test):
    ledger = UiLedger()
    ledger.suite = "lfo_env"
    ledger.not_measured([test], "stood still")
    ledger.suite = ""
    of = lambda suite, passed: {"suite": suite, "name": "Level", "passed": passed, "ui_score": 10.0 if passed else 3.0}  # noqa: E731
    assert _open_code([of("lfo_env", False), of("eq", True)], ledger) == 76
    assert _open_code([of("lfo_env", False), of("eq", False)], ledger) == 1
    summary = ui_path_summary([of("lfo_env", False), of("eq", False)], ledger.why_unmeasured)
    assert len(summary["failed"]) == 1 and summary["unmeasured"] == ["Level"]
    assert ledger.lines()[-1] == f"NOT MEASURED lfo_env: {test}: stood still"


def test_a_gate_shut_by_an_unmeasured_test_alone_is_open():
    ledger = UiLedger()
    ledger.not_measured(["B"], "stood still")
    red = {"name": "B", "passed": False}
    assert _open_code([], ledger, [GateResult(GateID.C, False, [red])]) == 76
    assert _open_code([], ledger, [GateResult(GateID.C, False, [red, {"name": "A", "passed": False}])]) == 1
    assert _open_code([], ledger, [GateResult(GateID.C, False, [])]) == 1
    # The gate of the loopback names the test it judges anew.
    assert _open_code([], ledger, [GateResult(GateID.D, False, [{"name": "D-UR22-B", "judges": "B", "passed": False}])]) == 76


def test_a_spoilt_recording_of_no_test_spoils_the_run():
    suite = Suite(lambda nth: nth == 3, recordings={"Level": ["a"], "Sweep": ["b"]})
    assert [test["run"] for test in suite.until_valid()] == [2, 2]


def test_past_the_ui_nobody_asks_about_the_machine():
    suite = Suite(lambda nth: True)
    suite.adapter.internal_mode = True
    assert [test["run"] for test in suite.until_valid()] == [1, 1]
    assert suite.desk.machine.asked == 0
