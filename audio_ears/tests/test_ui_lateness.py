"""A window that was late while its machine ran is a finding; one whose machine stood still is not."""
import importlib.util
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]


@pytest.fixture(scope="module")
def lateness():
    spec = importlib.util.spec_from_file_location("ui_lateness", ROOT / "scripts" / "ui-lateness.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


STALLS = "# 2 100.000\n0 110.000 2.000\n1 110.500 1.800\n0 130.000 1.000\n"  # at 130 one processor alone
LOG = "  UI controls: WINDOW LATE run_{} {:.3f} {:.3f} the window stood still for 1.00 s\n"


@pytest.mark.parametrize("begin, end, code, says", [
    (111.0, 112.0, 0, "0.00 s are the window's own"), (110.3, 112.04, 0, "0.24 s are the window's own"),
    (109.0, 110.6, 1, "FINDING"), (110.2, 112.1, 1, "FINDING"),  # a stall in it, and more than 0.25 s without
    (112.5, 113.5, 1, "FINDING"), (130.1, 130.9, 1, "FINDING")])
def test_each_time_is_held_against_the_stalls(lateness, begin, end, code, says):
    stood = lateness.read_stalls(STALLS)
    assert stood == [(110.5, 112.0)]
    got, (line,) = lateness.judge(stood, LOG.format(1, begin, end))
    assert got == code and says in line and ("FINDING" in line) == bool(code)


def test_one_finding_among_excused_times_counts(lateness):
    stood = lateness.read_stalls(STALLS)
    code, says = lateness.judge(stood, LOG.format(1, 111.0, 112.0) + LOG.format(2, 120.0, 121.0) * 2)
    assert code == 1 and len(says) == 2  # a line that stands in a log twice is one time


def test_a_run_without_a_late_window_is_fine(lateness):
    assert lateness.judge([], "  UI controls: 3 through the UI\n") == (0, [])
