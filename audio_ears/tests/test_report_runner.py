"""The report's test runner: who it answers, what it starts, and that the report's buttons reach it."""
import html
import json
import re
import stat
import subprocess
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

import pytest

from audio_ears import test_runner_server as server_mod
from audio_ears.core.gates import GateID, GateResult, ReleaseDecision
from audio_ears.core.report_html_v2 import save_html_report_v2
from audio_ears.suites.test_names import is_test
from ui_bundle import node

TOKEN = "5a" * 16
KNOWN = "comb_pitch"


@pytest.fixture
def ask(tmp_path):
    """The runner on a port of its own; what it starts writes its words to `calls`."""
    script = tmp_path / "run"
    script.write_text(f'#!/bin/sh\necho "$@" >> "{tmp_path}/calls"\n[ -e "{tmp_path}/hold" ] && sleep 1\necho "9.4/10 PASS"\n')
    script.chmod(0o755)
    runner = server_mod.Runner([str(script)])
    server = server_mod.make_server(TOKEN, runner, port=0)
    thread = threading.Thread(target=server.serve_forever, args=(0.01,), daemon=True)
    thread.start()

    def get(url_path, token=TOKEN, origin=None, **params):
        if token is not None:
            params["token"] = token
        url = f"http://127.0.0.1:{server.server_address[1]}{url_path}?{urllib.parse.urlencode(params)}"
        request = urllib.request.Request(url, headers={"Origin": origin} if origin else {})
        try:
            with urllib.request.urlopen(request, timeout=5) as r:
                return r.status, json.load(r), r.headers
        except urllib.error.HTTPError as e:
            return e.code, json.load(e), e.headers

    def calls():
        deadline = time.monotonic() + 5
        while runner.running and time.monotonic() < deadline:
            time.sleep(0.01)
        file = tmp_path / "calls"
        return file.read_text().splitlines() if file.exists() else []

    get.calls, get.server, get.dir = calls, server, tmp_path
    yield get
    server.shutdown()
    server.server_close()


def test_it_listens_on_this_machine_alone(ask):
    assert ask.server.server_address[0] == "127.0.0.1"


@pytest.mark.parametrize("token", [None, "", "5b" * 16, TOKEN[:-1], TOKEN + "0", "ä"])
@pytest.mark.parametrize("path", ["/run", "/status", "/result", "/"])
def test_without_the_token_nothing_is_started_or_told(ask, path, token):
    code, answer, headers = ask(path, token, test=KNOWN)
    assert code == 403
    assert list(answer) == ["error"]
    assert headers["Access-Control-Allow-Origin"] is None
    assert ask.calls() == []


@pytest.mark.parametrize("origin", ["https://example.com", "http://localhost:5173", "http://127.0.0.1:8891", "file://x"])
def test_a_page_from_elsewhere_is_refused_with_the_token_too(ask, origin):
    code, _, headers = ask("/run", origin=origin, test=KNOWN)
    assert code == 403
    assert headers["Access-Control-Allow-Origin"] is None
    assert ask.calls() == []
    assert ask("/status", origin="null")[0] == 200


def test_what_it_starts_is_a_program_with_arguments():
    command = server_mod.Runner().command
    assert command[1:] == ["-m", "audio_ears"]


def test_a_test_there_is_runs_on_the_path_asked(ask):
    code, answer, headers = ask("/run", test=KNOWN, path="internal")
    assert (code, answer) == (200, {"started": KNOWN, "path": "internal"})
    # The report is a page from a file: that origin, and not every page.
    assert headers["Access-Control-Allow-Origin"] == "null"
    assert ask.calls() == [f"--test {KNOWN} --path internal"]
    assert ask("/result")[1]["output"] == "9.4/10 PASS\n"
    ask("/run", test="1-Dispatch")
    assert ask.calls()[1:] == ["--test 1-Dispatch --path all"]


@pytest.mark.parametrize("name", ["", "no_such_test", "--new-baselines", "--path", "comb", f"{KNOWN},1-Dispatch",
                                  f"{KNOWN} --path", f" {KNOWN}", f"{KNOWN};ls", "../ear"])
def test_a_name_that_is_no_test_starts_nothing(ask, name):
    assert not is_test(name)
    assert ask("/run", test=name)[0] == 400
    assert ask.calls() == []


@pytest.mark.parametrize("path", ["", "usb", "--help", "internal ui"])
def test_a_path_there_is_not_starts_nothing(ask, path):
    # An empty value does not reach the runner: it is as if none were given.
    assert ask("/run", test=KNOWN, path=path)[0] == (400 if path else 200)
    assert len(ask.calls()) == (0 if path else 1)


