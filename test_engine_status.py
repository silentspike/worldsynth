#!/usr/bin/env python3
"""Xrun counters of the engine and their use in Gate B."""
import json
import unittest
from unittest import mock

import audio_ears.core.gates as ears_gates
from audio_ears.core import engine_status


class XrunDeltaTests(unittest.TestCase):
    def test_counts_callback_and_device_xruns(self) -> None:
        before = {"callback_overruns": 2, "device_xruns": 1}
        after = {"callback_overruns": 3, "device_xruns": 4}
        self.assertEqual(engine_status.xrun_delta(before, after), 4)
        self.assertEqual(engine_status.xrun_delta(before, dict(before)), 0)

    def test_missing_reading_is_not_measured(self) -> None:
        reading = {"callback_overruns": 0, "device_xruns": 0}
        self.assertIsNone(engine_status.xrun_delta(None, reading))
        self.assertIsNone(engine_status.xrun_delta(reading, None))

    def test_engine_without_device_counter_is_not_measured(self) -> None:
        old_engine = {"callback_overruns": 0, "device_xruns": None}
        self.assertIsNone(engine_status.xrun_delta(old_engine, old_engine))

    def test_recorded_restart_adds_what_the_old_engine_counted(self) -> None:
        before = {"callback_overruns": 0, "device_xruns": 2}
        at_restart = {"callback_overruns": 1, "device_xruns": 3}  # 2 new ones before the restart
        after = {"callback_overruns": 0, "device_xruns": 1}  # fresh engine, 1 since its start
        self.assertEqual(engine_status.xrun_delta(before, after, restarts=[at_restart]), 3)
        clean = {"callback_overruns": 0, "device_xruns": 0}
        self.assertEqual(engine_status.xrun_delta(before, clean, restarts=[before, clean]), 0)
        # A restart whose last reading is missing cannot be judged.
        self.assertIsNone(engine_status.xrun_delta(before, after, restarts=[None]))

    def test_note_restart_records_the_reading(self) -> None:
        reading = {"callback_overruns": 0, "device_xruns": 4}
        engine_status.clear_restarts()
        with mock.patch.object(engine_status, "read_xrun_counters", return_value=reading):
            engine_status.note_restart()
        try:
            before = {"callback_overruns": 0, "device_xruns": 1}
            after = {"callback_overruns": 0, "device_xruns": 0}
            self.assertEqual(engine_status.xrun_delta(before, after), 3)
        finally:
            engine_status.clear_restarts()
        self.assertIsNone(engine_status.xrun_delta(before, after))

    def test_engine_restart_is_not_measured(self) -> None:
        before = {"callback_overruns": 5, "device_xruns": 2}
        after = {"callback_overruns": 0, "device_xruns": 0}
        self.assertIsNone(engine_status.xrun_delta(before, after))


class ReadXrunCountersTests(unittest.TestCase):
    def _read(self, frames):
        sock = mock.Mock()
        with mock.patch.object(engine_status, "ws_connect", return_value=sock), \
                mock.patch.object(engine_status, "ws_send_text") as send, \
                mock.patch.object(engine_status, "ws_recv", side_effect=frames):
            result = engine_status.read_xrun_counters(timeout_s=1.0)
        self.assertEqual(json.loads(send.call_args.args[1]), {"cmd": "metering"})
        sock.close.assert_called_once()
        return result

    def test_reads_both_counters_and_skips_other_replies(self) -> None:
        result = self._read([
            b'{"ok":true,"cmd":"note_on"}',
            b"not json",
            b'{"type":"metering","xruns":3,"device_xruns":2,"clips":0}',
        ])
        self.assertEqual(result, {"callback_overruns": 3, "device_xruns": 2})

    def test_engine_without_device_counter(self) -> None:
        result = self._read([b'{"type":"metering","xruns":0,"clips":0}'])
        self.assertEqual(result, {"callback_overruns": 0, "device_xruns": None})

    def test_unreachable_engine(self) -> None:
        with mock.patch.object(engine_status, "ws_connect", side_effect=OSError("refused")):
            self.assertIsNone(engine_status.read_xrun_counters(timeout_s=0.2))


class GateBTests(unittest.TestCase):
    def test_gate_b_needs_a_measured_zero(self) -> None:
        for module in (ears_gates,):
            with self.subTest(module=module.__name__):
                self.assertTrue(module.evaluate_gate_b(xrun_count=0).passed)

                failed = module.evaluate_gate_b(xrun_count=2)
                self.assertFalse(failed.passed)
                self.assertEqual(failed.tests[0]["detail"], "2 XRuns detected")

                unmeasured = module.evaluate_gate_b(xrun_count=None)
                self.assertFalse(unmeasured.passed)
                self.assertIn("not measured", unmeasured.tests[0]["detail"])
                self.assertFalse(module.evaluate_gate_b().passed)


