"""scripts/apt-packages.sh: a slow server costs its limit, and the next attempt asks another one."""

from __future__ import annotations

import os
import pathlib
import subprocess
import time

SCRIPT = pathlib.Path(__file__).resolve().parents[2] / "scripts" / "apt-packages.sh"
MIRRORS = "http://azure.archive.ubuntu.com/ubuntu/\tpriority:1\nhttps://security.ubuntu.com/ubuntu/\tpriority:3\n"

# Stands for apt-get: a download runs as long as `slow` says for the server
# that is asked, an installation only notes itself.
APT = """#!/bin/bash
server=$(grep -oE '//[a-z.]*archive' "$APT_ROOT/etc/apt/apt-mirrors.txt" | head -1)
echo "$1 ${*: -1} $server $([[ $* == *--download-only* ]] && echo fetch)" >> "$APT_ROOT/calls"
if [ "$1" = update ]; then exec sleep "$(cat "$APT_ROOT/update")"; fi
if [[ $* == *--download-only* ]]; then
  if [ "$server" = //archive ]; then exec bash -c "$(cat "$APT_ROOT/archive")"; fi
  exec bash -c "$(cat "$APT_ROOT/mirror")"
fi
exit "$(cat "$APT_ROOT/install")"
"""


def run(root: pathlib.Path, mirror="true", archive="true", update="0", install="0", limits="1 1 1"):
    (root / "bin").mkdir()
    (root / "etc/apt/sources.list.d").mkdir(parents=True)
    (root / "etc/apt/apt-mirrors.txt").write_text(MIRRORS)
    for name, text in {"mirror": mirror, "archive": archive, "update": update, "install": install}.items():
        (root / name).write_text(text)
    for name, text in {"apt-get": APT, "sudo": '#!/bin/bash\nexec "$@"\n'}.items():
        (root / "bin" / name).write_text(text)
        (root / "bin" / name).chmod(0o755)
    env = {**os.environ, "PATH": f"{root / 'bin'}:{os.environ['PATH']}", "APT_ROOT": str(root), "APT_LIMITS": limits, "APT_PAUSE": "0"}
    start = time.monotonic()
    done = subprocess.run([str(SCRIPT), "libone", "libtwo"], env=env, capture_output=True, text=True, timeout=60)
    calls = (root / "calls").read_text().splitlines()
    return done, calls, time.monotonic() - start


def test_a_fast_server_is_asked_once_and_left_as_it_is(tmp_path):
    done, calls, _ = run(tmp_path)
    assert done.returncode == 0, done.stdout + done.stderr
    assert calls == ["update update //azure.archive ", "install libtwo //azure.archive fetch", "install libtwo //azure.archive "]
    assert (tmp_path / "etc/apt/apt-mirrors.txt").read_text() == MIRRORS


def test_a_server_that_takes_too_long_is_left_for_the_archive(tmp_path):
    done, calls, took = run(tmp_path, mirror="sleep 30")
    assert done.returncode == 0, done.stdout + done.stderr
    assert "attempt 1 of 3): not all there after 1 s" in done.stdout
    assert [c for c in calls if "fetch" in c] == ["install libtwo //azure.archive fetch", "install libtwo //archive fetch"]
    assert calls[-1] == "install libtwo //archive " and took < 15
    # Only the mirror of the archive changes its name.
    assert "https://security.ubuntu.com/ubuntu/" in (tmp_path / "etc/apt/apt-mirrors.txt").read_text()


def test_a_server_without_the_package_is_left_too(tmp_path):
    done, calls, _ = run(tmp_path, mirror="exit 100")
    assert done.returncode == 0 and "exit code 100" in done.stdout, done.stdout + done.stderr
    assert calls[-1] == "install libtwo //archive "


def test_no_server_at_all_fails_after_the_last_limit_and_says_so(tmp_path):
    done, calls, took = run(tmp_path, mirror="sleep 30", archive="sleep 30", limits="1 1 2")
    assert done.returncode == 1 and "::error::" in done.stdout, done.stdout + done.stderr
    assert sum("fetch" in c for c in calls) == 3 and took < 20
    assert not [c for c in calls if c.startswith("install") and "fetch" not in c]


def test_an_installation_that_fails_is_not_taken_for_a_slow_server(tmp_path):
    done, calls, _ = run(tmp_path, install="1")
    assert done.returncode == 1 and sum("fetch" in c for c in calls) == 1, done.stdout + done.stderr
