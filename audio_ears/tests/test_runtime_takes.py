"""Recordings at a rate or period of their own, with a UR22 take each (#538).

Playback and capture of the UR22 share a clock: while the session records,
the playback keeps its rate and period. O26 sent its period as parameter
900 and, once sent as a command, met a device that kept 128 frames; O27's
engine opened at 48 kHz for 44.1 and 96. These tests hold the pieces that
make both real: the check against what the engine runs at, the take found
in its own capture, arecord's setup read from its log, the comparison with
the take at 128 frames.
"""
import json

import numpy as np
import pytest

from audio_ears.core import capture, ur22
from audio_ears.suites import oscillators
from audio_ears.suites.osc_analyzers import OscBufSizeAnalyzer
from audio_ears.suites.osc_test_registry import RECORDINGS

# arecord -v on the appliance, the engine at 64 frames (2026-11-25): the
# capture takes the playback's period and buffer.
ARECORD_LOG_AT_64 = """Hardware PCM card 0 'Steinberg UR22' device 0 subdevice 0
Its setup is:
  stream       : CAPTURE
  access       : RW_INTERLEAVED
  format       : S24_3LE
  subformat    : STD
  channels     : 2
  rate         : 48000
  exact rate   : 48000 (48000/1)
  msbits       : 24
  buffer_size  : 128
  period_size  : 64
  period_time  : 1333
  tstamp_mode  : ENABLE
  avail_min    : 64
  stop_threshold   : 128
Recording raw data '/dev/null' : Signed 24 bit Little Endian in 3bytes, Rate 48000 Hz, Stereo
"""


def test_arecord_setup_is_read_from_its_log():
    assert ur22.parse_take_setup(ARECORD_LOG_AT_64) == {"rate": 48000, "period_size": 64, "buffer_size": 128}
    assert ur22.parse_take_setup("") == {}


def test_only_rate_and_period_recordings_are_runtime_takes():
    runtime = sorted(n for n, spec in RECORDINGS.items() if oscillators._needs_runtime_setting(spec))
    assert runtime == sorted([f"osc_bufsz_{n}" for n in (32, 64, 128, 256)]
                             + [f"osc_sr_{r}" for r in (44100, 48000, 96000)])


class _Adapter:
    def __init__(self):
        self.sent = []

    def ws_send(self, text):
        self.sent.append(json.loads(text))


def _engine_at(monkeypatch, period_frames, sample_rate=48000):
    info = {"cmd": "engine_info", "build": "ReleaseFast", "voices": 512,
            "period_frames": period_frames, "latency_us": 5333, "sample_rate": sample_rate}
    monkeypatch.setattr("audio_ears.core.engine_info.engine_info", lambda *a, **k: dict(info))
    monkeypatch.setattr(oscillators.time, "sleep", lambda _s: None)
    return info


def test_a_period_the_device_keeps_is_an_error(monkeypatch):
    # The engine answered "buffer_size_set" and stayed at 128.
    _engine_at(monkeypatch, 128)
    clock = iter(range(1000))
    monkeypatch.setattr(oscillators.time, "time", lambda: next(clock))
    adapter = _Adapter()
    with pytest.raises(RuntimeError, match="did not become 32 frames"):
        oscillators._set_engine_period(adapter, 32)
    assert adapter.sent == [{"cmd": "set_buffer_size", "val": 32}]


def test_a_period_the_engine_runs_at_is_taken(monkeypatch):
    _engine_at(monkeypatch, 32)
    assert oscillators._set_engine_period(_Adapter(), 32) == 32


def test_an_engine_that_names_no_period_is_an_error():
    # Before #538 engine_info sent the latency as `period_us`.
    with pytest.raises(RuntimeError, match="no period_frames"):
        oscillators._engine_runs_at({"cmd": "engine_info", "period_us": 2667, "sample_rate": 48000})
    with pytest.raises(RuntimeError, match="no period_frames"):
        oscillators._engine_runs_at(None)


def test_no_session_segment_is_noted_while_a_take_records(tmp_path, monkeypatch):
    monkeypatch.setattr(capture, "WAV_DIR", tmp_path)
    monkeypatch.setattr(capture, "_get_ur22_start_time", lambda: 1000.0)
    monkeypatch.setattr(capture, "ur22_take_active", True)
    capture._log_ur22_segment("osc_sr_44100", 1.5, started_at=1010.0)
    assert not (tmp_path / "osc_sr_44100.ur22").exists()
    monkeypatch.setattr(capture, "ur22_take_active", False)
    capture._log_ur22_segment("osc_bufsz_32", 1.5, started_at=1010.0)
    assert (tmp_path / "osc_bufsz_32.ur22").exists()


