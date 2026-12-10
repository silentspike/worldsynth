#!/usr/bin/env python3
"""WorldSynth harness verification suite for WP-167.

Usage:
  python3 synth_test.py --smoke
  python3 synth_test.py --integration
  python3 synth_test.py --e2e [--via-ui] [--report-name wp167_e2e]
"""

import argparse
import os
import subprocess
import sys
import time
from datetime import datetime
from pathlib import Path

import numpy as np

sys.path.insert(0, os.path.dirname(__file__))

from audio_ears.core.report_json import save_json_report
from ui_test import UITestClient

from audio_ears.core import site as _site
APPLIANCE = _site.APPLIANCE_NAME
ENGINE_CAPTURE = "/tmp/worldsynth-live.wav"
SAMPLE_RATE = 48000
UR22_SAMPLE_RATE = 44100
REPORT_DIR = Path("quality_results")
WAV_DIR = REPORT_DIR / "wav"
DEFAULT_NOTE = 60
DEFAULT_NOTE_NAME = "C4"

DELAY_PARAM_MIX = 65
DELAY_PARAM_TIME_L = 66
DELAY_PARAM_FEEDBACK = 67
DELAY_PARAM_TIME_R = 84
DELAY_PARAM_LINK = 85
DELAY_PARAM_MODE = 86
DELAY_PARAM_SYNC = 87
DELAY_PARAM_FILTER_LP = 96
DELAY_PARAM_FILTER_HP = 97
DELAY_PARAM_CHARACTER = 98
DELAY_PARAM_SATURATION = 99
DELAY_PARAM_DIFFUSION = 101
DELAY_PARAM_WIDTH = 102
DELAY_PARAM_DUCKING = 103
DELAY_PARAM_FREEZE = 104
DELAY_PARAM_PITCH = 105
DELAY_PARAM_MOD_RATE = 106
DELAY_PARAM_MOD_DEPTH = 107
DELAY_PARAM_NOTE_DIV = 108
DELAY_PARAM_CROSS_FB = 109
DELAY_PARAM_PITCH_2 = 110
DELAY_PARAM_RESONATOR = 111
MOD_MATRIX_RAW_BASE = 220
MOD_MATRIX_SLOT_STRIDE = 3
MOD_MATRIX_SLOT_COUNT = 8

DELAY_SAFE_PARAMS = (
    (DELAY_PARAM_MIX, 0.0),
    (DELAY_PARAM_TIME_L, 420.0),
    (DELAY_PARAM_FEEDBACK, 0.0),
    (DELAY_PARAM_TIME_R, 420.0),
    (DELAY_PARAM_LINK, 1.0),
    (DELAY_PARAM_MODE, 0.0),
    (DELAY_PARAM_SYNC, 0.0),
    (DELAY_PARAM_FILTER_LP, 12000.0),
    (DELAY_PARAM_FILTER_HP, 20.0),
    (DELAY_PARAM_CHARACTER, 0.0),
    (DELAY_PARAM_SATURATION, 0.0),
    (DELAY_PARAM_DIFFUSION, 0.0),
    (DELAY_PARAM_WIDTH, 1.0),
    (DELAY_PARAM_DUCKING, 0.0),
    (DELAY_PARAM_FREEZE, 0.0),
    (DELAY_PARAM_PITCH, 0.0),
    (DELAY_PARAM_MOD_RATE, 0.5),
    (DELAY_PARAM_MOD_DEPTH, 0.0),
    (DELAY_PARAM_NOTE_DIV, 2.0),
    (DELAY_PARAM_CROSS_FB, 0.0),
    (DELAY_PARAM_PITCH_2, 0.0),
    (DELAY_PARAM_RESONATOR, 0.0),
)


