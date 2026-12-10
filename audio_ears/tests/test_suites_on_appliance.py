"""scripts/suites-on-appliance.sh: a chain that was killed does not stand in the way of the next one."""
import os
import subprocess
import time
from pathlib import Path

import pytest

SCRIPT = Path(__file__).parents[2] / "scripts" / "suites-on-appliance.sh"
BEGUN = "START 2026-01-01 00:00:00 on there, path ui: eq\n"


@pytest.fixture
def there(tmp_path):
    """The other machine: a folder of this one, and an `ssh` that runs here what is meant for it."""
    tools = tmp_path / "tools"
    tools.mkdir()
    (tools / "ssh").write_text('#!/bin/bash\nwhile [ "${1#-}" != "$1" ]; do shift 2; done\nshift\nexec bash -c "$*"\n')
    # The copy is where a start has got past the question whether a chain runs.
    (tools / "rsync").write_text("#!/bin/bash\necho COPIES\nexit 77\n")
    for tool in tools.iterdir():
        tool.chmod(0o755)
    root = tmp_path / "suites"
    (root / "out").mkdir(parents=True)
    (root / "synth").mkdir()

    def run(*words, by=root):
        env = dict(os.environ, PATH=f"{tools}:{os.environ['PATH']}", WS_APPLIANCE="there", WS_SUITES_DIR=str(by))
        done = subprocess.run(["bash", str(SCRIPT), *words], env=env, capture_output=True, text=True, timeout=30)
        return done.returncode, done.stdout + done.stderr

    return root, run


def test_a_chain_that_runs_keeps_the_next_one_out(there):
    root, run = there
    (root / "out" / "chain.log").write_text(BEGUN)
    (root / "chain.sh").write_text('#!/bin/bash\ncd "$1/synth"\nsleep 60 & wait\n')
    chain = subprocess.Popen(["bash", str(root / "chain.sh"), str(root)])
    try:
        end = time.monotonic() + 10
        while os.readlink(f"/proc/{chain.pid}/cwd") != str(root / "synth"):
            assert time.monotonic() < end
            time.sleep(0.01)
        rc, said = run("start", "--ui", "eq")
        assert rc == 2 and "A chain is running" in said and "COPIES" not in said
        assert "DIED" not in run("status")[1]
        # The folder by another name: a link to it, as /tmp may be one.
        other = root.with_name("link")
        other.symlink_to(root)
        assert run("start", "--ui", "eq", by=other)[0] == 2
    finally:
        subprocess.run(["pkill", "-P", str(chain.pid)], check=False)
        chain.kill()
        chain.wait()
    # The same log, and nobody writes it any more.
    assert "DIED" in run("status")[1]
    rc, said = run("start", "--ui", "eq")
    assert rc == 77 and "COPIES" in said and "ended before its last suite" in said


@pytest.mark.parametrize("log", [None, BEGUN + "CHAIN DONE 2026-01-01 00:05:00\n"])
def test_none_before_or_one_that_is_done_says_nothing(there, log):
    root, run = there
    if log:
        (root / "out" / "chain.log").write_text(log)
    assert "DIED" not in run("status")[1]
    rc, said = run("start", "--ui", "eq")
    assert rc == 77 and "COPIES" in said and "ended before" not in said
