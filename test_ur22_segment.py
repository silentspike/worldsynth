#!/usr/bin/env python3
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from audio_ears.core import capture
from audio_ears.core.gates import evaluate_gate_d


def _pack_s24le(sample: float) -> bytes:
    clipped = max(-1.0, min(0.999999, sample))
    value = int(round(clipped * ((1 << 23) - 1)))
    return value.to_bytes(4, byteorder="little", signed=True)[:3]


def _write_stereo_s24le(path: Path, frames: list[tuple[float, float]]) -> None:
    payload = bytearray()
    for left, right in frames:
        payload.extend(_pack_s24le(left))
        payload.extend(_pack_s24le(right))
    path.write_bytes(payload)


class LoadUr22SegmentTests(unittest.TestCase):
    def test_reads_the_session_of_this_run_and_not_one_left_elsewhere(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            root = Path(tmpdir)
            wav_dir = root / "wav"
            appliance_dir = root / "srv_ears"
            nfs_dir = root / "nfs"
            wav_dir.mkdir()
            appliance_dir.mkdir()
            nfs_dir.mkdir()

            (wav_dir / "probe.ur22").write_text("0,9999")
            _write_stereo_s24le(
                wav_dir / "_ur22_session.raw",
                [(0.25, -0.25), (0.5, -0.5)],
            )
            for old in (appliance_dir, nfs_dir):
                _write_stereo_s24le(old / "ears_ur22_session.raw", [(0.75, 0.75), (0.75, 0.75)])

            with mock.patch.object(capture, "WAV_DIR", wav_dir), \
                    mock.patch.object(capture, "NFS_DIR", nfs_dir), \
                    mock.patch.object(capture, "APPLIANCE_EARS_DIR", str(appliance_dir)), \
                    mock.patch.object(capture, "_is_local_appliance", return_value=True):
                segment = capture.load_ur22_segment("probe")

            self.assertIsNotNone(segment)
            left, right, sr = segment
            self.assertEqual(sr, capture.SAMPLE_RATE)
            self.assertEqual(len(left), 2)
            self.assertAlmostEqual(left[0], 0.25, places=5)
            self.assertAlmostEqual(right[0], -0.25, places=5)
            self.assertAlmostEqual(left[1], 0.5, places=5)
            self.assertAlmostEqual(right[1], -0.5, places=5)

    def test_falls_back_to_cached_session_file(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            root = Path(tmpdir)
            wav_dir = root / "wav"
            appliance_dir = root / "srv_ears"
            nfs_dir = root / "nfs"
            wav_dir.mkdir()
            appliance_dir.mkdir()
            nfs_dir.mkdir()

            (wav_dir / "probe.ur22").write_text("0,9999")
            _write_stereo_s24le(
                wav_dir / "_ur22_session.raw",
                [(0.125, -0.125)],
            )

            with mock.patch.object(capture, "WAV_DIR", wav_dir), \
                    mock.patch.object(capture, "NFS_DIR", nfs_dir), \
                    mock.patch.object(capture, "APPLIANCE_EARS_DIR", str(appliance_dir)), \
                    mock.patch.object(capture, "_is_local_appliance", return_value=False):
                segment = capture.load_ur22_segment("probe")

            self.assertIsNotNone(segment)
            left, right, _ = segment
            self.assertEqual(len(left), 1)
            self.assertAlmostEqual(left[0], 0.125, places=5)
            self.assertAlmostEqual(right[0], -0.125, places=5)

    def test_collect_ur22_signal_results_uses_current_run_files_only(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            root = Path(tmpdir)
            wav_dir = root / "wav"
            appliance_dir = root / "srv_ears"
            nfs_dir = root / "nfs"
            wav_dir.mkdir()
            appliance_dir.mkdir()
            nfs_dir.mkdir()

            _write_stereo_s24le(
                wav_dir / "_ur22_session.raw",
                [(0.25, 0.25), (0.25, 0.25)],
            )

            old_meta = wav_dir / "dispatch_old.ur22"
            old_meta.write_text("0,12")
            cal_meta = wav_dir / "cal_level_ref.ur22"
            cal_meta.write_text("0,12")
            current_meta = wav_dir / "dispatch_new.ur22"
            current_meta.write_text("0,12")

            cutoff = current_meta.stat().st_mtime - 0.1
            stale = cutoff - 10
            import os
            os.utime(old_meta, (stale, stale))
            os.utime(cal_meta, (current_meta.stat().st_mtime, current_meta.stat().st_mtime))

            with mock.patch.object(capture, "WAV_DIR", wav_dir), \
                    mock.patch.object(capture, "NFS_DIR", nfs_dir), \
                    mock.patch.object(capture, "APPLIANCE_EARS_DIR", str(appliance_dir)), \
                    mock.patch.object(capture, "_is_local_appliance", return_value=True):
                results = capture.collect_ur22_signal_results(modified_after=cutoff)

            self.assertEqual([entry["name"] for entry in results], ["dispatch_new"])
            self.assertGreater(results[0]["ur22_rms"], -20)


class GateDTests(unittest.TestCase):
    def test_gate_d_uses_ur22_noise_floor_key(self) -> None:
        gate = evaluate_gate_d(
            {"ur22_noise_floor_db": -90.0},
            [{"ur22_rms": -30.0}, {"ur22_rms": -32.0}],
        )
        self.assertTrue(gate.passed)
        self.assertEqual(gate.tests[0]["detail"], "noise_floor=-90.0dB")

    def test_gate_d_prefers_attached_ur22_scores(self) -> None:
        gate = evaluate_gate_d(
            {"ur22_noise_floor_db": -90.0},
            [{"name": "ui_q1", "ur22_rms": -300.0}],
            [
                {
                    "name": "Q1",
                    "gate": "quality",
                    "passed": True,
                    "ur22_verify_score": 10.0,
                    "ur22_verify_detail": "relative level ok",
                },
                {"name": "D1", "gate": "digital", "passed": True, "informational": True},
            ],
        )

        self.assertTrue(gate.passed)
        self.assertEqual(gate.summary, "Cal: valid | UR22 scores: 1/1")

    def test_gate_d_fails_low_attached_ur22_score(self) -> None:
        gate = evaluate_gate_d(
            {"ur22_noise_floor_db": -90.0},
            [{"name": "ui_q1", "ur22_rms": -20.0}],
            [{"name": "Q1", "gate": "quality", "passed": True, "ur22_verify_score": 5.0}],
        )

        self.assertFalse(gate.passed)
        self.assertEqual(gate.summary, "Cal: valid | UR22 scores: 0/1")


    def test_gate_d_fails_when_one_recording_of_a_group_is_bad(self) -> None:
        import audio_ears.core.gates as ears_gates

        for module in (ears_gates,):
            with self.subTest(module=module.__name__):
                tests = [{
                    "name": "Q1", "gate": "quality", "passed": True,
                    "ur22_verify_score": 9.0, "ur22_verify_min": 5.0,
                    "ur22_verify_worst": "rec_e: level off by 3.0dB",
                    "ur22_verify_detail": "4/5 ok | verify 9.0",
                }]
                gate = module.evaluate_gate_d({"ur22_noise_floor_db": -90.0}, [], tests)
                self.assertFalse(gate.passed)
                self.assertEqual(gate.summary, "Cal: valid | UR22 scores: 0/1")
                self.assertIn("rec_e: level off by 3.0dB", gate.tests[-1]["detail"])

                tests[0]["ur22_verify_min"] = 10.0
                self.assertTrue(module.evaluate_gate_d({"ur22_noise_floor_db": -90.0}, [], tests).passed)

    def test_gate_d_fails_when_the_ur22_recording_lost_samples(self) -> None:
        import audio_ears.core.gates as ears_gates

        tests = [{"name": "Q1", "gate": "quality", "passed": True, "ur22_verify_score": 10.0, "ur22_verify_min": 10.0}]
        cal = {"ur22_noise_floor_db": -90.0}
        for module in (ears_gates,):
            with self.subTest(module=module.__name__):
                clean = module.evaluate_gate_d(cal, [], tests, capture_checked=True, capture_overruns=0)
                self.assertTrue(clean.passed)
                self.assertEqual(clean.tests[0]["name"], "D-UR22-Capture")

                lost = module.evaluate_gate_d(cal, [], tests, capture_checked=True, capture_overruns=2)
                self.assertFalse(lost.passed)
                self.assertIn("2 overrun(s)", lost.tests[0]["detail"])

                unknown = module.evaluate_gate_d(cal, [], tests, capture_checked=True, capture_overruns=None)
                self.assertFalse(unknown.passed)
                self.assertIn("unknown", unknown.tests[0]["detail"])

                self.assertTrue(module.evaluate_gate_d(cal, [], tests).passed)


class Ur22CaptureDeviceTests(unittest.TestCase):
    """The UR22 must be addressed by ALSA card id; card indices change per reboot."""

    def _start_and_collect_commands(self, module, *, local: bool) -> list[str]:
        commands: list[str] = []

        def record(cmd, *args, **kwargs):
            commands.append(cmd if isinstance(cmd, str) else " ".join(str(part) for part in cmd))
            return mock.Mock(returncode=0, poll=lambda: None, stdout=f"{tmpdir}\n", stderr="")

        with tempfile.TemporaryDirectory() as tmpdir:
            with mock.patch.object(module, "UR22_REMOTE_DIR", tmpdir), \
                    mock.patch.object(module, "UR22_SESSION_DIR", tmpdir), \
                    mock.patch.object(module, "UR22_REMOTE_PATH", None), \
                    mock.patch.object(module, "_ur22_proc", None), \
                    mock.patch.object(module, "_ur22_start_time", None), \
                    mock.patch.object(module, "_is_remote", False), \
                    mock.patch("audio_ears.core.engine_info.engine_info", return_value={"commit": "abc1234"}), \
                    mock.patch.object(module, "UR22_LOCAL_SESSION", Path(tmpdir) / "local_session.raw"), \
                    mock.patch.object(module, "UR22_LOCAL_START_STAMP", Path(tmpdir) / "local_session.raw.start"), \
                    mock.patch.object(module, "_is_local", return_value=local), \
                    mock.patch.object(module, "_wait_for_capture_file", return_value=True), \
                    mock.patch.object(module, "_kill_arecord"), \
                    mock.patch.object(module.time, "sleep"), \
                    mock.patch.object(module.subprocess, "run", side_effect=record), \
                    mock.patch.object(module.subprocess, "Popen", side_effect=record):
                module.ur22_capture_start()
        return [cmd for cmd in commands if "arecord" in cmd]

    def test_capture_start_records_from_named_ur22_card(self) -> None:
        from audio_ears.core import ur22 as ears_ur22

        for module in (ears_ur22,):
            for local in (True, False):
                with self.subTest(module=module.__name__, local=local):
                    arecord_cmds = self._start_and_collect_commands(module, local=local)
                    self.assertEqual(len(arecord_cmds), 1, arecord_cmds)
                    self.assertIn("-D hw:UR22 ", arecord_cmds[0])
                    self.assertNotIn("hw:0", arecord_cmds[0])
                    self.assertIn(f" -d {module.UR22_MAX_CAPTURE_S} ", arecord_cmds[0])
                    # Session start is stamped on the appliance clock right before
                    # arecord, which writes into a pipe and logs its overruns.
                    cmd = arecord_cmds[0]
                    # (arecord runs verbose since the recorder logs its buffer: "arecord -v -D".)
                    self.assertLess(cmd.index(".start; "), cmd.index("arecord -v -D"))
                    self.assertIn("date +%s.%N > ", cmd)
                    # What arecord says (its buffer, its overruns) goes to the log,
                    # each line with the time it was said; what it records goes
                    # through a pipe to the copier.
                    self.assertRegex(
                        cmd,
                        r'arecord -v -D hw:UR22 [^|]* 2>&1 1>&3 \| while IFS= read -r line; '
                        r'do echo "\$\(date \+%s\.%N\) \$line"; done >> \S*ears_ur22_session\.raw\.log; \} 3>&1 \| python3 ',
                    )
                    self.assertRegex(cmd, r"\| python3 \S*ears_ur22_session\.raw\.copier\.py \S*ears_ur22_session\.raw$")


    def test_cleanup_after_aborted_run_stops_arecord_and_keeps_the_recording(self) -> None:
        from audio_ears.core import ur22 as ears_ur22

        for module in (ears_ur22,):
            with self.subTest(module=module.__name__):
                order: list[str] = []
                running = mock.Mock()
                running.poll.return_value = None

                def record(cmd, *args, **kwargs):
                    order.append(" ".join(str(part) for part in cmd))
                    return mock.Mock(returncode=0, stdout="", stderr="")

                with mock.patch.object(module, "_ur22_proc", running), \
                        mock.patch.object(module, "_ur22_start_time", 1.0), \
                        mock.patch.object(module, "_is_remote", True), \
                        mock.patch.object(module, "UR22_REMOTE_PATH", "/x/ears_ur22_session.raw"), \
                        mock.patch.object(module, "_is_local", return_value=False), \
                        mock.patch.object(module.subprocess, "run", side_effect=record):
                    module.cleanup_ur22_session()
                    self.assertIsNone(module._ur22_proc)

                self.assertEqual(len(order), 2, order)
                self.assertIn("pkill -INT -f 'arecord.*ears_ur22'", order[0])
                self.assertIn("keep /tmp/ears_ur22", order[1])
                running.wait.assert_called_once()


if __name__ == "__main__":
    unittest.main()
