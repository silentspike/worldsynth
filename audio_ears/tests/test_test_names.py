"""A run whose names are not all tests of its suite does not start (#497, 2026-12-02)."""
import importlib
import sys

import pytest

from audio_ears.suites.osc_test_registry import AGGREGATES as OSC_GROUPS
from audio_ears.suites.osc_test_registry import RECORDINGS as OSC_RECORDINGS
from audio_ears.suites.test_names import UnknownTest, check_groups, recordings_of, single_test_run
from audio_ears.suites.test_registry import AGGREGATES as FILTER_GROUPS


@pytest.fixture
def untouched(monkeypatch):
    """The engine, the window and the UR22 fail the test when a refused run reaches them."""
    import audio_ears.core.calibrate as calibrate
    import audio_ears.core.engine_info as engine_info
    import audio_ears.core.ur22 as ur22
    import audio_ears.core.ws as ws

    def touched(*_args, **_kwargs):
        raise AssertionError("the refused run reached the engine")

    for module, name in ((ws, "ws_connect"), (engine_info, "engine_info"), (ur22, "ur22_capture_start"),
                         (calibrate, "calibrate_session")):
        monkeypatch.setattr(module, name, touched)


def _run(monkeypatch, capsys, *argv) -> tuple[int, str]:
    from audio_ears.__main__ import main
    monkeypatch.setattr(sys, "argv", ["audio_ears", *argv])
    with pytest.raises(SystemExit) as end:
        main()
    return end.value.code, capsys.readouterr().err


@pytest.mark.parametrize("argv, says", [
    # The run of 2026-12-02: a suite without single tests, a name of its own.
    (("--suite", "wheels", "--test", "Sustain-Holds"), "wheels cannot run a single test"),
    (("--suite", "wheels", "--groups", "Sustain-Holds"), "wheels cannot run a single test"),
    (("--test", "9-Nothing"), "9-Nothing"),
    (("--suite", "oscillators", "--test", "9-Nothing"), "O1-Pitch"),
    (("--suite", "oscillators", "--groups", "9-Nothing"), "O1-Pitch"),
    (("--suite", "filters", "--test", "9-Nothing"), "1-Dispatch"),
    (("--suite", "advanced_engines", "--test", "9-Nothing"), "AE1-Physical"),
    (("--suite", "delay", "--test", "9-Nothing"), "1-EchoTime"),
    # One wrong name among right ones.
    (("--suite", "delay", "--test", "1-EchoTime,9-Nothing"), "9-Nothing"),
    (("--suite", "oscillators", "--test", "O1-Pitch,9-Nothing"), "9-Nothing"),
    (("--suite", "filters", "--groups", "1-Dispatch,9-Nothing"), "9-Nothing"),
    # An empty variable in a script.
    (("--suite", "delay", "--test", ""), "no test named"),
    (("--suite", "oscillators", "--groups", " , "), "no test named"),
    # Names of two suites, and one name for many suites.
    (("--test", "1-Dispatch,O1-Pitch"), "name them apart"),
    (("--suite", "all", "--groups", "1-EchoTime"), "one suite"),
    (("--suite", "nosuch"), "invalid choice"),
    (("--suite", "delay,nosuch"), "invalid choice"),
])
def test_a_wrong_name_ends_the_run_with_2_before_the_engine(monkeypatch, capsys, untouched, argv, says):
    code, err = _run(monkeypatch, capsys, *argv)
    assert code == 2
    assert says in err


def test_a_near_name_is_offered():
    with pytest.raises(UnknownTest, match="close to it: 1-EchoTime"):
        check_groups(["delay"], "1-EchoTimes")


