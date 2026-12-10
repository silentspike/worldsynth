#!/usr/bin/env python3
import threading
import unittest
from pathlib import Path

from audio_ears.core.calibrate import _record_with_action


class RecordWithActionTests(unittest.TestCase):
    def test_action_runs_while_record_is_active(self) -> None:
        started = threading.Event()
        released = threading.Event()
        observed = {}

        # Each waits for the other, so neither the one before the other nor the
        # one after it passes; how soon a thread gets a processor does not
        # matter (the recording had 10 ms to start).
        def record_fn():
            started.set()
            observed["action_during_record"] = released.wait(timeout=30.0)
            return Path("capture.raw")

        def action_fn():
            observed["started_before_action"] = started.wait(timeout=30.0)
            released.set()

        result = _record_with_action(record_fn, action_fn, start_delay_s=0.01)

        self.assertEqual(result, Path("capture.raw"))
        self.assertTrue(observed["started_before_action"])
        self.assertTrue(observed["action_during_record"])

    def test_record_exception_is_propagated(self) -> None:
        with self.assertRaisesRegex(RuntimeError, "boom"):
            _record_with_action(
                lambda: (_ for _ in ()).throw(RuntimeError("boom")),
                lambda: None,
                start_delay_s=0.0,
            )


if __name__ == "__main__":
    unittest.main()