def test_one_test_at_a_time(ask):
    (ask.dir / "hold").touch()
    answers = []
    threads = [threading.Thread(target=lambda: answers.append(ask("/run", test=KNOWN)[0])) for _ in range(6)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    assert sorted(answers) == [200] + [409] * 5
    assert len(ask.calls()) == 1


def test_the_page_that_opens_the_report_is_its_users_alone(tmp_path):
    report = tmp_path / "a report.html"
    report.write_text("<html></html>")
    page = tmp_path / "open.html"
    elsewhere = tmp_path / "elsewhere"
    elsewhere.write_text("kept")
    page.symlink_to(elsewhere)
    server_mod.write_open_page(page, report, TOKEN)
    assert elsewhere.read_text() == "kept"
    assert not page.is_symlink()
    assert stat.S_IMODE(page.stat().st_mode) == 0o600
    assert f"a%20report.html#runner={TOKEN}" in page.read_text()
    assert report.read_text() == "<html></html>"


# As much of a page as the report's script asks for, and a fetch that brings
# the origin a page from a file has and, as a browser, keeps back an answer
# that is not for this origin.
PAGE = """
const made = new Map();
const element = () => ({ style: {}, textContent: '', innerHTML: '', className: '',
    appendChild() {}, querySelector() { return null; }, querySelectorAll() { return []; } });
globalThis.document = { createElement: element, querySelectorAll: () => [],
    getElementById: (id) => { if (!made.has(id)) made.set(id, element()); return made.get(id); } };
globalThis.event = { stopPropagation() {} };
globalThis.location = { hash: HASH };
const ask = globalThis.fetch;
globalThis.fetch = async (url) => {
    const r = await ask(url, { headers: { Origin: 'null' } });
    if (r.headers.get('Access-Control-Allow-Origin') !== 'null') throw new TypeError('NetworkError');
    return r;
};
"""
CLICK = """
eval(CLICKED);
const text = () => document.getElementById('runner-text').textContent;
for (let k = 0; k < 100 && !/PASS|FAIL|Error|Runner nicht/.test(text()); k++) await new Promise((r) => setTimeout(r, 50));
console.log(text());
process.exit(0);
"""


BUTTON = re.compile(r'<button[^>]*onclick="([^"]*runTest[^"]*)"[^>]*>([^<]*)<')


def write_report(directory) -> str:
    test = {"name": KNOWN, "passed": True, "objective_score": 9.0, "detail": "", "suite": "filters"}
    gate = GateResult(gate=GateID.C, passed=True, tests=[test])
    return save_html_report_v2(directory, "filters", ReleaseDecision(gates={GateID.C: gate}), {}, {"executed_suites": ["filters"]},
                               test_results=[test], tier="dev").read_text()


def click(ask, label: str, hash_: str, test_name: str = KNOWN) -> str:
    """What the report says after a click on the button `label` of a test."""
    report = write_report(ask.dir)
    script = re.search(r"<script>(.*?)</script>", report, re.S)[1]
    assert script.count("http://127.0.0.1:8891") == 1
    script = script.replace("127.0.0.1:8891", f"127.0.0.1:{ask.server.server_address[1]}")
    onclick = next(html.unescape(c) for c, name in BUTTON.findall(report) if name.strip() == label and test_name in c)
    js = PAGE.replace("HASH", json.dumps(hash_)) + script + CLICK.replace("CLICKED", json.dumps(onclick))
    out = subprocess.run([node(), "--input-type=module", "-e", js], capture_output=True, text=True, timeout=30)
    assert out.returncode == 0, out.stderr
    return out.stdout.strip()


@pytest.mark.parametrize("label, path", [("All", "all"), ("Int", "internal"), ("UR22", "ur22"), ("UI", "ui")])
def test_a_button_of_the_report_runs_its_test_and_shows_the_result(ask, label, path):
    assert re.fullmatch(rf"{KNOWN}: 9\.4/10 PASS \(\d+\.\ds\)", click(ask, label, f"#runner={TOKEN}"))
    assert ask.calls() == [f"--test {KNOWN} --path {path}"]


def test_every_button_of_the_report_names_something_the_runner_knows(tmp_path):
    named = {html.unescape(n) for n in re.findall(r"runTest\('([^']*)'", write_report(tmp_path))}
    assert len(named) > 100
    assert {n for n in named if not is_test(n)} == {server_mod.CLAP_CHECK}


def test_the_button_of_gate_a_runs_the_validator_over_the_plugin(ask):
    said = click(ask, "CLAP Validierung starten", f"#runner={TOKEN}", server_mod.CLAP_CHECK)
    assert said.startswith(f"{server_mod.CLAP_CHECK}: ") and "PASS" in said
    assert re.fullmatch(r"--validate-clap \S+worldsynth\.clap", ask.calls()[0])


def test_the_button_of_a_report_opened_without_its_runner_starts_nothing(ask):
    assert "./ear report" in click(ask, "All", "")
    assert ask.calls() == []
