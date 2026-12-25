"""scripts/suites-on-appliance.sh: a chain that was killed does not stand in the way of the next one, and what a suite wrote is kept."""
import os
import re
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


@pytest.mark.parametrize("writes", [True, False])
def test_the_summary_and_the_report_of_each_suite_are_kept_and_never_an_older_one(tmp_path, writes):
    script = SCRIPT.read_text().partition("<<'CHAIN'\n")[2].partition("\nCHAIN\n")[0]
    (tmp_path / "chain.sh").write_text(script)
    for folder in ("bin", "out", "synth/quality_results"):
        (tmp_path / folder).mkdir(parents=True)
    results = tmp_path / "synth" / "quality_results"
    (results / "eq_summary.json").write_text("old")
    (results / "eq_report.html").write_text("old")
    # python3 -m audio_ears --suite eq [--groups Low,High] --via-ui …
    program = ('[ "$5" = --groups ] && only=$6\necho "$4 ${only:-whole}" | tee quality_results/$4_summary.json > quality_results/$4_report.html\n'
               if writes else "exit 3\n")
    tools = {"python3": program, "find": "exit 0\n",  # the chain deletes old recordings with it
             "rsync": "rm -f quality_results/*\n"}  # back to what is checked in
    for name, body in tools.items():
        (tmp_path / "bin" / name).write_text("#!/bin/bash\n" + body)
        (tmp_path / "bin" / name).chmod(0o755)
    subprocess.run(["bash", str(tmp_path / "chain.sh"), str(tmp_path), "ui", "eq", "eq:Low,High"], check=True, timeout=30)
    kept = {path.name: path.read_text().strip() for path in (tmp_path / "out").iterdir() if path.suffix in (".json", ".html")}
    log = (tmp_path / "out" / "chain.log").read_text()
    if writes:
        assert kept == {"eq-ui.json": "eq whole", "eq-ui.html": "eq whole", "eq.Low_High-ui.json": "eq Low,High", "eq.Low_High-ui.html": "eq Low,High"}
        assert "no report" not in log and "no summary" not in log
    else:
        assert kept == {} and log.count("no report written (rc=3)") == 2 == log.count("no summary written (rc=3)")


def test_what_the_suites_read_of_the_folders_that_stay_here_goes_along():
    from audio_ears.core import wav_import
    copied = re.search(r'rsync -aR (.*?) "', SCRIPT.read_text())[1].split()
    assert {"src/engine/param.zig", str(wav_import.READER.relative_to(wav_import.ROOT))} <= set(copied)
    assert all((SCRIPT.parents[1] / name).is_file() for name in copied)