def _s24_stereo(left, right):
    frames = np.stack([left, right], axis=1).reshape(-1)
    values = np.round(np.clip(frames, -1.0, 1.0 - 2 ** -23) * (1 << 23)).astype(np.int32)
    values[values < 0] += 1 << 24
    out = np.empty((len(values), 3), dtype=np.uint8)
    out[:, 0] = values & 0xFF
    out[:, 1] = (values >> 8) & 0xFF
    out[:, 2] = (values >> 16) & 0xFF
    return out.tobytes()


def test_a_take_is_found_in_its_capture_and_keeps_its_rate(tmp_path, monkeypatch):
    rate = 44100
    monkeypatch.setattr(capture, "WAV_DIR", tmp_path)
    monkeypatch.setattr(capture, "_raw_mtime_for", lambda _name: None)
    capture._UR22_ALIGNMENTS.clear()
    # The engine capture: a decaying tone with an onset.
    n = rate // 2
    t = np.arange(n) / rate
    tone_l = (0.4 * np.exp(-3 * t) * np.sin(2 * np.pi * 261.63 * t)).astype(np.float32)
    tone_r = (0.3 * np.exp(-3 * t) * np.sin(2 * np.pi * 523.25 * t)).astype(np.float32)
    np.stack([tone_l, tone_r], axis=1).astype(np.float32).tofile(tmp_path / "osc_sr_44100.f32raw")
    # The take: 0.3 s before the capture, the loopback 3 dB lower, then a tail.
    lead = int(0.3 * rate) + 17
    gain = 10 ** (-3 / 20)
    left = np.concatenate([np.zeros(lead), gain * tone_l, np.zeros(rate // 4)])
    right = np.concatenate([np.zeros(lead), gain * tone_r, np.zeros(rate // 4)])
    (tmp_path / "osc_sr_44100.ur22take").write_bytes(_s24_stereo(left, right))
    (tmp_path / "osc_sr_44100.ur22").write_text(f"take,{rate},1000.000000")

    seg = capture.load_ur22_segment("osc_sr_44100", 48000)
    assert seg is not None
    seg_l, seg_r, seg_rate = seg
    assert seg_rate == rate
    assert len(seg_l) == n
    assert capture.get_ur22_alignment("osc_sr_44100").frame == lead
    assert np.max(np.abs(seg_l - gain * tone_l)) < 1e-5
    assert np.max(np.abs(seg_r - gain * tone_r)) < 1e-5


def _saw(f0, sr, seconds, third_db=0.0):
    t = np.arange(int(sr * seconds)) / sr
    out = np.zeros_like(t)
    k = 1
    while k * f0 < sr / 2:
        amp = 1.0 / k * (10 ** (third_db / 20) if k == 3 else 1.0)
        out += amp * np.sin(2 * np.pi * k * f0 * t)
        k += 1
    return (0.3 * out).astype(np.float32)


def test_the_sound_at_another_period_is_compared_with_the_take_at_128():
    sr, f0 = 48000, 261.63
    ref = _saw(f0, sr, 2.0)
    analyzer = OscBufSizeAnalyzer()
    same = analyzer.analyze(ref.copy(), sr, ref_signal=ref, expected_freq=f0, allow_periodic_spikes=True)
    assert same["harmonic_diff_db"] < 0.01
    assert abs(same["level_diff_db"]) < 0.01
    # The third harmonic 6 dB lower: the difference is found where it is.
    changed = analyzer.analyze(_saw(f0, sr, 2.0, third_db=-6.0), sr, ref_signal=ref,
                               expected_freq=f0, allow_periodic_spikes=True)
    assert 5.8 < changed["harmonic_diff_db"] < 6.2
    # The score holds the difference, not only the clicks.
    assert analyzer.score(same) == 9
    assert analyzer.score(changed) == 3
    assert analyzer.score({**same, "level_diff_db": 0.3}) == 5
    # The reference take itself is not compared.
    own = analyzer.analyze(ref.copy(), sr, expected_freq=f0, allow_periodic_spikes=True)
    assert own["harmonic_diff_db"] == 0.0 and "reference take" in own["detail"]
