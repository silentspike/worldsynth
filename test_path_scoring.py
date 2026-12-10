#!/usr/bin/env python3
import unittest

import numpy as np
from unittest.mock import patch

from audio_ears.core.path_scoring import attach_ur22_scores, merge_path_results


class MergePathResultsTests(unittest.TestCase):
    def test_merge_path_results_attaches_ui_scores(self) -> None:
        base = [
            {"name": "P1-Smoothness", "objective_score": 5.0},
            {"name": "M1-BassIntegrity", "objective_score": 10.0},
        ]
        ui = [
            {"name": "P1-Smoothness", "objective_score": 8.0, "passed": True, "detail": "ui ok"},
        ]

        merged = merge_path_results(base, ui)

        self.assertEqual(merged[0]["internal_score"], 5.0)
        self.assertEqual(merged[0]["ui_score"], 8.0)
        self.assertEqual(merged[0]["ui_detail"], "ui ok")
        self.assertIsNone(merged[1]["ui_score"])


class AttachUr22ScoresTests(unittest.TestCase):
    @patch("audio_ears.core.path_scoring.score_ur22_recording")
    def test_attach_ur22_scores_caps_display_to_reference_path(self, score_mock) -> None:
        score_mock.side_effect = [
            {"score": 10.0, "detail": "a ok"},
            {"score": 5.0, "detail": "b warn"},
            None,
        ]
        results = [
            {"name": "P1-Smoothness", "internal_score": 5.0, "ui_score": 5.0},
            {"name": "M1-BassIntegrity"},
        ]
        mapping = {
            "P1-Smoothness": ["rec_a", "rec_b"],
            "M1-BassIntegrity": ["rec_missing"],
        }

        attach_ur22_scores(results, mapping, {"ur22_level_offset": -5.0})

        self.assertEqual(results[0]["ur22_verify_score"], 7.5)
        self.assertEqual(results[0]["ur22_verify_min"], 5.0)
        self.assertEqual(results[0]["ur22_verify_worst"], "b warn")
        self.assertEqual(results[0]["ur22_score"], 5.0)
        self.assertEqual(results[0]["ur22_detail"], "1/2 ok | verify 7.5 | capped to source floor 5.0")
        self.assertIsNone(results[1]["ur22_score"])
        self.assertEqual(results[1]["ur22_detail"], "N/A")

    def test_every_recording_counts_for_the_minimum(self) -> None:
        import audio_ears.core.path_scoring as ears_scoring

        for module in (ears_scoring,):
            with self.subTest(module=module.__name__), patch.object(module, "score_ur22_recording") as score_mock:
                # A capture the engine left silent is scored like any other:
                # 10 if the loopback is silent too, 0 if it is not.
                score_mock.side_effect = [
                    {"score": 10.0, "detail": "tone ok", "engine_rms": -20.0},
                    {"score": 0.0, "detail": "-40dB on the loopback while the engine is silent", "engine_rms": -160.0},
                ]
                results = [{"name": "G1", "internal_score": 10.0}]
                module.attach_ur22_scores(results, {"G1": ["a", "b"]}, {"gain_offset_db": -4.6})
                self.assertEqual(results[0]["ur22_verify_min"], 0.0)

    @patch("audio_ears.core.path_scoring.score_ur22_recording")
    def test_attach_ur22_scores_caps_to_lowest_available_source_path(self, score_mock) -> None:
        score_mock.return_value = {"score": 10.0, "detail": "clean"}
        results = [
            {"name": "M2-LeadClarity", "internal_score": 4.0, "ui_score": 8.0},
        ]

        attach_ur22_scores(results, {"M2-LeadClarity": ["mix_lead"]}, {"ur22_level_offset": -5.0})

        self.assertEqual(results[0]["ur22_verify_score"], 10.0)
        self.assertEqual(results[0]["ur22_score"], 4.0)
        self.assertIn("source floor 4.0", results[0]["ur22_detail"])

    @patch("audio_ears.core.path_scoring.score_ur22_recording")
    def test_attach_ur22_scores_uses_capture_prefix_for_ui_runs(self, score_mock) -> None:
        score_mock.return_value = {"score": 10.0, "detail": "clean"}
        results = [{"name": "AE4-Granular", "internal_score": 9.0, "ui_score": 9.0}]

        attach_ur22_scores(
            results,
            {"AE4-Granular": ["ae_granular_density", "ui_ae_granular_size"]},
            {"gain_offset_db": -7.5},
            capture_prefix="ui_",
        )

        called_names = [call.args[0] for call in score_mock.call_args_list]
        self.assertEqual(called_names, ["ui_ae_granular_density", "ui_ae_granular_size"])
        self.assertEqual(results[0]["ur22_verify_score"], 10.0)

    @patch("audio_ears.core.path_scoring.score_ur22_recording")
    def test_ui_run_falls_back_to_unprefixed_recordings(self, score_mock) -> None:
        # mix_context, colored_noise and quality_tiers record under the same
        # names on both paths: "ui_<name>" does not exist for them.
        score_mock.side_effect = lambda name, cal, sr: None if name.startswith("ui_") else {"score": 10.0, "detail": "ok"}
        for module in (__import__("audio_ears.core.path_scoring", fromlist=["x"]),):
            results = [{"name": "M1", "objective_score": 10, "ui_score": 10}]
            module.attach_ur22_scores(results, {"M1": ["mix_bass"]}, {}, capture_prefix="ui_")
            self.assertEqual(results[0].get("ur22_verify_score"), 10.0)
            self.assertEqual([c.args[0] for c in score_mock.call_args_list], ["ui_mix_bass", "mix_bass"])

    @patch("audio_ears.core.path_scoring.score_ur22_recording")
    def test_attach_ur22_scores_leaves_unmapped_atomics_unmarked(self, score_mock) -> None:
        results = [{"name": "ae_granular_density", "objective_score": 9.0}]

        attach_ur22_scores(results, {"AE4-Granular": ["ae_granular_density"]}, {})

        score_mock.assert_not_called()
        self.assertNotIn("ur22_score", results[0])
        self.assertNotIn("ur22_detail", results[0])



