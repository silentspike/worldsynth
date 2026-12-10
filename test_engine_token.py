#!/usr/bin/env python3
"""The clients bring the engine's token (#536), and find it where it is.

Run: python3 -m unittest test_engine_token
"""
import os
import pathlib
import socket
import subprocess
import tempfile
import threading
import unittest
from unittest import mock

from audio_ears.core import engine_token as et
from audio_ears.core import ws

TOKEN = "5a" * 16  # any 32 hex digits; written so no scanner takes it for a key
OTHER = "a5" * 16


class FakeSsh:
    """Stands in for `ssh <engine host> cat …`: answers with `token`."""

    def __init__(self, token):
        self.token = token
        self.calls = 0

    def __call__(self, cmd, **kwargs):
        self.calls += 1
        assert cmd[0] == "ssh" and "ws-token" in cmd[-1]
        if self.token is None:
            return subprocess.CompletedProcess(cmd, 255, "", "no route")
        return subprocess.CompletedProcess(cmd, 0, self.token + "\n", "")


class EngineToken(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.env = mock.patch.dict(os.environ, {"XDG_CONFIG_HOME": self.dir.name}, clear=False)
        self.env.start()
        os.environ.pop("WORLDSYNTH_WS_TOKEN", None)
        self.file = pathlib.Path(self.dir.name) / "worldsynth" / "ws-token"

    def tearDown(self):
        self.env.stop()
        self.dir.cleanup()

    def test_the_file_of_the_engines_host_is_read_and_no_ssh_is_asked(self):
        self.file.parent.mkdir(parents=True)
        self.file.write_text(TOKEN + "\n")
        ssh = FakeSsh(OTHER)
        self.assertEqual(et.engine_token("192.0.2.73", runner=ssh), TOKEN)
        self.assertEqual(et.engine_token("localhost", runner=ssh), TOKEN)
        self.assertEqual(ssh.calls, 0)

    def test_on_another_machine_the_token_is_fetched_once_and_kept_for_its_user_only(self):
        ssh = FakeSsh(TOKEN)
        copy = self.file.with_name("ws-token.192.0.2.73")
        self.assertEqual(et.engine_token("192.0.2.73", runner=ssh), TOKEN)
        self.assertEqual(copy.read_text().strip(), TOKEN)
        self.assertEqual(copy.stat().st_mode & 0o777, 0o600)
        self.assertEqual(et.engine_token("192.0.2.73", runner=ssh), TOKEN)
        self.assertEqual(ssh.calls, 1)

    def test_refused_the_copy_is_fetched_again(self):
        self.file.parent.mkdir(parents=True)
        self.file.write_text(OTHER + "\n")
        ssh = FakeSsh(TOKEN)
        self.assertEqual(et.engine_token("192.0.2.73", refresh=True, runner=ssh), TOKEN)
        self.assertEqual(self.file.with_name("ws-token.192.0.2.73").read_text().strip(), TOKEN)

    def test_the_copy_of_another_engines_token_leaves_this_machines_engine_its_own(self):
        # a development desktop: an engine of its own, and runs against the appliance.
        self.file.parent.mkdir(parents=True)
        self.file.write_text(OTHER + "\n")
        ssh = FakeSsh(TOKEN)
        self.assertEqual(et.engine_token("192.0.2.73", refresh=True, runner=ssh), TOKEN)
        self.assertEqual(self.file.read_text().strip(), OTHER)
        self.assertEqual(et.engine_token("127.0.0.1", runner=ssh), OTHER)
        self.assertEqual(et.engine_token("192.0.2.73", runner=ssh), TOKEN)
        self.assertEqual(ssh.calls, 1)

    def test_on_the_engines_host_a_refresh_reads_the_file(self):
        self.file.parent.mkdir(parents=True)
        self.file.write_text(TOKEN + "\n")
        self.assertEqual(et.engine_token("192.0.2.73", refresh=True, runner=FakeSsh(None)), TOKEN)

    def test_no_token_anywhere_says_where_it_comes_from(self):
        with self.assertRaises(RuntimeError) as caught:
            et.engine_token("192.0.2.73", runner=FakeSsh(None))
        self.assertIn("ssh", str(caught.exception))
        with self.assertRaises(RuntimeError):
            et.engine_token("localhost", runner=FakeSsh(TOKEN))

    def test_a_file_with_something_else_is_no_token(self):
        self.file.parent.mkdir(parents=True)
        self.file.write_text("not a token\n")
        with self.assertRaises(RuntimeError):
            et.engine_token("localhost", runner=FakeSsh(None))

    def test_the_environment_comes_first(self):
        with mock.patch.dict(os.environ, {"WORLDSYNTH_WS_TOKEN": OTHER}):
            self.assertEqual(et.engine_token("192.0.2.73", runner=FakeSsh(TOKEN)), OTHER)
            self.assertEqual(et.ws_path("192.0.2.73"), f"/?token={OTHER}")
            self.assertEqual(et.ws_url("192.0.2.73", 9090), f"ws://192.0.2.73:9090/?token={OTHER}")

    def test_the_answer_of_the_handshake(self):
        self.assertIsNone(et.handshake_refused(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n\r\n"))
        self.assertEqual(et.handshake_refused(b"HTTP/1.1 401 Unauthorized\r\n\r\n"), "HTTP/1.1 401 Unauthorized")
        self.assertEqual(et.handshake_refused(b"HTTP/1.1 403 Forbidden\r\n\r\n"), "HTTP/1.1 403 Forbidden")
        self.assertEqual(et.handshake_refused(b""), "")


class Handshake(unittest.TestCase):
    """ws_connect against a server that takes one token and refuses others."""

    def setUp(self):
        self.listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.listener.bind(("127.0.0.1", 0))
        self.listener.listen(4)
        self.port = self.listener.getsockname()[1]
        self.requests = []
        self.thread = threading.Thread(target=self.serve, daemon=True)
        self.thread.start()

    def tearDown(self):
        self.listener.close()

    def serve(self):
        while True:
            try:
                conn, _ = self.listener.accept()
            except OSError:
                return
            request = conn.recv(4096).decode()
            self.requests.append(request.split("\r\n", 1)[0])
            if f"token={TOKEN} " in request:
                conn.sendall(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n")
            else:
                conn.sendall(b"HTTP/1.1 401 Unauthorized\r\nConnection: Close\r\nContent-Length: 0\r\n\r\n")
            conn.close()

    def test_the_token_goes_with_the_request(self):
        with mock.patch.dict(os.environ, {"WORLDSYNTH_WS_TOKEN": TOKEN}):
            ws.ws_connect("127.0.0.1", self.port).close()
        self.assertEqual(self.requests, [f"GET /?token={TOKEN} HTTP/1.1"])

    def test_a_refused_connection_is_an_error_not_a_silent_socket(self):
        with mock.patch.dict(os.environ, {"WORLDSYNTH_WS_TOKEN": OTHER}):
            with self.assertRaises(ConnectionRefusedError) as caught:
                ws.ws_connect("127.0.0.1", self.port)
        self.assertIn("401", str(caught.exception))


if __name__ == "__main__":
    unittest.main()
