#!/usr/bin/env python3
"""Tiny HTTP server for running tests from the HTML report.

Listens on port 8891. The HTML report calls:
  fetch('/run?test=comb_pitch&path=internal')
  fetch('/run?test=1-Dispatch&path=all')
  fetch('/status')  → current running test or idle

Executes tests on the appliance via the ear wrapper.
"""
import http.server
import json
import subprocess
import threading
import time
import os
from urllib.parse import urlparse, parse_qs

PORT = 8891
EAR_PATH = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "ear")

_state = {
    "running": False,
    "test": None,
    "path": None,
    "started": 0,
    "output": "",
    "last_result": None,
}
_lock = threading.Lock()


def _run_test(test_name: str, path: str):
    global _state
    with _lock:
        _state["running"] = True
        _state["test"] = test_name
        _state["path"] = path
        _state["started"] = time.time()
        _state["output"] = ""

    try:
        cmd = [EAR_PATH, "test", test_name]
        if path != "all":
            cmd += ["--path", path]
        result = subprocess.run(cmd, capture_output=True, text=True, timeout=600)
        output = result.stdout + result.stderr
    except Exception as e:
        output = f"ERROR: {e}"

    with _lock:
        _state["running"] = False
        _state["output"] = output
        _state["last_result"] = {
            "test": test_name,
            "path": path,
            "output": output,
            "duration": time.time() - _state["started"],
        }


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        parsed = urlparse(self.path)
        params = parse_qs(parsed.query)

        if parsed.path == "/run":
            test = params.get("test", [""])[0]
            path = params.get("path", ["all"])[0]
            if not test:
                self._json(400, {"error": "missing test parameter"})
                return
            with _lock:
                if _state["running"]:
                    self._json(409, {"error": f"already running: {_state['test']}"})
                    return
            threading.Thread(target=_run_test, args=(test, path), daemon=True).start()
            self._json(200, {"started": test, "path": path})

        elif parsed.path == "/status":
            with _lock:
                self._json(200, {
                    "running": _state["running"],
                    "test": _state["test"],
                    "path": _state["path"],
                    "elapsed": time.time() - _state["started"] if _state["running"] else 0,
                    "last_result": _state["last_result"],
                })

        elif parsed.path == "/result":
            with _lock:
                self._json(200, {
                    "running": _state["running"],
                    "output": _state["output"],
                    "last_result": _state["last_result"],
                })

        else:
            self._json(404, {"error": "not found"})

    def _json(self, code, data):
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Access-Control-Allow-Origin", "*")
        self.end_headers()
        self.wfile.write(json.dumps(data).encode())

    def log_message(self, format, *args):
        pass  # Suppress default logging


if __name__ == "__main__":
    print(f"Test runner listening on http://localhost:{PORT}")
    print(f"  GET /run?test=comb_pitch&path=internal")
    print(f"  GET /status")
    print(f"  GET /result")
    server = http.server.HTTPServer(("", PORT), Handler)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nStopped.")
