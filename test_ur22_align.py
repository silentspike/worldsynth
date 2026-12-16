#!/usr/bin/env python3
"""UR22 segment alignment: appliance clock + content, see audio_ears/core/ur22_align.py."""
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import numpy as np

from audio_ears.core import ur22_align
from audio_ears.core import capture as ears_capture
from audio_ears.core import calibrate as ears_calibrate

SR = 48000


def _encode_s24_stereo(left: np.ndarray, right: np.ndarray) -> bytes:
    inter = np.empty(len(left) * 2, dtype=np.float64)
    inter[0::2], inter[1::2] = left, right
    values = np.clip(np.round(inter * (1 << 23)), -(1 << 23), (1 << 23) - 1).astype(np.int32)
    out = np.empty((len(values), 3), dtype=np.uint8)
    out[:, 0] = values & 0xFF
    out[:, 1] = (values >> 8) & 0xFF
    out[:, 2] = (values >> 16) & 0xFF
    return out.tobytes()


def _pluck(n: int, freq: float = 261.6) -> np.ndarray:
    """Decaying tone, like the Physical engine: content differs along the time axis."""
    t = np.arange(n) / SR
    return 0.4 * np.sin(2 * np.pi * freq * t) * np.exp(-t * 6.0)


def _session_with(capture: np.ndarray, at_frame: int, total_frames: int, gain: float = 0.58, seed: int = 1) -> np.ndarray:
    rng = np.random.default_rng(seed)
    session = rng.normal(0.0, 3e-5, total_frames)  # about -90 dBFS noise floor
    session[at_frame:at_frame + len(capture)] += gain * capture
    return session


class DecodeTests(unittest.TestCase):
    def test_s24_roundtrip(self) -> None:
        left = np.linspace(-0.9, 0.9, 1000)
        right = -left
        dec_l, dec_r = ur22_align.decode_s24_stereo(_encode_s24_stereo(left, right))
        np.testing.assert_allclose(dec_l, left, atol=2e-7)
        np.testing.assert_allclose(dec_r, right, atol=2e-7)


