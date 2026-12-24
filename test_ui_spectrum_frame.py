#!/usr/bin/env python3
"""The engine's metering frame carries a sine at its amplitude, on its bin, at the engine's rate (#539).

End-to-end: needs the engine (no UI window). One oscillator plays a sine at
880 Hz; the spectrum and the waveform are read from the engine's metering
frames, the rate from its engine_info.

Before #539 the spectrum assumed 44100 Hz (its bins 147 cents off at
48 kHz) and showed a sine 12 dB under its level (peak against waveform
0.21..0.25).

Run: WORLDSYNTH_WS_HOST=127.0.0.1 python3 -m unittest test_ui_spectrum_frame -v
"""
import json
import math
import struct
import time
import unittest

from audio_ears.core.engine_info import engine_info
from audio_ears.core.ws import start_drain, ws_connect, ws_recv_metering, ws_send_text


class SpectrumFrame(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.sock = ws_connect()
        start_drain(cls.sock)

    @classmethod
    def tearDownClass(cls):
        ws_send_text(cls.sock, json.dumps({"cmd": "reset"}))
        cls.sock.close()

    def test_a_sine_lies_on_its_bin_at_its_amplitude(self):
        rate = engine_info().get("sample_rate")
        self.assertIn(rate, (44100, 48000, 96000), "engine_info names its rate")
        ws_send_text(self.sock, json.dumps({"cmd": "reset"}))
        time.sleep(1.0)
        # Oscillator 1 a sine, the others silent.
        for pid, val in ((10, 0.0), (13, 0.8), (18, 0.0), (23, 0.0)):
            ws_send_text(self.sock, json.dumps({"cmd": "set_param", "id": pid, "val": val}))
        ws_send_text(self.sock, json.dumps({"cmd": "note_on", "id": 81, "val": 100}))
        time.sleep(0.8)
        ratios, bins, crests = [], [], []
        listening = ws_connect()
        try:
            for _ in range(30):
                frame = ws_recv_metering(listening, wait=0.05)
                if frame is None:
                    continue
                f = struct.unpack_from("<1028f", frame)
                fft, wave = f[4:516], f[516:1028]
                peak = max(abs(x) for x in wave)
                if peak < 1e-3:
                    continue
                rms = math.sqrt(sum(x * x for x in wave) / len(wave))
                k = max(range(512), key=lambda i: fft[i])
                ratios.append(fft[k] / peak)
                bins.append(k)
                crests.append(peak / rms)
                if len(ratios) >= 10:
                    break
        finally:
            listening.close()
            ws_send_text(self.sock, json.dumps({"cmd": "note_off", "id": 81}))
        self.assertGreaterEqual(len(ratios), 5, "fewer than five frames with sound")
        self.assertAlmostEqual(math.sqrt(2), sum(crests) / len(crests), delta=0.1, msg="not a sine")
        want = 880.0 * 1024 / rate
        self.assertTrue(all(abs(k - want) <= 1 for k in bins), f"peak bins {sorted(set(bins))}, 880 Hz is bin {want:.2f} at {rate} Hz")
        # Between two bins the Hann window loses up to 1.42 dB (0.849).
        self.assertTrue(all(0.84 <= r <= 1.02 for r in ratios), f"peak against waveform {min(ratios):.3f}..{max(ratios):.3f}")


if __name__ == "__main__":
    unittest.main()
