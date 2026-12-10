#!/usr/bin/env python3
"""A suite knows what engine it measures, and does not measure a debug build (#547).

Run: python3 -m unittest test_engine_info
"""
import json
import os
import socket
import threading
import unittest
from unittest import mock

from audio_ears.core import engine_info as ei

TOKEN = "5a" * 16  # any 32 hex digits; written so no scanner takes it for a key


class FakeEngine:
    """Takes one WebSocket connection and answers engine_info as the engine does."""

    def __init__(self, build: str):
        self.build = build
        self.listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.listener.bind(("127.0.0.1", 0))
        self.listener.listen(1)
        self.port = self.listener.getsockname()[1]
        threading.Thread(target=self.serve, daemon=True).start()

    def serve(self):
        conn, _ = self.listener.accept()
        request = b""
        while b"\r\n\r\n" not in request:
            request += conn.recv(4096)
        conn.sendall(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n")
        conn.recv(4096)  # the client's command, masked
        # A metering frame first (binary), as the engine sends them unasked.
        conn.sendall(bytes([0x82, 4]) + b"\x00\x00\x00\x00")
        body = json.dumps({"cmd": "engine_info", "build": self.build, "voices": 512,
                           "period_frames": 64, "latency_us": 2667, "sample_rate": 48000}).encode()
        conn.sendall(bytes([0x81, len(body)]) + body)
        conn.close()
        self.listener.close()


class EngineInfo(unittest.TestCase):
    def setUp(self):
        self.env = mock.patch.dict(os.environ, {"WORLDSYNTH_WS_TOKEN": TOKEN})
        self.env.start()
        os.environ.pop(ei.ALLOW_DEBUG, None)

    def tearDown(self):
        self.env.stop()

    def test_the_engine_says_how_it_was_built(self):
        fake = FakeEngine("ReleaseFast")
        info = ei.engine_info("127.0.0.1", fake.port)
        self.assertEqual(info["build"], "ReleaseFast")
        self.assertEqual(info["voices"], 512)
        self.assertIsNone(ei.debug_refusal(info))

    def test_a_debug_engine_is_refused_unless_asked_for(self):
        fake = FakeEngine("Debug")
        info = ei.engine_info("127.0.0.1", fake.port)
        self.assertIn("debug build", ei.debug_refusal(info))
        with mock.patch.dict(os.environ, {ei.ALLOW_DEBUG: "1"}):
            self.assertIsNone(ei.debug_refusal(info))

    def test_the_metadata_of_every_run_names_the_build_measured(self):
        # The runner (the one core of laptop and appliance) puts it into the result JSON.
        from audio_ears.core import calibrate as laptop
        for module in (laptop,):
            with mock.patch("audio_ears.core.engine_info.engine_info", return_value={"build": "Debug", "voices": 512}):
                meta = module.collect_run_metadata()
            self.assertEqual("Debug", meta["engine_build"], module.__name__)
            self.assertEqual(512, meta["engine_voices"], module.__name__)
            with mock.patch("audio_ears.core.engine_info.engine_info", return_value=None):
                meta = module.collect_run_metadata()
            self.assertEqual("unknown", meta["engine_build"], module.__name__)

    def test_a_result_names_the_commit_of_the_engine_measured_and_none_is_an_error(self):
        # #547: all 37 results of the chain of 2026-12-02 read git_commit "unknown"; git rev-parse
        # ran where the run started, outside any tree. The commit is the engine's (engine_info).
        from audio_ears.core import calibrate
        info = {"build": "ReleaseFast", "voices": 512, "commit": "8f4a8ec1d2e3", "built": 1796222007,
                "sample_rate": 48000, "period_frames": 128}
        with mock.patch("audio_ears.core.engine_info.engine_info", return_value=info), \
                mock.patch("os.getcwd", return_value="/"):
            meta = calibrate.collect_run_metadata()
        self.assertEqual("8f4a8ec1d2e3", meta["git_commit"])
        self.assertEqual(1796222007, meta["engine_built"])
        self.assertEqual([], calibrate.metadata_problems(meta))
        with mock.patch("audio_ears.core.engine_info.engine_info", return_value=None):
            meta = calibrate.collect_run_metadata()
        problems = calibrate.metadata_problems(meta)
        # commit, build, and the rate and period it did not name
        self.assertEqual(3, len(problems), problems)
        self.assertIn("commit", problems[0])

    def test_a_run_on_an_engine_not_at_48_khz_and_128_frames_is_an_error(self):
        # Six suites of the UI path analyse at 48 kHz without asking; an engine at 44.1 kHz put
        # every frequency they read 8 % off without a line. The result says what the engine ran at.
        from audio_ears.core import calibrate, capture
        from audio_ears.suites import oscillators
        self.assertEqual(capture.SAMPLE_RATE, ei.EXPECTED_SAMPLE_RATE)
        self.assertEqual(oscillators.ENGINE_PERIOD, ei.EXPECTED_PERIOD_FRAMES)
        base = {"build": "ReleaseFast", "voices": 512, "commit": "8f4a8ec1d2e3", "built": 1796222007}
        self.assertIsNone(ei.runtime_refusal({**base, "sample_rate": 48000, "period_frames": 128}))
        refused = ei.runtime_refusal({**base, "sample_rate": 44100, "period_frames": 128})
        self.assertIn("sample_rate 48000 expected, the engine runs at 44100", refused)
        self.assertNotIn("period_frames", refused)
        refused = ei.runtime_refusal({**base, "sample_rate": 48000, "period_frames": 64})
        self.assertIn("period_frames 128 expected, the engine runs at 64", refused)
        self.assertIn("an unnamed rate", ei.runtime_refusal({**base, "period_frames": 128}))
        self.assertIsNone(ei.runtime_refusal(None))
        with mock.patch("audio_ears.core.engine_info.engine_info",
                        return_value={**base, "sample_rate": 96000, "period_frames": 128}):
            meta = calibrate.collect_run_metadata()
        self.assertEqual(96000, meta["sample_rate"], "what the engine ran at, not the 48000 assumed")
        problems = calibrate.metadata_problems(meta)
        self.assertEqual(1, len(problems), problems)
        self.assertIn("sample_rate 48000 expected, the engine runs at 96000", problems[0])

    def test_the_runner_stops_before_its_first_test_on_such_an_engine(self):
        # The check stands in front of the WebSocket connection, on both ways of the preflight.
        import inspect
        from audio_ears import __main__ as runner
        source = inspect.getsource(runner)
        check, connect = source.index("runtime_refusal(_engine_info())"), source.index("ws = ws_connect()\n    start_drain(ws)")
        self.assertLess(check, connect)
        self.assertLess(source.index("if pf_errors:"), check, "after the preflight with the UI as well")

    def test_no_engine_is_no_answer_and_no_refusal(self):
        unused = socket.socket()
        unused.bind(("127.0.0.1", 0))
        port = unused.getsockname()[1]
        unused.close()
        self.assertIsNone(ei.engine_info("127.0.0.1", port))
        self.assertIsNone(ei.debug_refusal(None))


if __name__ == "__main__":
    unittest.main()