class LocateTests(unittest.TestCase):
    def test_decaying_capture_is_found_sample_exact(self) -> None:
        capture = _pluck(SR)
        region = _session_with(capture, at_frame=13_337, total_frames=SR * 3)
        index, corr, located, _polarity = ur22_align.locate(capture, region, expected_index=12_000)
        self.assertTrue(located)
        self.assertEqual(index, 13_337)
        self.assertGreater(corr, 0.99)

    def test_inverted_polarity_is_still_found(self) -> None:
        capture = _pluck(SR)
        region = _session_with(capture, at_frame=5_000, total_frames=SR * 2, gain=-0.58)
        index, _corr, located, polarity = ur22_align.locate(capture, region, expected_index=5_200)
        self.assertTrue(located)
        self.assertEqual(index, 5_000)
        self.assertEqual(polarity, -1)

    def test_steady_tone_takes_the_match_nearest_to_the_expected_position(self) -> None:
        period = SR // 480  # 100 frames
        t = np.arange(SR) / SR
        capture = 0.3 * np.sin(2 * np.pi * 480.0 * t)
        region = 0.17 * np.sin(2 * np.pi * 480.0 * np.arange(SR * 3) / SR)  # tone before, during and after
        index, corr, located, _polarity = ur22_align.locate(capture, region, expected_index=40_030)
        self.assertTrue(located)
        self.assertGreater(corr, 0.99)
        self.assertLessEqual(abs(index - 40_030), period // 2)

    def test_capture_inside_a_decaying_note_needs_the_gain(self) -> None:
        # The capture starts 0.3 s into the note (pre-roll). The session also
        # holds the earlier, louder part of the same self-similar signal.
        note = _pluck(2 * SR)
        pre_roll = int(0.3 * SR)
        capture = note[pre_roll:pre_roll + SR]
        gain = 0.58
        region = _session_with(note, at_frame=20_000, total_frames=SR * 4, gain=gain)
        true_index = 20_000 + pre_roll

        biased, _corr, _located, _polarity = ur22_align.locate(capture, region, expected_index=true_index + 300)
        self.assertLess(biased, true_index - 100, "matched filter alone drifts towards the louder part")

        index, corr, located, _polarity = ur22_align.locate(capture, region, expected_index=true_index + 300, gain=gain)
        self.assertTrue(located)
        self.assertEqual(index, true_index)
        self.assertGreater(corr, 0.99)

    def test_gain_keeps_steady_tones_at_the_nearest_match(self) -> None:
        period = SR // 480
        capture = 0.3 * np.sin(2 * np.pi * 480.0 * np.arange(SR) / SR)
        region = 0.58 * 0.3 * np.sin(2 * np.pi * 480.0 * np.arange(SR * 3) / SR)
        index, corr, located, _polarity = ur22_align.locate(capture, region, expected_index=40_030, gain=0.58)
        self.assertTrue(located)
        self.assertGreater(corr, 0.99)
        self.assertLessEqual(abs(index - 40_030), period // 2)

    def test_silent_capture_is_not_located(self) -> None:
        region = _session_with(_pluck(SR), at_frame=1_000, total_frames=SR * 2)
        index, corr, located, _polarity = ur22_align.locate(np.zeros(SR), region, expected_index=4_000)
        self.assertFalse(located)
        self.assertEqual((index, corr), (4_000, 0.0))

    def test_unrelated_content_is_not_located(self) -> None:
        rng = np.random.default_rng(7)
        region = rng.normal(0.0, 0.1, SR * 2)
        _index, corr, located, _polarity = ur22_align.locate(_pluck(SR), region, expected_index=10_000)
        self.assertFalse(located)
        self.assertLess(corr, ur22_align.MIN_LOCATE_CORR)


class AlignCaptureTests(unittest.TestCase):
    def _session_file(self, tmp: Path, session: np.ndarray) -> Path:
        path = tmp / "_ur22_session.raw"
        path.write_bytes(_encode_s24_stereo(session, session))
        return path

    def test_appliance_clock_gives_the_nominal_position_and_content_refines_it(self) -> None:
        capture = _pluck(SR)
        true_frame = 5 * SR + 1_234
        with tempfile.TemporaryDirectory() as tmpdir:
            session_file = self._session_file(Path(tmpdir), _session_with(capture, true_frame, SR * 8))
            session_start = 1_800_000_000.0
            # Raw file closed 20 ms "early" relative to the audio in the session:
            # arecord start-up and the analog round trip.
            raw_mtime = session_start + true_frame / SR + len(capture) / SR - 0.020
            alignment = ur22_align.align_capture(
                capture, session_file, SR,
                legacy_start_frame=0, session_start=session_start, raw_mtime=raw_mtime,
            )
        self.assertEqual(alignment.clock, "appliance")
        self.assertTrue(alignment.located)
        self.assertEqual(alignment.frame, true_frame)
        self.assertEqual(alignment.lag_frames(), int(0.020 * SR))

    def test_controller_clock_fallback_survives_seconds_of_ssh_delay(self) -> None:
        capture = _pluck(SR)
        true_frame = 4 * SR
        with tempfile.TemporaryDirectory() as tmpdir:
            session_file = self._session_file(Path(tmpdir), _session_with(capture, true_frame, SR * 9))
            alignment = ur22_align.align_capture(
                capture, session_file, SR,
                legacy_start_frame=true_frame + int(2.7 * SR),  # controller believes the session started earlier
                session_start=None, raw_mtime=None,
            )
        self.assertEqual(alignment.clock, "controller")
        self.assertTrue(alignment.located)
        self.assertEqual(alignment.frame, true_frame)

    def test_without_engine_capture_the_nominal_position_is_used(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            session_file = self._session_file(Path(tmpdir), np.zeros(SR))
            alignment = ur22_align.align_capture(
                None, session_file, SR, legacy_start_frame=1_000, session_start=None, raw_mtime=None,
            )
        self.assertFalse(alignment.located)
        self.assertEqual(alignment.frame, 1_000)


def _clock_text(events, duration_s=20.0, start=1800000000.0, step=0.02, sr=SR, late=(), ppm=0.0):
    """Arrival log of a stream that loses `ms` at `at` seconds for every `(at, ms)` in `events`.

    `late` lists times at which one log entry is written 8 ms late.
    """
    lines = []
    t = 0.0
    while t <= duration_s + 1e-9:
        lost = sum(ms for at, ms in events if at <= t) / 1000.0
        frames = int(round((t - lost) * sr * (1.0 + ppm * 1e-6)))
        stamp = start + t + (0.008 if any(abs(t - x) < step / 2 for x in late) else 0.0)
        lines.append(f"{stamp:.6f} {frames * 6}")
        t += step
    return "\n".join(lines) + "\n"


class SessionClockTests(unittest.TestCase):
    """The UR22 stream loses samples when the USB/IP link stalls; positions have to stay right."""

    def test_position_follows_the_stream_after_a_loss(self) -> None:
        start = 1800000000.0
        clock = ur22_align.SessionClock.from_text(_clock_text([(5.0, 350.0), (12.0, 30.0)]), SR)
        self.assertAlmostEqual(clock.frame_at(start + 2.0), 2.0 * SR, delta=2)
        self.assertAlmostEqual(clock.frame_at(start + 8.0), (8.0 - 0.350) * SR, delta=2)
        self.assertAlmostEqual(clock.frame_at(start + 15.0), (15.0 - 0.380) * SR, delta=2)
        self.assertAlmostEqual(clock.total_lost_ms(), 380.0, delta=0.1)
        self.assertAlmostEqual(clock.lost_ms_between(start + 4.0, start + 6.0), 350.0, delta=0.1)
        self.assertAlmostEqual(clock.lost_ms_between(start + 6.0, start + 11.0), 0.0, delta=0.1)
        events = clock.loss_events()
        self.assertEqual(len(events), 2)
        self.assertAlmostEqual(events[0][1], 350.0, delta=0.5)
        self.assertAlmostEqual(events[1][0], 12.0, delta=0.25)

    def test_a_late_log_entry_is_not_a_loss(self) -> None:
        start = 1800000000.0
        clock = ur22_align.SessionClock.from_text(_clock_text([], late=(3.0, 7.5)), SR)
        self.assertAlmostEqual(clock.total_lost_ms(), 0.0, delta=0.01)
        self.assertEqual(clock.loss_events(), [])
        self.assertAlmostEqual(clock.frame_at(start + 3.0), 3.0 * SR, delta=2)
        self.assertAlmostEqual(clock.frame_at(start + 7.6), 7.6 * SR, delta=2)

    def test_a_slow_interface_clock_is_drift_not_loss(self) -> None:
        # Measured on the UR22: -9.7 ppm, 3.5 ms behind the wall clock after six minutes.
        clock = ur22_align.SessionClock.from_text(_clock_text([], duration_s=360.0, ppm=-10.0), SR)
        self.assertAlmostEqual(clock.rate_offset_ppm(), -10.0, delta=0.5)
        self.assertAlmostEqual(clock.total_lost_ms(), 3.6, delta=0.1)
        self.assertEqual(clock.step_loss_ms(), 0.0)
        self.assertEqual(clock.loss_events(), [])

    def test_a_loss_is_still_found_on_a_drifting_clock(self) -> None:
        clock = ur22_align.SessionClock.from_text(_clock_text([(100.0, 40.0)], duration_s=360.0, ppm=-10.0), SR)
        self.assertAlmostEqual(clock.step_loss_ms(), 40.0, delta=0.5)
        self.assertAlmostEqual(clock.rate_offset_ppm(), -10.0, delta=0.5)
        self.assertEqual(len(clock.loss_events()), 1)

    def test_a_late_last_entry_is_not_a_loss(self) -> None:
        # The entry written when the capture stops has no successor.
        clock = ur22_align.SessionClock.from_text(_clock_text([], late=(20.0,)), SR)
        self.assertEqual(clock.loss_events(), [])
        self.assertAlmostEqual(clock.total_lost_ms(), 0.0, delta=0.01)

    def test_unusable_log_gives_no_clock(self) -> None:
        self.assertIsNone(ur22_align.SessionClock.from_text("", SR))
        self.assertIsNone(ur22_align.SessionClock.from_text("garbage\n1800000000.0 600\n", SR))

    def test_capture_after_a_loss_is_found_with_the_clock_and_missed_without(self) -> None:
        capture = _pluck(SR)
        start = 1800000000.0
        lost_s = 0.683
        recording_start_s = 9.0
        # The stream lost 683 ms at 5 s, so the capture sits 683 ms earlier in the file.
        true_frame = int(round((recording_start_s - lost_s) * SR)) + int(0.030 * SR)
        raw_mtime = start + recording_start_s + len(capture) / SR
        with tempfile.TemporaryDirectory() as tmpdir:
            session_file = Path(tmpdir) / "_ur22_session.raw"
            session = _session_with(capture, true_frame, SR * 14, gain=0.6, seed=9)
            session_file.write_bytes(_encode_s24_stereo(session, session))
            clock = ur22_align.SessionClock.from_text(_clock_text([(5.0, lost_s * 1000.0)], duration_s=14.0), SR)

            with_clock = ur22_align.align_capture(
                capture, session_file, SR, legacy_start_frame=0,
                session_start=start, raw_mtime=raw_mtime, session_clock=clock)
            without_clock = ur22_align.align_capture(
                capture, session_file, SR, legacy_start_frame=0,
                session_start=start, raw_mtime=raw_mtime)

        self.assertTrue(with_clock.located)
        self.assertEqual(with_clock.frame, true_frame)
        self.assertAlmostEqual(with_clock.lag_frames() / SR * 1000.0, 30.0, delta=0.5)
        self.assertAlmostEqual(with_clock.stream_lost_ms, 0.0, delta=0.1)
        self.assertNotEqual(without_clock.frame, true_frame)

    def test_loss_during_a_capture_is_reported(self) -> None:
        capture = _pluck(SR)
        start = 1800000000.0
        raw_mtime = start + 6.0 + len(capture) / SR
        with tempfile.TemporaryDirectory() as tmpdir:
            session_file = Path(tmpdir) / "_ur22_session.raw"
            session = _session_with(capture, 6 * SR, SR * 10, gain=0.6, seed=10)
            session_file.write_bytes(_encode_s24_stereo(session, session))
            clock = ur22_align.SessionClock.from_text(_clock_text([(6.4, 31.0)], duration_s=10.0), SR)
            alignment = ur22_align.align_capture(
                capture, session_file, SR, legacy_start_frame=0,
                session_start=start, raw_mtime=raw_mtime, session_clock=clock)
        self.assertAlmostEqual(alignment.stream_lost_ms, 31.0, delta=0.5)


class StereoTests(unittest.TestCase):
    """The loopback is stereo: engine left -> UR22 input 1, right -> input 2."""

    def test_hard_panned_capture_is_matched_on_its_own_channel(self) -> None:
        capture = _pluck(SR)
        silence = np.zeros(SR)
        true_frame = 2 * SR + 321
        with tempfile.TemporaryDirectory() as tmpdir:
            session_file = Path(tmpdir) / "_ur22_session.raw"
            # Right channel carries the signal, left only noise.
            left = _session_with(silence, true_frame, SR * 5, seed=3)
            right = _session_with(capture, true_frame, SR * 5, gain=0.69, seed=4)
            session_file.write_bytes(_encode_s24_stereo(left, right))
            alignment = ur22_align.align_capture(
                (silence, capture), session_file, SR,
                legacy_start_frame=true_frame + 500, session_start=None, raw_mtime=None,
                gain=(0.48, 0.69),
            )
        self.assertTrue(alignment.located)
        self.assertEqual(alignment.channel, 1)
        self.assertEqual(alignment.frame, true_frame)

    def test_channel_level_diffs_use_the_offset_of_each_channel(self) -> None:
        tone = 0.2 * np.sin(2 * np.pi * 440.0 * np.arange(SR) / SR)
        offsets = (-6.3, -3.2)
        ur22 = (tone * 10 ** (offsets[0] / 20.0), tone * 10 ** ((offsets[1] + 0.5) / 20.0))
        diffs = dict(ur22_align.channel_level_diffs((tone, tone), ur22, offsets))
        self.assertAlmostEqual(diffs[0], 0.0, delta=1e-6)
        self.assertAlmostEqual(diffs[1], 0.5, delta=1e-6)

    def test_silent_engine_channel_is_not_judged(self) -> None:
        tone = 0.2 * np.sin(2 * np.pi * 440.0 * np.arange(SR) / SR)
        noise = np.random.default_rng(5).normal(0.0, 3e-5, SR)
        diffs = ur22_align.channel_level_diffs((tone, np.zeros(SR)), (tone * 0.5, noise), (-6.02, -3.0))
        self.assertEqual([channel for channel, _ in diffs], [0])

    def test_calibration_offsets_fall_back_to_the_mono_offset(self) -> None:
        for module in (ears_capture,):
            with self.subTest(module=module.__name__):
                self.assertIsNone(module.calibration_offsets_db(None))
                self.assertIsNone(module.calibration_offsets_db({"ur22_ref_db": -200.0, "gain_offset_db": 0.0}))
                self.assertEqual(
                    module.calibration_offsets_db({"ur22_ref_db": -16.0, "gain_offset_db": -4.6}), (-4.6, -4.6))
                self.assertEqual(
                    module.calibration_offsets_db({
                        "ur22_ref_db": -16.0, "gain_offset_db": -4.6,
                        "gain_offset_l_db": -6.3, "gain_offset_r_db": -3.2,
                    }),
                    (-6.3, -3.2),
                )


class ScoreTests(unittest.TestCase):
    """score_ur22_recording() of both packages: level per channel and signal identity."""

    def _score(self, module_name: str, *, right_gain_error_db: float = 0.0, unrelated: bool = False):
        import importlib
        capture_module = importlib.import_module(f"{module_name}.core.capture")
        scoring = importlib.import_module(f"{module_name}.core.path_scoring")
        t = np.arange(2 * SR) / SR
        engine = 0.2 * np.sin(2 * np.pi * 330.0 * t) * (1.0 + 0.3 * np.sin(2 * np.pi * 1.5 * t))
        offsets = (-6.3, -3.2)
        gains = [10 ** (offsets[0] / 20.0), 10 ** ((offsets[1] + right_gain_error_db) / 20.0)]
        true_frame = 3 * SR
        with tempfile.TemporaryDirectory() as tmpdir:
            wav = Path(tmpdir)
            if unrelated:
                played = 0.2 * np.random.default_rng(11).normal(0.0, 1.0, len(engine))
            else:
                played = engine
            left = _session_with(played, true_frame, SR * 8, gain=gains[0], seed=1)
            right = _session_with(played, true_frame, SR * 8, gain=gains[1], seed=2)
            (wav / "_ur22_session.raw").write_bytes(_encode_s24_stereo(left, right))
            (wav / "_ur22_session.raw.start").write_text("1800000000.0\n")
            np.repeat(engine.astype(np.float32), 2).tofile(str(wav / "t.f32raw"))
            (wav / "t.run_id").write_text("run_y_0001")
            (wav / "t.ur22").write_text(f"{true_frame * 6},{(true_frame + 3 * SR) * 6}")
            raw_mtime = 1800000000.0 + (true_frame + len(engine)) / SR - 0.012
            calibration = {
                "ur22_ref_db": -16.0, "gain_offset_db": -4.6,
                "gain_offset_l_db": offsets[0], "gain_offset_r_db": offsets[1],
                "latency_samples": int(0.012 * SR),
            }
            with mock.patch.object(capture_module, "WAV_DIR", wav), \
                    mock.patch.object(scoring, "WAV_DIR", wav), \
                    mock.patch.object(capture_module, "_is_local_appliance", return_value=False), \
                    mock.patch.object(capture_module, "NFS_DIR", wav / "nfs"), \
                    mock.patch.object(capture_module, "_RAW_MTIMES", {}), \
                    mock.patch.object(capture_module.ur22_align, "fetch_raw_mtimes", return_value={"run_y_0001": raw_mtime}):
                return scoring.score_ur22_recording("t", calibration, SR)

    def _score_silence(self, module_name: str, loopback_rms: float):
        import importlib
        capture_module = importlib.import_module(f"{module_name}.core.capture")
        scoring = importlib.import_module(f"{module_name}.core.path_scoring")
        with tempfile.TemporaryDirectory() as tmpdir:
            wav = Path(tmpdir)
            rng = np.random.default_rng(21)
            left = rng.normal(0.0, loopback_rms, SR * 6)
            right = rng.normal(0.0, loopback_rms, SR * 6)
            (wav / "_ur22_session.raw").write_bytes(_encode_s24_stereo(left, right))
            (wav / "_ur22_session.raw.start").write_text("1800000000.0\n")
            np.zeros(2 * SR * 2, dtype=np.float32).tofile(str(wav / "s.f32raw"))
            (wav / "s.run_id").write_text("run_s_0001")
            (wav / "s.ur22").write_text(f"{2 * SR * 6},{4 * SR * 6}")
            calibration = {"ur22_ref_db": -16.0, "gain_offset_db": -4.6, "ur22_noise_floor_db": -89.0,
                           "ur22_noise_floor_l_db": -86.0, "ur22_noise_floor_r_db": -86.0}
            with mock.patch.object(capture_module, "WAV_DIR", wav), \
                    mock.patch.object(scoring, "WAV_DIR", wav), \
                    mock.patch.object(capture_module, "_is_local_appliance", return_value=False), \
                    mock.patch.object(capture_module, "NFS_DIR", wav / "nfs"), \
                    mock.patch.object(capture_module, "_RAW_MTIMES", {}), \
                    mock.patch.object(capture_module.ur22_align, "fetch_raw_mtimes",
                                      return_value={"run_s_0001": 1800000000.0 + 4.0}):
                return scoring.score_ur22_recording("s", calibration, SR)

    def test_silent_engine_capture_needs_a_silent_loopback(self) -> None:
        for name in ("audio_ears",):
            with self.subTest(package=name):
                quiet = self._score_silence(name, 10 ** (-86.0 / 20.0))
                self.assertEqual(quiet["score"], 10.0, quiet["detail"])
                # -50 dBFS of something on the output while the engine is silent.
                loud = self._score_silence(name, 10 ** (-50.0 / 20.0))
                self.assertEqual(loud["score"], 0.0, loud["detail"])
                self.assertIn("while the engine is silent", loud["detail"])

    def test_matching_stereo_loopback_scores_ten(self) -> None:
        for name in ("audio_ears",):
            with self.subTest(package=name):
                result = self._score(name)
                self.assertEqual(result["score"], 10.0, result["detail"])
                self.assertLess(abs(result["level_diff_db"]), 0.1)
                self.assertGreater(result["align_corr"], 0.99)

    def test_level_error_on_one_channel_is_caught(self) -> None:
        for name in ("audio_ears",):
            with self.subTest(package=name):
                result = self._score(name, right_gain_error_db=-3.0)
                self.assertLessEqual(result["score"], 5.0)
                self.assertEqual(result["level_diff_channel"], "R")
                self.assertAlmostEqual(result["level_diff_db"], -3.0, delta=0.2)
                self.assertIn("level off", result["detail"])

    def test_a_different_signal_at_the_right_level_is_caught(self) -> None:
        for name in ("audio_ears",):
            with self.subTest(package=name):
                result = self._score(name, unrelated=True)
                self.assertLessEqual(result["score"], 5.0, result["detail"])


class LoadSegmentTests(unittest.TestCase):
    """load_ur22_segment() of both packages returns the aligned window."""

    def test_segment_matches_engine_capture_in_both_packages(self) -> None:
        capture = _pluck(SR)
        true_frame = 3 * SR + 777
        gain = 0.58
        for module in (ears_capture,):
            with self.subTest(module=module.__name__), tempfile.TemporaryDirectory() as tmpdir:
                wav = Path(tmpdir)
                session = _session_with(capture, true_frame, SR * 7, gain=gain)
                session_file = wav / "_ur22_session.raw"
                session_file.write_bytes(_encode_s24_stereo(session, session))
                session_start = 1_800_000_000.0
                (wav / "_ur22_session.raw.start").write_text(f"{session_start:.9f}\n")
                stereo = np.repeat(capture.astype(np.float32), 2)
                stereo.tofile(str(wav / "ae_test.f32raw"))
                (wav / "ae_test.run_id").write_text("run_x_0001")
                # Controller-side offsets are 2 s off on purpose; they must not matter.
                (wav / "ae_test.ur22").write_text(f"{(true_frame + 2 * SR) * 6},{(true_frame + 4 * SR) * 6}")
                raw_mtime = session_start + (true_frame + len(capture)) / SR - 0.015

                with mock.patch.object(module, "WAV_DIR", wav), \
                        mock.patch.object(module, "_is_local_appliance", return_value=False), \
                        mock.patch.object(module, "NFS_DIR", wav / "nfs"), \
                        mock.patch.object(module, "_RAW_MTIMES", {}), \
                        mock.patch.object(module.ur22_align, "fetch_raw_mtimes", return_value={"run_x_0001": raw_mtime}):
                    segment = module.load_ur22_segment("ae_test", SR)
                    alignment = module.get_ur22_alignment("ae_test")

                self.assertIsNotNone(segment)
                left, _right, _ = segment
                self.assertEqual(len(left), len(capture))
                self.assertEqual(alignment.frame, true_frame)
                self.assertEqual(alignment.clock, "appliance")
                level_db = 20 * np.log10(np.sqrt(np.mean(left ** 2)) / np.sqrt(np.mean(capture ** 2)))
                self.assertAlmostEqual(level_db, 20 * np.log10(gain), delta=0.05)

    def test_the_float32_loader_reads_engine_captures(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            raw = Path(tmpdir) / "engine.raw"
            samples = (0.25 * np.sin(np.arange(9600) / 7.0)).astype(np.float32)
            samples.tofile(str(raw))
            loaded = ears_capture._load_engine_f32_stereo_raw(raw)
        np.testing.assert_allclose(loaded, samples, atol=1e-7)


class BurstLatencyTests(unittest.TestCase):
    def test_latency_comes_from_the_located_burst(self) -> None:
        for module in (ears_calibrate,):
            with self.subTest(module=module.__name__):
                cal: dict = {}
                found = ur22_align.Alignment(frame=10_480, nominal_frame=10_000, corr=0.97, located=True, clock="appliance")
                with mock.patch.object(module, "get_ur22_alignment", return_value=found):
                    self.assertTrue(module._apply_burst_alignment(cal, SR))
                self.assertEqual(cal["latency_samples"], 480)
                self.assertEqual(cal["latency_ms"], 10.0)
                self.assertEqual(cal["alignment_clock"], "appliance")
                self.assertEqual(cal["ur22_polarity"], 1)

    def test_unlocated_burst_yields_no_latency(self) -> None:
        for module in (ears_calibrate,):
            with self.subTest(module=module.__name__):
                cal: dict = {}
                missed = ur22_align.Alignment(frame=10_000, nominal_frame=10_000, corr=0.05, located=False, clock="controller")
                with mock.patch.object(module, "get_ur22_alignment", return_value=missed):
                    self.assertTrue(module._apply_burst_alignment(cal, SR))
                self.assertIsNone(cal["latency_ms"])
                self.assertIsNone(cal["latency_samples"])



class BetweenSamples(unittest.TestCase):
    """A bright signal that the loopback delays by a fraction of a sample."""

    @staticmethod
    def _delayed(signal: np.ndarray, samples: float) -> np.ndarray:
        spectrum = np.fft.rfft(signal)
        turns = np.fft.rfftfreq(len(signal))
        return np.fft.irfft(spectrum * np.exp(-2j * np.pi * turns * samples), len(signal))

    def test_white_noise_half_a_sample_off_is_still_the_capture(self):
        rng = np.random.default_rng(7)
        noise = rng.standard_normal(SR * 2)
        region = 0.6 * self._delayed(noise, 400.5)
        engine = noise[2000:2000 + SR]
        index, corr, located, polarity = ur22_align.locate(engine, region, 2400)
        self.assertTrue(located)
        self.assertIn(index, (2400, 2401))
        self.assertGreater(corr, 0.99)

    def test_a_different_noise_is_not_the_capture(self):
        rng = np.random.default_rng(8)
        engine = rng.standard_normal(SR)
        region = rng.standard_normal(SR * 2)
        _, corr, located, _ = ur22_align.locate(engine, region, 2400)
        self.assertFalse(located)
        self.assertLess(corr, 0.1)

    def test_whole_sample_positions_keep_their_correlation(self):
        rng = np.random.default_rng(9)
        noise = rng.standard_normal(SR * 2)
        region = -0.5 * np.roll(noise, 300)
        engine = noise[1000:1000 + SR]
        index, corr, located, polarity = ur22_align.locate(engine, region, 1300)
        self.assertTrue(located)
        self.assertEqual((index, polarity), (1300, -1))
        self.assertGreater(corr, 0.999)

if __name__ == "__main__":
    unittest.main()
