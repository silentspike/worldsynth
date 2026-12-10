"""One table of suites for the laptop and the appliance, and every name in it is a suite."""
import importlib
import pathlib

from audio_ears.suites.table import SUITE_RUNNERS

ROOT = pathlib.Path(__file__).resolve().parents[2]


def test_every_name_is_a_suite_that_can_be_run():
    for name, (module, function) in SUITE_RUNNERS.items():
        loaded = importlib.import_module(f"audio_ears.{module}")
        assert callable(getattr(loaded, function, None)), (name, module, function)


def test_taste_and_golden_are_two_suites():
    assert SUITE_RUNNERS["taste"] == ("suites.filters", "run_taste_gate")
    assert SUITE_RUNNERS["golden"] == ("suites.golden_runner", "run_golden_patches")


def test_both_start_files_read_the_one_table():
    # The laptop's start reads the table; the appliance's runs the laptop's (#514).
    text = (ROOT / "audio_ears/__main__.py").read_text()
    assert "from audio_ears.suites.table import SUITE_RUNNERS" in text
    assert "SUITE_RUNNERS = {" not in text, "the start file has a table of its own again"
    appliance = (ROOT / "audio_ears_appliance/__main__.py").read_text()
    assert "from audio_ears.__main__ import main" in appliance
    assert "SUITE_RUNNERS" not in appliance


def test_a_run_of_all_suites_runs_every_suite_of_the_table_once():
    from audio_ears.suites.table import ALL_SUITES

    assert len(ALL_SUITES) == len(set(ALL_SUITES))
    assert set(ALL_SUITES) <= set(SUITE_RUNNERS)
    # The appliance's list had these, the laptop's did not (#514).
    assert {"advanced_engines", "colored_noise", "quality_tiers"} <= set(ALL_SUITES)


def test_a_suite_built_from_checks_repeats_one_test_by_name():
    from audio_ears.suites.table import one_test_of_a_suite

    assert one_test_of_a_suite("delay", "1-EchoTime") is True
    # filters and oscillators keep their own single-test mode; a run of all suites is no single test.
    assert one_test_of_a_suite("filters", "17-Zipper") is False
    assert one_test_of_a_suite("all", "1-EchoTime") is False
    assert one_test_of_a_suite("delay", None) is False


def test_the_delay_names_its_recordings_and_refuses_a_test_it_does_not_have():
    import pytest

    from audio_ears.core.checks import run_checks
    from audio_ears.suites import delay

    names = delay.get_result_recording_map()
    assert set(names) == {check.name for check in delay.CHECKS}
    assert names["2-Feedback"] == ["delay_fb_40", "delay_fb_80"]
    with pytest.raises(ValueError, match="no such test: 9-Nothing"):
        run_checks(None, {}, delay.CHECKS, test_filter={"9-Nothing"})


def test_the_filter_core_names_its_recordings():
    from audio_ears.suites import filter_core
    from audio_ears.suites.table import one_test_of_a_suite

    names = filter_core.get_result_recording_map()
    assert set(names) == {"1-RingsAtCutoff", "2-CornerAtRest", "3-DriveDrives"}
    assert "fc_ring_k35_2000" in names["1-RingsAtCutoff"]
    assert "fc_drive_ladder_saw_100" in names["3-DriveDrives"] and len(names["3-DriveDrives"]) == 30
    assert one_test_of_a_suite("filter_core", "3-DriveDrives") is True