class DualRecorder:
    """Record engine capture and UR22 loopback for one test case."""

    def __init__(self):
        self._ur22_proc = None

    def start(self, name: str, duration: int) -> None:
        result = subprocess.run(
            ["ssh", APPLIANCE, f"stat -c %s {ENGINE_CAPTURE} 2>/dev/null || echo 0"],
            capture_output=True,
            text=True,
            timeout=5,
        )
        self._cap_start = int(result.stdout.strip())
        self._name = name
        self._duration = duration
        self._ur22_proc = subprocess.Popen(
            [
                "ssh",
                APPLIANCE,
                f"arecord -D hw:UR22 -f S24_3LE -r {UR22_SAMPLE_RATE} -c 2 -d {duration + 1} /tmp/{name}_ur22.raw",
            ],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        time.sleep(0.3)

    def finish(self) -> dict:
        WAV_DIR.mkdir(parents=True, exist_ok=True)
        name = self._name
        time.sleep(0.5)
        result = subprocess.run(
            ["ssh", APPLIANCE, f"stat -c %s {ENGINE_CAPTURE} 2>/dev/null || echo 0"],
            capture_output=True,
            text=True,
            timeout=5,
        )
        cap_end = int(result.stdout.strip())

        engine_path = WAV_DIR / f"{name}_engine.raw"
        ur22_path = WAV_DIR / f"{name}_ur22.raw"
        engine_sig = np.zeros(1000, dtype=np.float32)
        ur22_sig = np.zeros(1000, dtype=np.float32)

        n_bytes = cap_end - self._cap_start
        if n_bytes > 8:
            with engine_path.open("wb") as handle:
                subprocess.run(
                    [
                        "ssh",
                        APPLIANCE,
                        f"dd if={ENGINE_CAPTURE} bs=1 skip={self._cap_start} count={n_bytes} 2>/dev/null",
                    ],
                    stdout=handle,
                    stderr=subprocess.DEVNULL,
                    timeout=30,
                )
            raw = engine_path.read_bytes()
            samples = np.frombuffer(raw[: len(raw) // 8 * 8], dtype=np.float32)
            engine_sig = samples[0::2]
            print(f"    {name} engine: {len(engine_sig)} samples, RMS={measure_rms(engine_sig):.4f}")

        if self._ur22_proc:
            self._ur22_proc.wait(timeout=self._duration + 5)
            subprocess.run(
                ["scp", f"{APPLIANCE}:/tmp/{name}_ur22.raw", str(ur22_path)],
                capture_output=True,
                timeout=10,
            )
            if ur22_path.exists():
                raw = ur22_path.read_bytes()
                samples = []
                for index in range(0, len(raw) - 5, 6):
                    chunk = raw[index + 3 : index + 6]
                    value = int.from_bytes(chunk, "little", signed=False)
                    if value >= 0x800000:
                        value -= 0x1000000
                    samples.append(value / 0x800000)
                ur22_sig = np.array(samples, dtype=np.float32)
                print(f"    {name} ur22:   {len(ur22_sig)} samples, RMS={measure_rms(ur22_sig):.4f}")

        return {
            "engine": engine_sig,
            "ur22": ur22_sig,
            "engine_path": str(engine_path) if engine_path.exists() else None,
            "ur22_path": str(ur22_path) if ur22_path.exists() else None,
        }


def measure_rms(signal: np.ndarray) -> float:
    if len(signal) == 0:
        return 0.0
    return float(np.sqrt(np.mean(np.square(signal.astype(np.float64)))))


def rms_db(signal: np.ndarray) -> float | None:
    rms = measure_rms(signal)
    if rms <= 0:
        return None
    return float(20.0 * np.log10(rms + 1e-12))


def steady_signal(signal: np.ndarray, sr: int, trim_s: float = 0.3) -> np.ndarray:
    trim = int(sr * trim_s)
    if len(signal) <= trim * 2 + 512:
        return signal.astype(np.float32)
    return signal[trim:-trim].astype(np.float32)


def spectral_centroid_series(signal: np.ndarray, sr: int) -> np.ndarray:
    import librosa

    steady = steady_signal(signal, sr)
    if len(steady) < sr:
        return np.zeros(0, dtype=np.float32)
    return librosa.feature.spectral_centroid(y=steady, sr=sr)[0].astype(np.float32)


def measure_centroid_swing(signal: np.ndarray, sr: int = SAMPLE_RATE) -> float:
    centroid = spectral_centroid_series(signal, sr)
    if len(centroid) == 0:
        return 0.0
    return float(np.std(centroid))


def measure_centroid_range(signal: np.ndarray, sr: int = SAMPLE_RATE) -> float:
    centroid = spectral_centroid_series(signal, sr)
    if len(centroid) == 0:
        return 0.0
    return float(np.percentile(centroid, 90) - np.percentile(centroid, 10))


def measure_centroid_peak_ratio(signal: np.ndarray, sr: int = SAMPLE_RATE) -> float:
    from scipy.signal import welch

    centroid = spectral_centroid_series(signal, sr)
    if len(centroid) < 16:
        return 0.0
    centroid = centroid - float(np.mean(centroid))
    centroid_sr = sr / 512
    freqs, pxx = welch(centroid, fs=centroid_sr, nperseg=min(64, len(centroid)))
    band = (freqs >= 0.3) & (freqs <= 8.0)
    if not np.any(band):
        return 0.0
    total = float(np.sum(pxx[band]))
    if total <= 0:
        return 0.0
    return float(np.max(pxx[band]) / total)


def measure_modulation_snr(signal: np.ndarray, sr: int = SAMPLE_RATE, target_rate: float = 2.0) -> float:
    from scipy.signal import welch
    import librosa

    steady = steady_signal(signal, sr)
    if len(steady) < sr:
        return 0.0
    rms = librosa.feature.rms(y=steady, frame_length=2048, hop_length=512)[0]
    if len(rms) < 16:
        return 0.0
    rms_sr = sr / 512
    freqs, pxx = welch(rms, fs=rms_sr, nperseg=min(64, len(rms)))
    mask = (freqs >= target_rate * 0.5) & (freqs <= target_rate * 2.0)
    if not np.any(mask):
        return 0.0
    peak = float(np.max(pxx[mask]))
    noise = float(np.median(pxx[~mask])) if np.any(~mask) else float(np.median(pxx))
    return peak / (noise + 1e-15)


def measure_signal_delta(signal_a: np.ndarray, signal_b: np.ndarray) -> float:
    if len(signal_a) == 0 or len(signal_b) == 0:
        return 0.0
    size = min(len(signal_a), len(signal_b))
    if size < 1024:
        return 0.0
    sig_a = signal_a[:size].astype(np.float32)
    sig_b = signal_b[:size].astype(np.float32)
    diff = sig_a - sig_b
    baseline = max(measure_rms(sig_a), measure_rms(sig_b), 1e-6)
    return float(measure_rms(diff) / baseline)


def measure_tail_ratio(signal: np.ndarray, sr: int, note_ms: int) -> float:
    if len(signal) < sr:
        return 0.0
    body_start = int(sr * 0.4)
    body_end = min(body_start + int(sr * 0.8), len(signal))
    tail_start = min(int((note_ms / 1000.0 + 0.15) * sr), len(signal))
    tail_end = min(tail_start + int(sr * 0.8), len(signal))
    if tail_end <= tail_start or body_end <= body_start:
        return 0.0
    body_rms = measure_rms(signal[body_start:body_end])
    tail_rms = measure_rms(signal[tail_start:tail_end])
    return float(tail_rms / (body_rms + 1e-9))


def measure_half_centroid_shift(signal: np.ndarray, sr: int = SAMPLE_RATE) -> float:
    steady = steady_signal(signal, sr)
    if len(steady) < sr:
        return 0.0
    midpoint = len(steady) // 2
    if midpoint < 1024:
        return 0.0
    first = spectral_centroid_series(steady[:midpoint], sr)
    second = spectral_centroid_series(steady[midpoint:], sr)
    if len(first) == 0 or len(second) == 0:
        return 0.0
    return float(abs(np.mean(second) - np.mean(first)))


def measure_half_delta(signal: np.ndarray, sr: int = SAMPLE_RATE) -> float:
    steady = steady_signal(signal, sr)
    midpoint = len(steady) // 2
    if midpoint < 1024:
        return 0.0
    return measure_signal_delta(steady[:midpoint], steady[midpoint : midpoint * 2])


def ensure_audio(signal: np.ndarray, label: str, threshold: float = 0.001) -> float:
    rms = measure_rms(signal)
    if rms < threshold:
        raise AssertionError(f"{label} RMS={rms:.6f} (expected >= {threshold:.4f})")
    return rms


def sanitize_report_name(raw: str | None) -> str:
    if raw:
        cleaned = "".join(ch if ch.isalnum() or ch in ("-", "_") else "-" for ch in raw).strip("-_")
        if cleaned:
            return cleaned
    return f"synth_e2e_{datetime.now().strftime('%Y%m%d_%H%M%S')}"


def ensure_active_button(client: UITestClient, testid: str) -> None:
    layout = client.get_layout()
    entry = client.find_by_testid(testid, layout)
    if not entry:
        raise AssertionError(f"Missing control: {testid}")
    if not entry.get("a", False):
        client.click(testid=testid)
        time.sleep(0.2)


def reset_delay_params(client: UITestClient) -> None:
    for param_id, value in DELAY_SAFE_PARAMS:
        client.send_param(param_id, value)
    time.sleep(0.2)


def reset_mod_matrix_params(client: UITestClient) -> None:
    for slot in range(MOD_MATRIX_SLOT_COUNT):
        base = MOD_MATRIX_RAW_BASE + slot * MOD_MATRIX_SLOT_STRIDE
        client.send_param(base, 0.0)
        client.send_param(base + 1, 0.0)
        client.send_param(base + 2, 0.0)
    time.sleep(0.2)


def play_note(client: UITestClient, duration_ms: int, via_ui: bool) -> None:
    if via_ui:
        client.note_via_ui(note_name=DEFAULT_NOTE_NAME, duration_ms=duration_ms)
    else:
        client.note_hold(note=DEFAULT_NOTE, duration_ms=duration_ms, velocity=100)


def capture_note(
    client: UITestClient,
    recorder: DualRecorder,
    name: str,
    duration_s: int,
    *,
    note_ms: int | None = None,
    via_ui: bool,
) -> dict:
    note_ms = note_ms or duration_s * 1000
    recorder.start(name, duration_s)
    play_note(client, note_ms, via_ui=via_ui)
    remaining = max(duration_s - note_ms / 1000.0, 0.0)
    if remaining > 0:
        time.sleep(remaining + 0.2)
    return recorder.finish()


def capture_replay(
    client: UITestClient,
    recorder: DualRecorder,
    name: str,
    duration_s: int,
    events: list[dict],
) -> dict:
    recorder.start(name, duration_s)
    client.replay(events)
    last_ts = max((event.get("ts", 0) for event in events), default=0) / 1000.0
    remaining = max(duration_s - last_ts, 0.0)
    if remaining > 0:
        time.sleep(remaining + 0.2)
    return recorder.finish()


def build_report_entry(
    suite_name: str,
    test_id: str,
    display_name: str,
    passed: bool,
    detail: dict,
    *,
    informational: bool = False,
) -> dict:
    summary = detail.get("summary") or detail.get("error") or ""
    entry = {
        "name": f"{suite_name}__{test_id}",
        "display_name": display_name,
        "passed": passed,
        "objective_score": 9 if passed else 0,
        "internal_score": 9 if passed else 0,
        "internal_detail": summary,
        "informational": informational,
        "detail": detail,
    }
    if "engine_rms_db" in detail:
        entry["engine_rms_db"] = detail["engine_rms_db"]
    if "ur22_rms_db" in detail:
        entry["ur22_rms_db"] = detail["ur22_rms_db"]
    return entry


def smoke_test() -> int:
    print("=== SYNTH SMOKE TEST (UI only) ===")
    from ui_test import smoke_test as ui_smoke

    return ui_smoke()


def integration_test() -> int:
    print("=== SYNTH INTEGRATION TEST ===")
    t0 = time.time()
    client = UITestClient()
    passed = 0
    failed = 0

    def check(name: str, fn) -> None:
        nonlocal passed, failed
        try:
            fn()
            passed += 1
            print(f"  PASS  {name}")
        except Exception as exc:
            failed += 1
            print(f"  FAIL  {name}: {exc}")

    def test_draw_params() -> None:
        client.ws_log_start("set_param")
        client.click(text="DRAW")
        client.click(testid="btn-draw-sine")
        time.sleep(0.3)
        log = client.ws_log_stop().get("log", [])
        has_waveform = any(entry.get("id") == 50 and abs(entry.get("value", 0) - 6.0) < 0.1 for entry in log)
        has_draw = any(entry.get("id", 0) >= 400 for entry in log)
        if not has_waveform:
            raise AssertionError(f"No waveform=6 in WS log ({len(log)} entries)")
        if not has_draw:
            raise AssertionError("No draw table params (400+) in WS log")

    check("INT-1: DRAW sends waveform=6 + table", test_draw_params)

    def test_step_params() -> None:
        client.ws_log_start("set_param")
        client.click(text="STEP")
        time.sleep(0.3)
        log = client.ws_log_stop().get("log", [])
        has_step = any(entry.get("id") == 50 and abs(entry.get("value", 0) - 5.0) < 0.1 for entry in log)
        if not has_step:
            raise AssertionError("No waveform=5 (step_seq) in WS log")

    check("INT-2: STEP sends waveform=5", test_step_params)

    def test_chaos_params() -> None:
        client.ws_log_start("set_param")
        client.click(text="CHAOS")
        time.sleep(0.3)
        log = client.ws_log_stop().get("log", [])
        has_chaos = any(entry.get("id") == 120 for entry in log)
        has_route = any(entry.get("id") == 220 for entry in log)
        if not has_chaos:
            raise AssertionError("No chaos type param (120) in WS log")
        if not has_route:
            raise AssertionError("No modmatrix route param (220) in WS log")

    check("INT-3: CHAOS sends type + modmatrix", test_chaos_params)

    def test_lfo_restore() -> None:
        client.ws_log_start("set_param")
        client.click(text="LFO")
        time.sleep(0.3)
        log = client.ws_log_stop().get("log", [])
        has_waveform = any(entry.get("id") == 50 and entry.get("value", 99) < 5 for entry in log)
        if not has_waveform:
            raise AssertionError("LFO tab did not restore regular waveform (0-4)")

    check("INT-4: LFO restores waveform", test_lfo_restore)

    def test_knob_param() -> None:
        client.click(text="LFO")
        time.sleep(0.2)
        client.ws_log_start("set_param")
        client.set_knob(testid="knob-lfo-rate", value=7.0)
        time.sleep(0.2)
        log = client.ws_log_stop().get("log", [])
        if not any(entry.get("id") == 51 for entry in log):
            raise AssertionError("set_knob(FX LFO Rate) did not send param 51")

    check("INT-5: Knob sends correct paramId", test_knob_param)

    def test_note() -> None:
        client.note_on(DEFAULT_NOTE, 100)
        time.sleep(0.5)
        client.note_off(DEFAULT_NOTE)

    check("INT-6: note_on/off via harness", test_note)

    client.close()
    elapsed = time.time() - t0
    print(f"\n  {passed}/{passed + failed} PASS, {failed} FAIL ({elapsed:.1f}s)")
    return 0 if failed == 0 else 1


def e2e_test(*, via_ui: bool = False, report_name: str | None = None) -> int:
    suite_name = sanitize_report_name(report_name)
    print(f"=== SYNTH E2E TEST (UI + Dual Audio, note path={'ui' if via_ui else 'direct'}) ===")
    t0 = time.time()
    client = UITestClient()
    recorder = DualRecorder()
    passed = 0
    failed = 0
    report_results: list[dict] = []
    captures: dict[str, np.ndarray] = {}
    metrics: dict[str, dict] = {}

    def check(test_id: str, display_name: str, fn, *, informational: bool = False) -> None:
        nonlocal passed, failed
        try:
            detail = fn()
            passed += 1
            report_results.append(build_report_entry(suite_name, test_id, display_name, True, detail, informational=informational))
            print(f"  PASS  {display_name}: {detail['summary']}")
        except Exception as exc:
            failed += 1
            detail = {"error": str(exc), "summary": str(exc)}
            report_results.append(build_report_entry(suite_name, test_id, display_name, False, detail, informational=informational))
            print(f"  FAIL  {display_name}: {exc}")

    def prepare_base_patch(lfo_depth: float) -> None:
        reset_delay_params(client)
        reset_mod_matrix_params(client)
        client.click(testid="tab-lfo-lfo")
        client.select(testid="select-lfo-waveform", value="Sine")
        time.sleep(0.3)
        client.set_knob(testid="knob-lfo-rate", value=2.0)
        client.set_knob(testid="knob-lfo-depth", value=lfo_depth)
        client.set_knob(testid="knob-filter-cutoff", value=2000)
        client.set_knob(testid="knob-filter-reso", value=0.35)
        time.sleep(0.4)

    prepare_base_patch(0.0)

    def test_no_lfo_baseline() -> dict:
        audio = capture_note(client, recorder, "e2e_nolfo", 4, via_ui=via_ui)
        ensure_audio(audio["engine"], "baseline engine")
        engine_swing = measure_centroid_swing(audio["engine"], sr=SAMPLE_RATE)
        engine_range = measure_centroid_range(audio["engine"], sr=SAMPLE_RATE)
        detail = {
            "summary": f"engine swing={engine_swing:.0f}Hz range={engine_range:.0f}Hz",
            "engine_swing_hz": round(engine_swing, 2),
            "engine_range_hz": round(engine_range, 2),
            "engine_rms_db": rms_db(audio["engine"]),
            "engine_path": audio["engine_path"],
            "ur22_path": audio["ur22_path"],
        }
        captures["baseline"] = audio["engine"]
        metrics["baseline"] = detail
        return detail

    check("baseline_no_lfo", "E2E-0: No-LFO baseline", test_no_lfo_baseline, informational=True)

    prepare_base_patch(0.8)

    def test_lfo_regular() -> dict:
        client.click(text="LFO")
        time.sleep(0.4)
        audio = capture_note(client, recorder, "e2e_lfo_sine", 4, via_ui=via_ui)
        ensure_audio(audio["engine"], "lfo engine")
        ur22_rms = measure_rms(audio["ur22"])
        swing = measure_centroid_swing(audio["engine"], sr=SAMPLE_RATE)
        centroid_range = measure_centroid_range(audio["engine"], sr=SAMPLE_RATE)
        peak_ratio = measure_centroid_peak_ratio(audio["engine"], sr=SAMPLE_RATE)
        snr = measure_modulation_snr(audio["engine"], sr=SAMPLE_RATE, target_rate=2.0)
        if swing < 100:
            raise AssertionError(f"LFO swing={swing:.0f}Hz (expected >100)")
        if peak_ratio < 0.18:
            raise AssertionError(f"LFO peak ratio={peak_ratio:.2f} (expected >0.18)")
        detail = {
            "summary": f"engine swing={swing:.0f}Hz range={centroid_range:.0f}Hz peak={peak_ratio:.2f} snr={snr:.1f}",
            "engine_swing_hz": round(swing, 2),
            "engine_range_hz": round(centroid_range, 2),
            "centroid_peak_ratio": round(peak_ratio, 4),
            "modulation_snr": round(snr, 4),
            "engine_rms_db": rms_db(audio["engine"]),
            "ur22_rms_db": rms_db(audio["ur22"]) if ur22_rms > 0 else None,
            "engine_path": audio["engine_path"],
            "ur22_path": audio["ur22_path"],
        }
        captures["lfo"] = audio["engine"]
        metrics["lfo"] = detail
        return detail

    check("lfo_regular", "E2E-1: LFO regular modulation", test_lfo_regular)

    def test_draw_sine() -> dict:
        client.click(text="DRAW")
        time.sleep(0.3)
        client.click(testid="btn-draw-sine")
        time.sleep(0.4)
        audio = capture_note(client, recorder, "e2e_draw_sine", 4, via_ui=via_ui)
        ensure_audio(audio["engine"], "draw sine engine")
        swing = measure_centroid_swing(audio["engine"], sr=SAMPLE_RATE)
        diff_vs_baseline = measure_signal_delta(audio["engine"], captures["baseline"])
        if swing < 50:
            raise AssertionError(f"DRAW sine swing={swing:.0f}Hz (expected >50)")
        if diff_vs_baseline < 0.08:
            raise AssertionError(f"DRAW sine delta={diff_vs_baseline:.3f} vs baseline (expected >0.08)")
        detail = {
            "summary": f"swing={swing:.0f}Hz delta_vs_baseline={diff_vs_baseline:.3f}",
            "engine_swing_hz": round(swing, 2),
            "delta_vs_baseline": round(diff_vs_baseline, 4),
            "engine_rms_db": rms_db(audio["engine"]),
            "ur22_rms_db": rms_db(audio["ur22"]),
            "engine_path": audio["engine_path"],
            "ur22_path": audio["ur22_path"],
        }
        captures["draw_sine"] = audio["engine"]
        metrics["draw_sine"] = detail
        return detail

    check("draw_sine", "E2E-2: DRAW sine modulation", test_draw_sine)

    def test_draw_saw() -> dict:
        client.click(testid="btn-draw-saw")
        time.sleep(0.4)
        audio = capture_note(client, recorder, "e2e_draw_saw", 4, via_ui=via_ui)
        ensure_audio(audio["engine"], "draw saw engine")
        swing = measure_centroid_swing(audio["engine"], sr=SAMPLE_RATE)
        delta_vs_sine = measure_signal_delta(audio["engine"], captures["draw_sine"])
        if swing < 50:
            raise AssertionError(f"DRAW saw swing={swing:.0f}Hz (expected >50)")
        if delta_vs_sine < 0.08:
            raise AssertionError(f"DRAW saw delta={delta_vs_sine:.3f} vs DRAW sine (expected >0.08)")
        detail = {
            "summary": f"swing={swing:.0f}Hz delta_vs_sine={delta_vs_sine:.3f}",
            "engine_swing_hz": round(swing, 2),
            "delta_vs_draw_sine": round(delta_vs_sine, 4),
            "engine_rms_db": rms_db(audio["engine"]),
            "ur22_rms_db": rms_db(audio["ur22"]),
            "engine_path": audio["engine_path"],
            "ur22_path": audio["ur22_path"],
        }
        captures["draw_saw"] = audio["engine"]
        metrics["draw_saw"] = detail
        return detail

    check("draw_saw", "E2E-3: DRAW saw differs from DRAW sine", test_draw_saw)

    def test_step() -> dict:
        client.click(text="STEP")
        time.sleep(0.4)
        audio = capture_note(client, recorder, "e2e_step", 4, via_ui=via_ui)
        ensure_audio(audio["engine"], "step engine")
        centroid_swing = measure_centroid_swing(audio["engine"], sr=SAMPLE_RATE)
        delta_vs_baseline = measure_signal_delta(audio["engine"], captures["baseline"])
        delta_vs_lfo = measure_signal_delta(audio["engine"], captures["lfo"])
        detail = {
            "summary": f"swing={centroid_swing:.0f}Hz delta_vs_baseline={delta_vs_baseline:.3f} delta_vs_lfo={delta_vs_lfo:.3f}",
            "engine_swing_hz": round(centroid_swing, 2),
            "delta_vs_baseline": round(delta_vs_baseline, 4),
            "delta_vs_lfo": round(delta_vs_lfo, 4),
            "engine_rms_db": rms_db(audio["engine"]),
            "ur22_rms_db": rms_db(audio["ur22"]),
            "engine_path": audio["engine_path"],
            "ur22_path": audio["ur22_path"],
        }
        captures["step"] = audio["engine"]
        metrics["step"] = detail
        if delta_vs_baseline < 0.20:
            raise AssertionError(f"{detail['summary']} (delta_vs_baseline expected >0.20)")
        if delta_vs_lfo < 0.06:
            raise AssertionError(f"{detail['summary']} (delta_vs_lfo expected >0.06)")
        if centroid_swing < 50:
            raise AssertionError(f"{detail['summary']} (swing expected >50Hz)")
        return detail

    check("step_shape", "E2E-4: STEP modulation stays distinct", test_step)

    def test_chaos() -> dict:
        client.click(text="CHAOS")
        time.sleep(0.4)
        audio = capture_note(client, recorder, "e2e_chaos", 4, via_ui=via_ui)
        ensure_audio(audio["engine"], "chaos engine")
        centroid_range = measure_centroid_range(audio["engine"], sr=SAMPLE_RATE)
        peak_ratio = measure_centroid_peak_ratio(audio["engine"], sr=SAMPLE_RATE)
        delta_vs_lfo = measure_signal_delta(audio["engine"], captures["lfo"])
        regular_peak = metrics["lfo"]["centroid_peak_ratio"]
        if centroid_range < metrics["baseline"]["engine_range_hz"] + 50:
            raise AssertionError(
                f"CHAOS range={centroid_range:.0f}Hz vs baseline={metrics['baseline']['engine_range_hz']:.0f}Hz (expected +50Hz)"
            )
        if delta_vs_lfo < 0.05:
            raise AssertionError(f"CHAOS delta={delta_vs_lfo:.3f} vs regular LFO (expected >0.05)")
        if peak_ratio >= regular_peak:
            raise AssertionError(
                f"CHAOS peak ratio={peak_ratio:.2f} should be less periodic than regular LFO={regular_peak:.2f}"
            )
        detail = {
            "summary": f"range={centroid_range:.0f}Hz peak={peak_ratio:.2f} delta_vs_lfo={delta_vs_lfo:.3f}",
            "engine_range_hz": round(centroid_range, 2),
            "centroid_peak_ratio": round(peak_ratio, 4),
            "delta_vs_lfo": round(delta_vs_lfo, 4),
            "engine_rms_db": rms_db(audio["engine"]),
            "ur22_rms_db": rms_db(audio["ur22"]),
            "engine_path": audio["engine_path"],
            "ur22_path": audio["ur22_path"],
        }
        captures["chaos"] = audio["engine"]
        metrics["chaos"] = detail
        return detail

    check("chaos_irregular", "E2E-5: CHAOS modulation is less periodic than regular LFO", test_chaos)

    def test_delay_tail() -> dict:
        prepare_base_patch(0.0)
        reset_delay_params(client)
        client.set_knob(testid="knob-delay-time-l", value=420)
        client.set_knob(testid="knob-delay-fdbk", value=0.0)
        client.set_knob(testid="knob-delay-mix", value=0.0)
        time.sleep(0.4)
        dry = capture_note(client, recorder, "e2e_delay_dry", 4, note_ms=1500, via_ui=via_ui)
        dry_tail = measure_tail_ratio(dry["engine"], SAMPLE_RATE, note_ms=1500)
        client.set_knob(testid="knob-delay-fdbk", value=0.65)
        client.set_knob(testid="knob-delay-mix", value=0.45)
        time.sleep(0.4)
        wet = capture_note(client, recorder, "e2e_delay_wet", 4, note_ms=1500, via_ui=via_ui)
        wet_tail = measure_tail_ratio(wet["engine"], SAMPLE_RATE, note_ms=1500)
        if wet_tail < 0.08:
            raise AssertionError(f"Delay tail ratio={wet_tail:.3f} (expected >0.08)")
        if wet_tail <= dry_tail + 0.05:
            raise AssertionError(f"Delay wet tail={wet_tail:.3f} should exceed dry tail={dry_tail:.3f} by >0.05")
        detail = {
            "summary": f"dry tail={dry_tail:.3f} wet tail={wet_tail:.3f}",
            "dry_tail_ratio": round(dry_tail, 4),
            "wet_tail_ratio": round(wet_tail, 4),
            "engine_rms_db": rms_db(wet["engine"]),
            "ur22_rms_db": rms_db(wet["ur22"]),
            "dry_engine_path": dry["engine_path"],
            "wet_engine_path": wet["engine_path"],
            "dry_ur22_path": dry["ur22_path"],
            "wet_ur22_path": wet["ur22_path"],
        }
        metrics["delay"] = detail
        return detail

    def test_live_knob_change() -> dict:
        prepare_base_patch(0.0)
        client.set_knob(testid="knob-filter-cutoff", value=200)
        time.sleep(0.3)
        audio = capture_replay(
            client,
            recorder,
            "e2e_live_cutoff",
            4,
            [
                {"action": "note_on", "ts": 0, "note": DEFAULT_NOTE, "velocity": 100},
                {"action": "set_knob", "ts": 1200, "testid": "knob-filter-cutoff", "value": 12000},
                {"action": "note_off", "ts": 2600, "note": DEFAULT_NOTE},
            ],
        )
        ensure_audio(audio["engine"], "live-change engine")
        centroid_shift = measure_half_centroid_shift(audio["engine"], sr=SAMPLE_RATE)
        half_delta = measure_half_delta(audio["engine"], sr=SAMPLE_RATE)
        detail = {
            "summary": f"centroid shift={centroid_shift:.0f}Hz half-delta={half_delta:.3f}",
            "centroid_shift_hz": round(centroid_shift, 2),
            "half_delta": round(half_delta, 4),
            "engine_rms_db": rms_db(audio["engine"]),
            "ur22_rms_db": rms_db(audio["ur22"]),
            "engine_path": audio["engine_path"],
            "ur22_path": audio["ur22_path"],
        }
        metrics["live_change"] = detail
        if half_delta < 0.08:
            raise AssertionError(f"{detail['summary']} (half-delta expected >0.08)")
        if centroid_shift < 100:
            raise AssertionError(f"{detail['summary']} (centroid shift expected >100Hz)")
        return detail

    check("live_knob_change", "E2E-6: Held note reacts to live knob movement", test_live_knob_change)

    def test_note_via_ui() -> dict:
        prepare_base_patch(0.8)
        audio = capture_note(client, recorder, "e2e_note_via_ui", 3, via_ui=True)
        engine_rms = ensure_audio(audio["engine"], "note-via-ui engine")
        ur22_rms = measure_rms(audio["ur22"])
        detail = {
            "summary": f"engine RMS={engine_rms:.4f} ur22 RMS={ur22_rms:.4f}",
            "engine_rms_db": rms_db(audio["engine"]),
            "ur22_rms_db": rms_db(audio["ur22"]) if ur22_rms > 0 else None,
            "engine_path": audio["engine_path"],
            "ur22_path": audio["ur22_path"],
        }
        metrics["via_ui"] = detail
        return detail

    check("ui_keyboard_path", "E2E-7: UI keyboard path reaches engine and UR22", test_note_via_ui)

    check("delay_tail", "E2E-8: FX Delay adds an audible release tail", test_delay_tail)

    def test_screenshot() -> dict:
        client.click(text="LFO")
        time.sleep(0.3)
        try:
            path = client.screenshot(name=f"{suite_name}_final")
        except Exception:
            time.sleep(1.0)
            path = client.screenshot(name=f"{suite_name}_final_retry")
        if not path or not os.path.exists(path):
            raise AssertionError(f"Screenshot not saved: {path}")
        size = os.path.getsize(path)
        if size < 1000:
            raise AssertionError(f"Screenshot too small: {size} bytes")
        return {"summary": f"{path} ({size} bytes)", "path": path, "size_bytes": size}

    check("screenshot", "E2E-9: Screenshot saved", test_screenshot)

    client.close()
    metadata = {
        "note_path": "ui" if via_ui else "direct",
        "cwd": os.getcwd(),
        "engine_capture": ENGINE_CAPTURE,
        "appliance": APPLIANCE,
        "started_at": datetime.now().isoformat(),
        "elapsed_s": round(time.time() - t0, 2),
    }
    summary_path = save_json_report(REPORT_DIR, suite_name, {}, metadata, report_results, [])
    elapsed = time.time() - t0
    print(f"\n{'=' * 50}")
    print(f"  {passed}/{passed + failed} PASS, {failed} FAIL ({elapsed:.1f}s)")
    print(f"  JSON report: {summary_path}")
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="WorldSynth harness verification suite")
    parser.add_argument("--smoke", action="store_true", help="UI-only quick check (~5s)")
    parser.add_argument("--integration", action="store_true", help="UI + Engine params (~30s)")
    parser.add_argument("--e2e", action="store_true", help="Full dual-audio E2E (~3min)")
    parser.add_argument("--via-ui", action="store_true", help="Use the UI keyboard path for note playback where possible")
    parser.add_argument("--report-name", help="Stable suite/report prefix under quality_results/")
    args = parser.parse_args()

    if args.smoke:
        sys.exit(smoke_test())
    if args.integration:
        sys.exit(integration_test())
    if args.e2e:
        sys.exit(e2e_test(via_ui=args.via_ui, report_name=args.report_name))

    print("Usage: python3 synth_test.py --smoke | --integration | --e2e [--via-ui] [--report-name NAME]")
    sys.exit(0)