class LinearCopy(unittest.TestCase):
    """A bright capture and what the converters make of it."""

    SR = 48000

    def _bright(self, seed: int = 3) -> np.ndarray:
        return np.random.default_rng(seed).standard_normal(self.SR * 2) * 0.2

    def test_a_phase_turned_copy_is_a_copy(self):
        from scipy.signal import butter, lfilter
        from audio_ears.core.path_scoring import linear_copy

        engine = self._bright()
        # A converter-like lowpass near the top of the band: flat in level
        # up to 16 kHz, but its phase turns the top octaves.
        b, a = butter(6, 21000.0, fs=self.SR)
        ur22 = 0.57 * lfilter(b, a, engine)
        plain = float(np.dot(engine, ur22) / np.sqrt(np.dot(engine, engine) * np.dot(ur22, ur22)))
        similarity, spread = linear_copy(engine, ur22, self.SR)
        self.assertLess(plain, 0.9)
        self.assertGreater(similarity, 0.99)
        self.assertLess(spread, 3.0)

    def test_another_signal_is_not_a_copy(self):
        from audio_ears.core.path_scoring import linear_copy

        similarity, _ = linear_copy(self._bright(3), self._bright(4), self.SR)
        self.assertLess(similarity, 0.3)

    def test_a_path_without_highs_is_not_a_faithful_copy(self):
        from scipy.signal import butter, lfilter
        from audio_ears.core.path_scoring import linear_copy

        engine = self._bright()
        b, a = butter(2, 3000.0, fs=self.SR)
        similarity, spread = linear_copy(engine, lfilter(b, a, engine), self.SR)
        self.assertGreater(similarity, 0.9)  # coherent ...
        self.assertGreater(spread, 3.0)      # ... but not flat

    def test_added_noise_lowers_the_similarity(self):
        from audio_ears.core.path_scoring import linear_copy

        engine = self._bright()
        noisy = engine + self._bright(5)
        similarity, _ = linear_copy(engine, noisy, self.SR)
        self.assertLess(similarity, 0.8)

if __name__ == "__main__":
    unittest.main()