class Ur22SessionTests(unittest.TestCase):
    def test_overruns_are_counted_from_the_arecord_log(self) -> None:
        from audio_ears.core import ur22_session

        clean = "Recording raw data 'stdin' : Signed 24 bit Little Endian in 3bytes, Rate 48000 Hz, Stereo\nAborted by signal Interrupt...\n"
        self.assertEqual(ur22_session.count_overruns(clean), 0)
        lossy = clean + "overrun!!! (at least 351.204 ms long)\noverrun!!! (at least 12.000 ms long)\n"
        self.assertEqual(ur22_session.count_overruns(lossy), 2)

        with mock.patch.object(ur22_session, "last_overruns", 7):
            self.assertIsNone(ur22_session.record_log(None))
            self.assertIsNone(ur22_session.last_overruns)
            self.assertEqual(ur22_session.record_log(lossy), 2)
            self.assertEqual(ur22_session.last_overruns, 2)

    def test_the_log_tells_buffer_priority_and_every_overrun(self) -> None:
        from audio_ears.core import ur22_session

        log = (
            "1795169547.722842144 Hardware PCM card 0 'Steinberg UR22' device 0 subdevice 0\n"
            "1795169547.732718234   buffer_size  : 256\n"
            "1795169547.733926944   period_size  : 128\n"
            "1795169548.720838057 pid 263964's current scheduling policy: SCHED_FIFO\n"
            "1795169548.720838057 pid 263964's current scheduling priority: 70\n"
            "1795169657.922842144 overrun!!! (at least 33.412 ms long)\n"
            "1795169657.923000000 Status:\n"
            "1795169700.000000000 overrun!!!\n"
        )
        self.assertEqual(ur22_session.count_overruns(log), 2)
        self.assertEqual(ur22_session.describe_log(log, 48000), [
            "recorder: buffer 256 frames (5.3 ms), SCHED_FIFO 70",
            "overrun +110.2 s: at least 33.412 ms",
            "overrun +152.3 s: length not reported",
        ])
        # A log without stamps (a session of the recorder as it was) is counted as before.
        self.assertEqual(ur22_session.describe_log("overrun!!! (at least 12.000 ms long)\n", 48000), [])

    def test_capture_command_keeps_the_stop_pattern_and_the_start_stamp(self) -> None:
        import re

        from audio_ears.core import ur22_session

        cmd = ur22_session.capture_command("hw:UR22", 48000, 14400, "/srv/ears/ears_ur22_session.raw")
        arecord = cmd[cmd.index("arecord -v"):cmd.index("| while")]
        self.assertRegex(arecord, ur22_session.STOP_PATTERN)
        self.assertIn("-D hw:UR22", arecord)
        # stderr goes to the log by way of the loop that stamps every line, the sound to the copier.
        self.assertTrue(arecord.rstrip().endswith("2>&1 1>&3"))
        self.assertIn(">> /srv/ears/ears_ur22_session.raw.log; } 3>&1 | python3", cmd)
        self.assertLess(cmd.index("date +%s.%N > /srv/ears/ears_ur22_session.raw.start"), cmd.index("arecord -v"))
        # Just under the audio thread of the engine (80), and settable for a comparison.
        self.assertIn(f"chrt -f {ur22_session.ARECORD_RT_PRIORITY} true", cmd)
        self.assertLess(ur22_session.COPIER_RT_PRIORITY, ur22_session.ARECORD_RT_PRIORITY)
        self.assertLess(ur22_session.ARECORD_RT_PRIORITY, 80)
        self.assertIn("chrt -f 5 true", ur22_session.capture_command("hw:UR22", 48000, 10, "/tmp/ears_ur22/s.raw", priority=5))
        # The copier must not match the stop pattern, or it would be interrupted before it has flushed.
        self.assertIsNone(re.search(ur22_session.STOP_PATTERN, cmd[cmd.index("| python3"):]))
        self.assertIn("python3 /srv/ears/ears_ur22_session.raw.copier.py /srv/ears/ears_ur22_session.raw", cmd)

    def test_copier_script_is_valid_python_and_gets_installed(self) -> None:
        from audio_ears.core import ur22_session

        compile(ur22_session.COPIER_SOURCE, "copier", "exec")
        self.assertIn('".clock"', ur22_session.COPIER_SOURCE)
        # The reader raises itself after the writer has been started, so the writer keeps the ordinary priority.
        raised = f"os.sched_setscheduler(0, os.SCHED_FIFO, os.sched_param({ur22_session.COPIER_RT_PRIORITY}))"
        self.assertLess(ur22_session.COPIER_SOURCE.index("writer.start()"), ur22_session.COPIER_SOURCE.index(raised))
        plain = ur22_session.copier_source(None)
        compile(plain, "copier", "exec")
        self.assertNotIn("sched_setscheduler", plain)
        install = ur22_session.install_copier_command("/srv/ears/ears_ur22_session.raw")
        self.assertTrue(install.startswith("cat > /srv/ears/ears_ur22_session.raw.copier.py <<'EARS_COPIER_EOF'\n"))
        self.assertTrue(install.endswith("\nEARS_COPIER_EOF"))
        self.assertIn("/srv/ears/ears_ur22_session.raw.clock", ur22_session.session_files("/srv/ears/ears_ur22_session.raw"))


if __name__ == "__main__":
    unittest.main()
