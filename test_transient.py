import math
import sys
import types
import unittest
from unittest import mock

import numpy as np

from audio_ears.analyzers.objective.transient import detect_clicks


def _fake_librosa(onsets):
    onset_mod = types.SimpleNamespace(
        onset_detect=lambda **kwargs: np.array(onsets, dtype=np.float32)
    )
    return types.SimpleNamespace(onset=onset_mod)


class DetectClicksTests(unittest.TestCase):
    def test_supplemental_onsets_do_not_flag_steady_tone(self):
        sr = 16000
        duration_s = 1.0
        t = np.arange(int(sr * duration_s), dtype=np.float32) / sr
        signal = 0.3 * np.sin(2.0 * math.pi * 220.0 * t)

        with mock.patch.dict(sys.modules, {"librosa": _fake_librosa([0.2, 0.4, 0.6])}):
            result = detect_clicks(signal, sr)

        self.assertEqual(result["click_count"], 0)
        self.assertFalse(result["has_clicks"])

    def test_delta_spike_still_registers_click(self):
        sr = 16000
        duration_s = 1.0
        t = np.arange(int(sr * duration_s), dtype=np.float32) / sr
        signal = 0.2 * np.sin(2.0 * math.pi * 220.0 * t)
        spike_index = int(sr * 0.45)
        signal[spike_index] += 0.9

        with mock.patch.dict(sys.modules, {"librosa": _fake_librosa([0.45])}):
            result = detect_clicks(signal, sr)

        self.assertGreaterEqual(result["click_count"], 1)
        self.assertTrue(result["has_clicks"])
        first = result["clicks"][0]
        self.assertAlmostEqual(first["time_s"], spike_index / sr, delta=0.01)
        self.assertEqual(first["type"], "delta_spike")


if __name__ == "__main__":
    unittest.main()
