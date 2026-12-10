"""What becomes public is checked: no key, private address, home path, e-mail address or session link in files and texts.

Every probe is put together at run time: written out, this file would be a finding itself.
"""
import os
import pathlib
import subprocess
import sys

import pytest

ROOT = pathlib.Path(__file__).resolve().parents[2]
CHECK = ROOT / "scripts" / "check-public-content.py"
NOREPLY = "1+maker@users.noreply.github.com"
PROBES = {
    "private key": "-----BEGIN OPENSSH " + "PRIVATE KEY-----",
    "access token": "gh" + "p_" + "a1B2" * 9,
    "private network address": "192" + ".168.7.20",
    "home or work path": "/ho" + "me/somebody/notes",
    "e-mail address": "somebody" + "@" + "mail.net",
    "link to a session": "https://agent.example/code/" + "session_01AbCdEf",
}


def check(tree, env=None, *args):
    out = subprocess.run([sys.executable, str(CHECK), "--tree", str(tree), *args], capture_output=True, text=True, timeout=60,
                         env={**os.environ, **(env or {})})
    return out.returncode, out.stdout


@pytest.mark.parametrize("rule", PROBES)
def test_a_finding_names_rule_file_and_line_and_never_the_value(tmp_path, rule):
    (tmp_path / "notes.md").write_text(f"a synth\nsee {PROBES[rule]} for more\n")
    rc, out = check(tmp_path)
    assert rc == 1 and f"::error::notes.md:2: {rule}" in out
    assert PROBES[rule] not in out


def test_texts_names_and_binary_files_are_read_too(tmp_path):
    (tmp_path / "fine.md").write_text("a synth\n")
    assert check(tmp_path)[0] == 0
    rc, out = check(tmp_path, {"PR_BODY": "one\n" + PROBES["private network address"]}, "--env", "PR_BODY")
    assert rc == 1 and "::error::$PR_BODY:2: private network address" in out
    (tmp_path / "pic.png").write_bytes(b"\x89PNG\r\n\x1a\n\x00tEXt\x00by " + PROBES["home or work path"].encode() + b"\x00")
    name = "by-" + PROBES["e-mail address"] + ".md"
    (tmp_path / name).write_text("x\n")
    rc, out = check(tmp_path)
    assert rc == 1 and "pic.png (binary): home or work path" in out
    assert "(a file whose name is a finding): e-mail address" in out and name not in out


def test_the_line_a_session_is_named_in_is_a_finding_in_a_commit_message(tmp_path):
    git(tmp_path, "init", "-q")
    git(tmp_path, "commit", "-q", "--allow-empty", "-m", "one")
    (tmp_path / "synth.txt").write_text("one\n")
    git(tmp_path, "add", "-A")
    git(tmp_path, "commit", "-q", "-m", "feat: two\n\n" + "Agent" + "-Session: 01AbCdEf")
    out = subprocess.run([sys.executable, str(CHECK), "--commits", "HEAD~1"], cwd=tmp_path, capture_output=True, text=True, timeout=60)
    assert out.returncode == 1 and ":3: link to a session" in out.stdout and "01AbCdEf" not in out.stdout


def test_what_is_meant_to_be_public_passes(tmp_path):
    runner, user = ("/ho" + f"me/{name}/x" for name in ("runner", "user"))
    (tmp_path / "ok.md").write_text(f"me@example.com, 127.0.0.1, 192.0.2.7, version 10.1.2, {runner}, {user}, "
                                    f"Co-Authored-By: Claude <noreply@anthropic.com>, {NOREPLY}, git@github.com:a/b.git, "
                                    "Generated with [Claude Code](https://claude.com/claude-code)\n")
    rc, out = check(tmp_path)
    assert rc == 0, out


def test_an_empty_tree_is_no_pass(tmp_path):
    rc, out = check(tmp_path)
    assert rc == 1 and "nothing was checked" in out


def git(repo, *args):
    return subprocess.run(["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@invalid", *args],
                          capture_output=True, text=True, check=True).stdout.strip()


def test_a_tracked_file_gitignore_keeps_out_is_a_finding(tmp_path):
    (tmp_path / ".gitignore").write_text("quality_results/\n")
    (tmp_path / "synth.txt").write_text("one\n")
    (tmp_path / "quality_results").mkdir()
    (tmp_path / "quality_results" / "take.json").write_text("{}\n")
    git(tmp_path, "init", "-q")
    git(tmp_path, "add", "-A")
    run = [sys.executable, str(CHECK)]
    assert subprocess.run(run, cwd=tmp_path, capture_output=True, timeout=60).returncode == 0
    git(tmp_path, "add", "-f", "quality_results/take.json")
    out = subprocess.run(run, cwd=tmp_path, capture_output=True, text=True, timeout=60)
    assert out.returncode == 1 and "quality_results/take.json: tracked, and .gitignore keeps it out" in out.stdout
