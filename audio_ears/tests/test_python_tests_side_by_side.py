"""scripts/python-tests.py --jobs: nothing that is red in one process is green in several.

Each case is a tree of its own with a copy of the script and a few test
files, run as the CI runs it.
"""
import importlib.util
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parents[2] / "scripts" / "python-tests.py"
GOOD = "def test_one():\n    assert True\n\n\ndef test_two():\n    assert True\n"


def tree(tmp_path, files, counts):
    (tmp_path / "scripts").mkdir()
    shutil.copy(SCRIPT, tmp_path / "scripts")
    for name, text in files.items():
        (tmp_path / name).write_text(text)
    (tmp_path / "scripts" / "python-tests.counts").write_text("".join(f"{number} {name}\n" for name, number in counts.items()))
    return [sys.executable, str(tmp_path / "scripts" / SCRIPT.name),
            *([] if importlib.util.find_spec("librosa") else ["--without", "librosa"])]


def run(tmp_path, jobs, files, counts):
    done = subprocess.run([*tree(tmp_path, files, counts), "--jobs", str(jobs)], capture_output=True, text=True, timeout=120)
    return done.returncode, done.stdout


@pytest.mark.parametrize("jobs", [1, 3])
def test_all_good_is_green_and_every_test_is_counted(tmp_path, jobs):
    code, said = run(tmp_path, jobs, {"test_a.py": GOOD, "test_b.py": GOOD, "test_c.py": GOOD}, {"test_a.py": 2, "test_b.py": 2, "test_c.py": 2})
    assert code == 0, said
    assert "python tests: 6 passed, 0 failed, 0 skipped in 3 files" in said


@pytest.mark.parametrize("jobs", [1, 3])
@pytest.mark.parametrize("text, count, reason", [
    ("def test_one():\n    assert 1 == 2, 'the reason'\n", 1, "pytest ended with 1"),
    ("import pytest\n\n\ndef test_one():\n    pytest.skip('not here')\n", 1, "1 skipped: test_b.py::test_one"),
    ("x = 1\n", 0, "no test in: test_b.py"),
    (GOOD, 3, "fewer tests than counted: test_b.py (2 of 3)"),
    (GOOD, None, "not in scripts/python-tests.counts: test_b.py"),
    ("import nothing_of_this_name\n", 1, "no test in: test_b.py"),
])
def test_what_is_wrong_in_one_file_is_red(tmp_path, jobs, text, count, reason):
    counts = {"test_a.py": 2, "test_c.py": 2} | ({} if count is None else {"test_b.py": count})
    code, said = run(tmp_path, jobs, {"test_a.py": GOOD, "test_b.py": text, "test_c.py": GOOD}, counts)
    assert code == 1, said
    assert any(reason in line for line in re.findall(r"^  ERROR: .*", said, re.M)), said


@pytest.mark.parametrize("jobs", [1, 3])
def test_a_file_in_a_folder_finds_the_packages_of_the_root(tmp_path, jobs):
    (tmp_path / "audio_ears" / "tests").mkdir(parents=True)
    files = {"audio_ears/__init__.py": "", "audio_ears/sound.py": "HZ = 440\n",
             "audio_ears/tests/test_a.py": "from audio_ears.sound import HZ\n\n\ndef test_one():\n    assert HZ == 440\n"}
    code, said = run(tmp_path, jobs, files, {"audio_ears/tests/test_a.py": 1})
    assert code == 0, said


def test_what_a_file_leaves_behind_does_not_reach_the_next(tmp_path):
    # Three files for two processes: one of them gets a second file, and each of the three looks for what another left.
    text = "import math\n\n\ndef test_one():\n    assert not hasattr(math, 'left')\n    math.left = True\n"
    names = ["test_a.py", "test_b.py", "test_c.py"]
    code, said = run(tmp_path, 2, dict.fromkeys(names, text), dict.fromkeys(names, 1))
    assert code == 0, said


def test_the_failure_itself_is_shown(tmp_path):
    _, said = run(tmp_path, 2, {"test_a.py": "def test_one():\n    assert 1 == 2, 'the reason'\n"}, {"test_a.py": 1})
    assert "the reason" in said


def test_a_process_that_dies_is_red(tmp_path):
    code, said = run(tmp_path, 2, {"test_a.py": GOOD, "test_b.py": "import os\n\n\ndef test_one():\n    os._exit(0)\n"}, {"test_a.py": 2, "test_b.py": 1})
    assert code == 1, said
    assert re.search(r"^  ERROR: no result of: .*test_b\.py", said, re.M), said


def test_no_process_goes_on_when_the_run_is_ended(tmp_path):
    text = "import pathlib, time\n\n\ndef test_one():\n    for _ in range(1200):\n        pathlib.Path(__file__).with_suffix('.alive').touch()\n        time.sleep(0.05)\n"
    command = tree(tmp_path, {"test_a.py": text}, {"test_a.py": 1})
    alive = tmp_path / "test_a.alive"
    started = subprocess.Popen([*command, "--jobs", "2"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        end = time.monotonic() + 60
        while not alive.exists() and time.monotonic() < end:
            time.sleep(0.05)
        assert alive.exists(), "the test never began"
    finally:
        started.kill()
        started.wait()
    end = time.monotonic() + 30
    while time.monotonic() < end:
        alive.unlink(missing_ok=True)
        time.sleep(1)
        if not alive.exists():
            return
    raise AssertionError("a process of the ended run still computes")


def test_a_file_that_is_counted_but_gone_is_red(tmp_path):
    code, said = run(tmp_path, 2, {"test_a.py": GOOD}, {"test_a.py": 2, "test_gone.py": 1})
    assert code == 1, said
    assert "counted, but not there: test_gone.py" in said
