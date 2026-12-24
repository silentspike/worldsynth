#!/usr/bin/env python3
"""Runs tests from the HTML report; `./ear report` starts it.

    test_runner_server.py --report REPORT.html --open PAGE.html

Listens on 127.0.0.1:8891, for this one report. PAGE.html is written for this
start alone: it leads to the report and hands it the token every request
brings along. The report asks:

    /run?test=comb_pitch&path=internal     starts a test there is, one at a time
    /status                                the test that runs, or the last result
    /result
"""
import argparse
import hmac
import http.server
import json
import os
import secrets
import subprocess
import sys
import threading
import time
from pathlib import Path
from urllib.parse import parse_qs, urlparse

ROOT = Path(__file__).resolve().parent.parent
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from audio_ears.suites.test_names import is_test  # noqa: E402
from audio_ears.suites.validators import discover_plugin_artifact  # noqa: E402

ADDRESS = "127.0.0.1"
PORT = 8891
PATHS = ("all", "internal", "ur22", "ui")
# A page loaded from a file has this origin, and the report is one.
REPORT_ORIGIN = "null"
# The report's button of gate A: no test of a suite, but the validator over the plugin built last.
CLAP_CHECK = "gate-a-clap"


def arguments(test: str, path: str) -> list[str]:
    """What `audio_ears` is called with for a button of the report."""
    if test == CLAP_CHECK:
        return ["--validate-clap", discover_plugin_artifact("clap", str(ROOT)) or str(ROOT / "zig-out" / "worldsynth.clap")]
    return ["--test", test, "--path", path]


class Runner:
    """One test at a time, started as a program with its arguments, never through a shell."""

    def __init__(self, command=(sys.executable, "-m", "audio_ears")):
        self.command = list(command)
        self.lock = threading.Lock()
        self.running = False
        self.test = self.path = None
        self.started = 0.0
        self.output = ""
        self.last_result = None

    def start(self, test: str, path: str) -> str | None:
        """None when it started, else the name of the test that runs."""
        with self.lock:
            if self.running:
                return self.test
            self.running = True
            self.test, self.path, self.started, self.output = test, path, time.time(), ""
        threading.Thread(target=self._run, args=(test, path), daemon=True).start()
        return None

    def _run(self, test: str, path: str) -> None:
        command = [*self.command, *arguments(test, path)]
        try:
            result = subprocess.run(command, cwd=ROOT, capture_output=True, text=True, timeout=600)
            output = result.stdout + result.stderr
        except Exception as e:
            output = f"ERROR: {e}"
        with self.lock:
            self.running = False
            self.output = output
            self.last_result = {"test": test, "path": path, "output": output, "duration": time.time() - self.started}

    def status(self) -> dict:
        with self.lock:
            return {"running": self.running, "test": self.test, "path": self.path,
                    "elapsed": time.time() - self.started if self.running else 0, "last_result": self.last_result}

    def result(self) -> dict:
        with self.lock:
            return {"running": self.running, "output": self.output, "last_result": self.last_result}


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        url = urlparse(self.path)
        params = {key: values[0] for key, values in parse_qs(url.query).items()}
        # No origin: no page asks, but a program of this machine.
        if self.headers.get("Origin", REPORT_ORIGIN) != REPORT_ORIGIN:
            self._json(403, {"error": "only the report is answered"}, readable=False)
        elif not hmac.compare_digest(params.get("token", "").encode(), self.server.token.encode()):
            self._json(403, {"error": "no token or a wrong one"}, readable=False)
        elif url.path == "/run":
            self._run(params.get("test", ""), params.get("path", "all"))
        elif url.path == "/status":
            self._json(200, self.server.runner.status())
        elif url.path == "/result":
            self._json(200, self.server.runner.result())
        else:
            self._json(404, {"error": "not found"})

    def _run(self, test: str, path: str) -> None:
        if path not in PATHS:
            self._json(400, {"error": f"a path is one of {', '.join(PATHS)}"})
        elif test != CLAP_CHECK and not is_test(test):
            self._json(400, {"error": "no test of that name"})
        elif running := self.server.runner.start(test, path):
            self._json(409, {"error": f"already running: {running}"})
        else:
            self._json(200, {"started": test, "path": path})

    def _json(self, code: int, data: dict, readable: bool = True) -> None:
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        if readable:
            self.send_header("Access-Control-Allow-Origin", REPORT_ORIGIN)
        self.end_headers()
        self.wfile.write(json.dumps(data).encode())

    def log_message(self, format, *args):
        pass  # Suppress default logging


def make_server(token: str, runner: Runner | None = None, port: int = PORT) -> http.server.ThreadingHTTPServer:
    server = http.server.ThreadingHTTPServer((ADDRESS, port), Handler)
    server.token = token
    server.runner = runner or Runner()
    return server


def write_open_page(page: Path, report: Path, token: str) -> None:
    """The page that opens `report` with the token: readable by its user alone, and gone with `ear report`."""
    page.unlink(missing_ok=True)
    fd = os.open(page, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        target = json.dumps(f"{report.resolve().as_uri()}#runner={token}")
        f.write(f"<!doctype html><meta charset=utf-8><script>location.replace({target})</script>\n")


def main() -> None:
    parser = argparse.ArgumentParser(description="Runs tests from the HTML report")
    parser.add_argument("--report", type=Path, required=True)
    parser.add_argument("--open", type=Path, required=True, help="the page to open the report with, written at the start")
    args = parser.parse_args()
    token = secrets.token_hex(16)
    server = make_server(token)
    write_open_page(args.open, args.report, token)
    print(f"Test runner on {ADDRESS}:{PORT} for {args.report}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nStopped.")


if __name__ == "__main__":
    main()
