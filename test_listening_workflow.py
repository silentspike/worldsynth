#!/usr/bin/env python3
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import numpy as np

from audio_ears.listening.workflow import load_completed_listening_results, prepare_listening_package


class ListeningWorkflowTests(unittest.TestCase):
    def test_prepare_listening_package_creates_private_manifests(self) -> None:
        class FakeBS1116Session:
            def __init__(self) -> None:
                self.trials = [type("Trial", (), {"hidden_ref_is_a": True})()]

            def save(self, output_dir: Path) -> Path:
                path = output_dir / "bs1116_demo.json"
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(json.dumps({"type": "BS.1116", "responses": []}))
                return path

        class FakeMUSHRASession:
            def __init__(self) -> None:
                trial = type("Trial", (), {
                    "conditions": {"B": "analog.wav"},
                    "hidden_ref_label": "A",
                    "anchor_label": "C",
                })()
                self.trials = [trial]

            def save(self, output_dir: Path) -> Path:
                path = output_dir / "mushra_demo.json"
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(json.dumps({"type": "MUSHRA/BS.1534", "responses": []}))
                return path

        with tempfile.TemporaryDirectory() as tmpdir:
            root = Path(tmpdir)
            result = {
                "name": "P1-Smoothness",
                "suite": "filters",
                "passed": False,
                "objective_score": 5.0,
            }
            recording_maps = {"filters": {"P1-Smoothness": ["sweep_cutoff"]}}
            fake_left = np.ones(48000, dtype=np.float32) * 0.1
            fake_right = np.ones(48000, dtype=np.float32) * 0.1

            with patch("audio_ears.listening.workflow._capture_path", return_value=root / "dummy.raw"), \
                 patch("audio_ears.listening.workflow.load_capture", return_value=(fake_left, fake_right, 48000)), \
                 patch("audio_ears.listening.workflow.load_ur22_segment", return_value=(fake_left, fake_right, 48000)), \
                 patch("audio_ears.listening.workflow._write_stereo_wav"), \
                 patch("audio_ears.listening.workflow.create_bs1116_session", return_value=FakeBS1116Session()), \
                 patch("audio_ears.listening.workflow.create_mushra_session", return_value=FakeMUSHRASession()):
                package = prepare_listening_package(
                    output_dir=root,
                    suite_label="release",
                    test_results=[result],
                    suite_recording_maps=recording_maps,
                    calibration={"gain_offset_db": 0.0},
                    max_cases=1,
                )

            package_dir = Path(package["package_dir"])
            self.assertEqual(package["case_count"], 1)
            self.assertTrue((package_dir / "private" / "bs1116_demo_manifest.json").exists())
            self.assertTrue((package_dir / "private" / "mushra_demo_manifest.json").exists())
            self.assertTrue((package_dir / "README.md").exists())
            self.assertTrue((package_dir / "index.json").exists())
            self.assertTrue((package_dir / "handover.html").exists())
            self.assertEqual(package["handover_html"], str(package_dir / "handover.html"))

    def test_load_completed_bs1116_results(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            root = Path(tmpdir)
            private_dir = root / "listening" / "release_001" / "private"
            public_dir = root / "listening" / "release_001" / "public"
            private_dir.mkdir(parents=True)
            public_dir.mkdir(parents=True)

            session_path = public_dir / "bs1116_demo.json"
            session_path.write_text(json.dumps({
                "type": "BS.1116",
                "responses": [{"trial_id": "trial_main", "grade_ref": 5.0, "grade_a": 5.0, "grade_b": 4.8}],
            }))
            (private_dir / "bs1116_demo_manifest.json").write_text(json.dumps({
                "type": "BS.1116",
                "case_name": "P1-Smoothness",
                "recording_name": "sweep_cutoff",
                "session_path": str(session_path),
                "hidden_ref_is_a": True,
                "threshold_0_to_10": 8.5,
            }))

            results = load_completed_listening_results(root)
            self.assertEqual(len(results), 1)
            self.assertEqual(results[0]["name"], "F-BS1116-P1-Smoothness")
            self.assertTrue(results[0]["passed"])

    def test_load_completed_mushra_results(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            root = Path(tmpdir)
            private_dir = root / "listening" / "release_001" / "private"
            public_dir = root / "listening" / "release_001" / "public"
            private_dir.mkdir(parents=True)
            public_dir.mkdir(parents=True)

            session_path = public_dir / "mushra_demo.json"
            session_path.write_text(json.dumps({
                "type": "MUSHRA/BS.1534",
                "responses": [{"trial_id": "trial_main", "scores": {"B": 92, "C": 25}}],
            }))
            (private_dir / "mushra_demo_manifest.json").write_text(json.dumps({
                "type": "MUSHRA/BS.1534",
                "case_name": "S2-Automation",
                "recording_name": "stress_automation",
                "session_path": str(session_path),
                "test_labels": ["B"],
                "hidden_ref_label": "A",
                "anchor_label": "C",
                "threshold_0_to_10": 8.5,
            }))

            results = load_completed_listening_results(root)
            self.assertEqual(len(results), 1)
            self.assertEqual(results[0]["name"], "F-MUSHRA-S2-Automation")
            self.assertTrue(results[0]["passed"])

    def test_prepare_listening_package_falls_back_when_listening_dir_is_read_only(self) -> None:
        class FakeBS1116Session:
            def __init__(self) -> None:
                self.trials = [type("Trial", (), {"hidden_ref_is_a": True})()]

            def save(self, output_dir: Path) -> Path:
                path = output_dir / "bs1116_demo.json"
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(json.dumps({"type": "BS.1116", "responses": []}))
                return path

        class FakeMUSHRASession:
            def __init__(self) -> None:
                trial = type("Trial", (), {
                    "conditions": {"B": "analog.wav"},
                    "hidden_ref_label": "A",
                    "anchor_label": "C",
                })()
                self.trials = [trial]

            def save(self, output_dir: Path) -> Path:
                path = output_dir / "mushra_demo.json"
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(json.dumps({"type": "MUSHRA/BS.1534", "responses": []}))
                return path

        with tempfile.TemporaryDirectory() as tmpdir:
            root = Path(tmpdir)
            locked = root / "listening"
            locked.mkdir()
            locked.chmod(0o555)
            result = {
                "name": "P1-Smoothness",
                "suite": "filters",
                "passed": False,
                "objective_score": 5.0,
            }
            recording_maps = {"filters": {"P1-Smoothness": ["sweep_cutoff"]}}
            fake_left = np.ones(48000, dtype=np.float32) * 0.1
            fake_right = np.ones(48000, dtype=np.float32) * 0.1

            with patch("audio_ears.listening.workflow._capture_path", return_value=root / "dummy.raw"), \
                 patch("audio_ears.listening.workflow.load_capture", return_value=(fake_left, fake_right, 48000)), \
                 patch("audio_ears.listening.workflow.load_ur22_segment", return_value=(fake_left, fake_right, 48000)), \
                 patch("audio_ears.listening.workflow._write_stereo_wav"), \
                 patch("audio_ears.listening.workflow.create_bs1116_session", return_value=FakeBS1116Session()), \
                 patch("audio_ears.listening.workflow.create_mushra_session", return_value=FakeMUSHRASession()):
                package = prepare_listening_package(
                    output_dir=root,
                    suite_label="release",
                    test_results=[result],
                    suite_recording_maps=recording_maps,
                    calibration={"gain_offset_db": 0.0},
                    max_cases=1,
                )

            self.assertIn("/listening_v2/", package["package_dir"])

    def test_load_completed_results_scans_fallback_listening_dirs(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            root = Path(tmpdir)
            private_dir = root / "listening_v2" / "release_001" / "private"
            public_dir = root / "listening_v2" / "release_001" / "public"
            private_dir.mkdir(parents=True)
            public_dir.mkdir(parents=True)

            session_path = public_dir / "bs1116_demo.json"
            session_path.write_text(json.dumps({
                "type": "BS.1116",
                "responses": [{"trial_id": "trial_main", "grade_ref": 5.0, "grade_a": 5.0, "grade_b": 4.8}],
            }))
            (private_dir / "bs1116_demo_manifest.json").write_text(json.dumps({
                "type": "BS.1116",
                "case_name": "P1-Smoothness",
                "recording_name": "sweep_cutoff",
                "session_path": str(session_path),
                "hidden_ref_is_a": True,
                "threshold_0_to_10": 8.5,
            }))

            results = load_completed_listening_results(root)
            self.assertEqual(len(results), 1)
            self.assertEqual(results[0]["name"], "F-BS1116-P1-Smoothness")


if __name__ == "__main__":
    unittest.main()
