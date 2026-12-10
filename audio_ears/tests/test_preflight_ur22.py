"""A run that records nothing over the UR22 does not ask for it (UI path while the UR22 is unplugged, 2026-12-02)."""
from audio_ears.core.preflight import ur22_preflight


def _never():
    raise AssertionError("the UR22 was asked for")


def test_the_ui_path_does_not_ask_for_the_ur22():
    error, line = ur22_preflight("ui", _never)
    assert error is None and "SKIPPED (--path ui)" in line


def test_the_internal_path_does_not_ask_for_it_either():
    assert ur22_preflight("internal", _never)[0] is None


def test_all_paths_still_need_it():
    # The counter-proof: where the run records over the UR22, a missing one stops it.
    assert ur22_preflight("all", lambda: "card 0: PCH [HDA Intel]")[0] == "UR22 device not found on appliance (arecord -l)"
    assert ur22_preflight("ur22", lambda: None)[0] == "UR22 device not found on appliance (arecord -l)"
    assert ur22_preflight("all", lambda: "card 1: UR22 [Steinberg UR22]") == (None, "UR22:       OK (device available)")


def test_a_failed_check_stops_a_run_that_needs_it():
    def down():
        raise TimeoutError("ssh")
    assert ur22_preflight("all", down)[0] == "UR22 check failed: ssh"
