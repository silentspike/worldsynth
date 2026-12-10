#!/usr/bin/env python3
import json
import tempfile
import unittest
from pathlib import Path

import numpy as np

from audio_ears.core.gates import (
    GateID,
    GateResult,
    ReleaseDecision,
    evaluate_gate_a,
    evaluate_gate_c,
    evaluate_gate_e,
)
from audio_ears.core.report_html_v2 import save_html_report_v2
from audio_ears.core.report_json import save_json_report


class ReportJsonTests(unittest.TestCase):
    def test_save_json_report_keeps_full_results(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            output_dir = Path(tmpdir)
            results = [{"name": "P1-Smoothness", "passed": False, "objective_score": 5.0, "detail": "x"}]
            path = save_json_report(output_dir, "filters", {}, {"executed_suites": ["filters"]}, results, [])
            data = json.loads(path.read_text())
            self.assertIn("results", data)
            self.assertEqual(data["results"][0]["detail"], "x")

    def test_save_json_report_excludes_informational_rows_from_summary(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            output_dir = Path(tmpdir)
            results = [
                {"name": "1-Dispatch", "passed": True, "objective_score": 8.0, "detail": "x"},
                {"name": "22-NoiseFloor", "passed": True, "objective_score": 7.0, "informational": True, "detail": "digital"},
            ]
            decision = ReleaseDecision(gates={
                GateID.C: GateResult(gate=GateID.C, passed=True, tests=results, summary="ok")
            })
            path = save_json_report(
                output_dir,
                "filters",
                {},
                {"executed_suites": ["filters"]},
                results,
                [],
                decision=decision,
            )
            data = json.loads(path.read_text())
            self.assertEqual(data["total_tests"], 1)
            self.assertEqual(data["informational"], 1)
            self.assertEqual(data["passed"], 1)
            self.assertIn("gates", data)

    def test_save_json_report_normalizes_numpy_bools(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            output_dir = Path(tmpdir)
            results = [{
                "name": "P2-BassRetain",
                "passed": np.bool_(False),
                "objective_score": np.float32(8.0),
                "detail": "worst=-8.0dB",
            }]
            path = save_json_report(output_dir, "release", {}, {}, results, [])
            data = json.loads(path.read_text())
            self.assertIs(data["results"][0]["passed"], False)
            self.assertIsInstance(data["results"][0]["objective_score"], float)


class ReportHtmlV2Tests(unittest.TestCase):
    def test_gate_e_shows_not_run_mix_context_rows_when_suite_missing(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            output_dir = Path(tmpdir)
            decision = ReleaseDecision(
                gates={
                    GateID.E: GateResult(
                        gate=GateID.E,
                        passed=True,
                        tests=[{"name": "P8-VocalQual", "passed": False, "objective_score": 5.0, "detail": "prom=-22dB"}],
                        summary="1/1 premium tests",
                    )
                }
            )
            metadata = {
                "executed_suites": ["filters"],
                "via_ui": False,
                "ur22_active": True,
                "ui_executed_suites": [],
                "ur22_scored_suites": ["filters"],
            }
            path = save_html_report_v2(
                output_dir,
                "filters",
                decision,
                {},
                metadata,
                test_results=[{"name": "P8-VocalQual", "passed": False, "objective_score": 5.0, "suite": "filters"}],
                tier="dev",
            )
            html = path.read_text()
            self.assertIn("M1-BassIntegrity", html)
            self.assertIn("NOT RUN", html)
            self.assertIn("Signal Paths", html)
            self.assertIn("No UI client was active in this run", html)
            self.assertIn("1/1 suites scored via UR22", html)
            self.assertIn("Digital-only Checks", html)

    def test_signal_paths_show_partial_ui_coverage(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            output_dir = Path(tmpdir)
            decision = ReleaseDecision(gates={})
            metadata = {
                "executed_suites": ["filters", "mix_context"],
                "via_ui": True,
                "ur22_active": True,
                "ui_executed_suites": ["filters"],
                "ur22_scored_suites": ["filters"],
            }
            path = save_html_report_v2(
                output_dir,
                "release",
                decision,
                {},
                metadata,
                test_results=[],
                tier="release",
            )
            html = path.read_text()
            self.assertIn("PARTIAL", html)
            self.assertIn("1/2 suites replayed via UI", html)
            self.assertIn("1/2 suites scored via UR22", html)

    def test_informational_rows_render_as_info(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            output_dir = Path(tmpdir)
            gate_c = GateResult(
                gate=GateID.C,
                passed=True,
                tests=[{"name": "22-NoiseFloor", "passed": True, "objective_score": 7.0, "informational": True, "detail": "best=-300dB"}],
                summary="Hard: 1/1 | Quality: 0/0 | Digital: 1 informational",
            )
            decision = ReleaseDecision(gates={GateID.C: gate_c})
            path = save_html_report_v2(
                output_dir,
                "release",
                decision,
                {},
                {"executed_suites": ["filters"], "ui_executed_suites": [], "ur22_scored_suites": [], "ur22_active": False},
                test_results=gate_c.tests,
                tier="release",
            )
            html = path.read_text()
            self.assertIn("INFO", html)
            self.assertIn("digital-only informational", html)
            self.assertIn("excluded from release pass/fail scoring", html)


class GateATests(unittest.TestCase):
    def test_gate_a_requires_validation_paths(self) -> None:
        gate = evaluate_gate_a()
        self.assertFalse(gate.passed)
        self.assertEqual(gate.tests[0]["name"], "A-ValidationConfig")
        self.assertIn("No VST3 or CLAP validation path provided", gate.tests[0]["detail"])

    def test_gate_a_requires_supported_format_targets(self) -> None:
        gate = evaluate_gate_a(required_formats=["clap"])
        self.assertFalse(gate.passed)
        self.assertEqual(gate.tests[0]["name"], "A-clap-validator-Config")
        self.assertIn("No CLAP validation target provided or discovered", gate.tests[0]["detail"])

    def test_gate_a_can_skip_vst3_when_clap_is_decisive(self) -> None:
        gate = evaluate_gate_a(
            clap_result={"passed": True, "error": "OK"},
            required_formats=["clap"],
            skipped_formats={"vst3": "Skipped for this run: no VST3 build target or artifact detected"},
        )
        self.assertTrue(gate.passed)
        self.assertEqual(gate.pass_count, 1)
        self.assertEqual(gate.total_count, 1)
        self.assertIn("1 skipped", gate.summary)
        self.assertTrue(any(test.get("informational") for test in gate.tests))


class GateContractTests(unittest.TestCase):
    def test_gate_c_keeps_digital_rows_informational(self) -> None:
        gate = evaluate_gate_c([
            {"name": "1-Dispatch", "passed": True, "objective_score": 8.0, "gate": "hard"},
            {"name": "22-NoiseFloor", "passed": True, "objective_score": 7.0, "gate": "digital"},
        ])
        self.assertTrue(gate.passed)
        self.assertEqual(gate.total_count, 1)
        self.assertTrue(gate.tests[1]["informational"])
        self.assertIn("Digital: 1 informational", gate.summary)

    def test_gate_e_requires_nine_or_higher(self) -> None:
        gate = evaluate_gate_e([
            {"name": "P2-BassRetain", "passed": True, "objective_score": 8.0, "gate": "premium"},
        ])
        self.assertFalse(gate.passed)
        self.assertIn("P2-BassRetain", gate.blocker)


if __name__ == "__main__":
    unittest.main()