def test_right_names_mean_what_they_meant():
    pitch = set(OSC_GROUPS["O1-Pitch"].recordings)
    assert single_test_run(None, "O1-Pitch") == ("oscillators", pitch)
    assert single_test_run("oscillators", "O1-Pitch") == ("oscillators", pitch)
    dispatch = set(FILTER_GROUPS["1-Dispatch"].recordings)
    assert single_test_run(None, "1-Dispatch") == ("filters", dispatch)
    # Parts of names: of a filter group, of an oscillator recording.
    assert single_test_run("filters", "dispatch") == ("filters", dispatch)
    one = sorted(OSC_RECORDINGS)[0]
    assert recordings_of("oscillators", {one}) == {one}
    assert check_groups(["delay"], "1-EchoTime, 2-Feedback") == {"1-EchoTime", "2-Feedback"}
    assert check_groups(["oscillators"], "O1-Pitch") == {"O1-Pitch"}


def test_every_suite_that_takes_single_tests_can_name_them():
    import importlib
    import inspect

    from audio_ears.suites.table import SUITE_RUNNERS, runner_of
    from audio_ears.suites.test_names import REGISTRIES, tests_of

    with_tests = [s for s in SUITE_RUNNERS if "test_filter" in inspect.signature(runner_of(s)).parameters]
    assert {"filters", "oscillators", "advanced_engines", "delay", "voice_range", "reverb"} <= set(with_tests)
    for suite in with_tests:
        if suite in REGISTRIES:
            first = next(iter(importlib.import_module(f"audio_ears.suites.{REGISTRIES[suite]}").AGGREGATES))
        else:
            first = tests_of(suite)[0]
        assert check_groups([suite], first) == {first}
        with pytest.raises(UnknownTest, match="9-Nothing"):
            check_groups([suite], f"{first},9-Nothing")


def test_the_oscillators_no_longer_answer_an_unknown_name_with_everything():
    from audio_ears.suites.oscillators import expand_test_filter

    with pytest.raises(UnknownTest):
        expand_test_filter({"Sustain-Holds"})


def test_the_list_is_that_of_the_suite_asked(monkeypatch, capsys, untouched):
    """`--suite advanced_engines --list-tests` printed the tests of the filters."""
    from audio_ears.__main__ import main
    from audio_ears.suites.advanced_test_registry import AGGREGATES, RECORDINGS
    from audio_ears.suites.table import SUITE_RUNNERS
    from audio_ears.suites.test_names import listing, tests_of

    def printed(*argv):
        monkeypatch.setattr(sys, "argv", ["audio_ears", *argv, "--list-tests"])
        with pytest.raises(SystemExit) as end:
            main()
        assert end.value.code == 0
        return capsys.readouterr().out

    lines = printed("--suite", "advanced_engines").splitlines()
    tests = [name for name, spec in RECORDINGS.items() if spec.role != "baseline"]
    assert f"{len(RECORDINGS)} recordings in {len(AGGREGATES)} groups, {len(tests)} tests and" in lines[0]
    # Every recording once, a baseline named as one, and every group.
    listed = [line.split() for line in lines if line.startswith("    ")]
    assert sorted(words[0] for words in listed) == sorted(RECORDINGS)
    assert {words[0] for words in listed if words[-1] == "baseline)"} == set(RECORDINGS) - set(tests)
    assert all(any(line.startswith(f"  {group} [") for line in lines) for group in AGGREGATES)
    assert all(f"    {name}" in printed("--suite", "delay").splitlines() for name in tests_of("delay"))
    assert "runs as a whole" in printed("--suite", "performance")
    assert printed() == printed("--suite", "filters") and "1-Dispatch [" in printed()
    assert all(f"  {suite}: " in printed("--suite", "all") for suite in ("filters", "delay", "stress"))
    assert all(listing(suite) for suite in SUITE_RUNNERS)
    # A suite with a fault in its list of tests does not pass for one without tests of their own.
    monkeypatch.setattr(importlib.import_module(f"audio_ears.{SUITE_RUNNERS['delay'][0]}"), "CHECKS", [object()])
    with pytest.raises(AttributeError):
        listing("delay")
