"""Session calibration — hardware baseline before every run."""
import hashlib
import json
import platform
import subprocess
import threading
import time
from datetime import datetime
from pathlib import Path

import numpy as np

from .align import MarkerEmitter
from .levels import VOICE_LEVEL_GAIN
from .capture import (
    WAV_DIR, SAMPLE_RATE,
    record_raw, load_capture, load_ur22_segment, get_ur22_alignment,
)
from .transport import fire_and_forget
from .site import APPLIANCE_NFS


def _site_nfs() -> str:
    return APPLIANCE_NFS


from audio_ears.analyzers.objective.spectrum import audible_rms_db  # noqa: E402


def rms_db(signal: np.ndarray) -> float:
    r = np.sqrt(np.mean(signal ** 2))
    return 20 * np.log10(r) if r > 1e-20 else -200.0


def _record_with_action(record_fn, action_fn, start_delay_s: float = 0.15):
    """Run a capture in the background and trigger an action while it is active."""
    result = {}
    error = {}

    def _run_record():
        try:
            result["value"] = record_fn()
        except Exception as exc:
            error["value"] = exc

    worker = threading.Thread(target=_run_record, daemon=True)
    worker.start()
    time.sleep(start_delay_s)
    action_fn()
    worker.join()

    if "value" in error:
        raise error["value"]
    return result.get("value")


def calibrate_session(
    adapter,
    marker: MarkerEmitter,
) -> dict:
    """Run once per session BEFORE all tests. Writes calibration.json + run_metadata.json.

    Uses TransportAdapter for all param changes (visible in UI).
    Uses adapter.ws_send for record commands (not user-visible).
    """
    cal = {}
    sr = adapter.fixture.get("sample_rate", SAMPLE_RATE)

    print("  [CAL] Session Calibration...")

    # Start from the init patch. Leftover parameters from an earlier run
    # (e.g. an active warp) change what the reference signals sound like.
    adapter.reset()

    # 1. UR22 Loopback Noise Floor (silence) — turn off all oscs via UI
    adapter.set_param("osc_level", 0.0)
    adapter.set_param("osc2_level", 0.0)
    adapter.set_param("osc3_level", 0.0)
    time.sleep(0.2)

    path_silence = record_raw(adapter.ws_send, "cal_silence", 2.0)
    left, right, _ = load_capture(path_silence, sr)
    silence_mono = (left + right) * 0.5
    cal["engine_noise_floor_db"] = float(rms_db(silence_mono))

    ur22_silence = load_ur22_segment("cal_silence", sr)
    if ur22_silence:
        ur22_l, ur22_r, _ = ur22_silence
        # The floor of what can be heard: below 20 Hz the loop wanders by
        # up to 30 dB from one second to the next (see audible_rms_db).
        cal["ur22_noise_floor_db"] = float(audible_rms_db((ur22_l + ur22_r) * 0.5, sr))
        cal["noise_floor_l_dbfs"] = float(rms_db(ur22_l))
        cal["noise_floor_r_dbfs"] = float(rms_db(ur22_r))
        cal["lr_noise_delta_db"] = round(cal["noise_floor_l_dbfs"] - cal["noise_floor_r_dbfs"], 2)
    else:
        cal["ur22_noise_floor_db"] = -200.0
        cal["noise_floor_l_dbfs"] = -200.0
        cal["noise_floor_r_dbfs"] = -200.0
        cal["lr_noise_delta_db"] = 0.0

    print(f"    Noise Floor: Engine={cal['engine_noise_floor_db']:.1f}dB, UR22={cal['ur22_noise_floor_db']:.1f}dB (L={cal['noise_floor_l_dbfs']:.1f} R={cal['noise_floor_r_dbfs']:.1f})")

    # 2. Latency Offset (sync burst → cross-correlation)
    # Everything the burst needs is set before the capture starts; inside
    # the capture only the note itself is sent, one command like the one
    # that started the capture, so the two keep their distance whatever the
    # link takes.
    if hasattr(marker, "prepare_sync_burst"):
        marker.prepare_sync_burst()
        burst = lambda: marker.fire_sync_burst(duration_ms=50)  # noqa: E731
    else:
        burst = lambda: marker.emit_sync_burst(adapter.ws_send, duration_ms=50)  # noqa: E731
    path_burst = _record_with_action(
        lambda: record_raw(adapter.ws_send, "cal_burst", 0.5),
        burst,
        start_delay_s=0.15,
    )
    eng_l, eng_r, _ = load_capture(path_burst, sr)
    eng_mono = (eng_l + eng_r) * 0.5

    cal["latency_samples"] = None
    cal["latency_ms"] = None
    if load_ur22_segment("cal_burst", sr):
        _apply_burst_alignment(cal, sr)
    marker.restore_after_burst(adapter.ws_send)

    print(f"    Latency: {cal['latency_ms']}ms ({cal['latency_samples']} samples)")

    # 3. Level calibration (sine reference) — all via UI (visible hand)
    adapter.set_param("osc_engine", 0)     # sine
    adapter.set_param("osc_level", 1.0)
    adapter.set_param("osc2_level", 0.0)
    adapter.set_param("osc3_level", 0.0)
    adapter.set_param("filter_type", 0)    # SVF
    adapter.set_param("filter_cutoff", 20000)  # open
    adapter.set_param("filter_resonance", 0.0)
    adapter.set_param("filter_drive", 0.0)
    adapter.fx_bypass()
    time.sleep(0.2)

    adapter.note_on(69, 100)  # A4 — visible cursor on keyboard
    time.sleep(0.3)
    path_ref = record_raw(adapter.ws_send, "cal_level_ref", 1.0)
    adapter.note_off(69)

    ref_l, ref_r, _ = load_capture(path_ref, sr)
    ref_mono = (ref_l + ref_r) * 0.5
    cal["engine_ref_db"] = float(rms_db(ref_mono))

    ur22_ref = load_ur22_segment("cal_level_ref", sr)
    if ur22_ref:
        ur22_l, ur22_r, _ = ur22_ref
        cal["ur22_ref_db"] = float(rms_db((ur22_l + ur22_r) * 0.5))
        cal["gain_offset_db"] = round(cal["ur22_ref_db"] - cal["engine_ref_db"], 2)
        # L/R separate gain offsets (Plan A.14 K2)
        ur22_ref_l = float(rms_db(ur22_l))
        ur22_ref_r = float(rms_db(ur22_r))
        cal["gain_offset_l_db"] = round(ur22_ref_l - cal["engine_ref_db"], 2)
        cal["gain_offset_r_db"] = round(ur22_ref_r - cal["engine_ref_db"], 2)
        cal["lr_gain_delta_db"] = round(cal["gain_offset_l_db"] - cal["gain_offset_r_db"], 2)
        _apply_channel_offsets(cal, ur22_l, ur22_r, sr)
    else:
        cal["ur22_ref_db"] = -200.0
        cal["gain_offset_db"] = 0.0
        cal["gain_offset_l_db"] = 0.0
        cal["gain_offset_r_db"] = 0.0
        cal["lr_gain_delta_db"] = 0.0

    print(f"    Level: Engine={cal['engine_ref_db']:.1f}dB, UR22={cal['ur22_ref_db']:.1f}dB, Offset={cal['gain_offset_db']:+.1f}dB (L={cal.get('gain_offset_l_db',0):+.1f} R={cal.get('gain_offset_r_db',0):+.1f})")

    # 4. K3 — Headroom/Clip test (1kHz sine at increasing levels)
    clip_levels = [-24, -18, -12, -9, -6]
    clip_results = {}
    analog_clip_db = None
    for level_db in clip_levels:
        gain = 10 ** (level_db / 20.0)
        adapter.set_param("osc_engine", 0)  # sine
        adapter.set_param("osc_level", min(1.0, gain))
        # The steps are labelled with the level they had when a voice was
        # 9.1 dB louder; the master volume brings the tone back to it, so
        # that the last steps still reach the level where the loop clips.
        adapter.set_param("master_volume", (min(1.0, gain * 1.2) if gain > 0.8 else 0.8) / VOICE_LEVEL_GAIN)
        adapter.set_param("filter_cutoff", 20000)
        adapter.set_param("filter_resonance", 0.0)
        adapter.fx_bypass()
        time.sleep(0.1)
        adapter.note_on(69, 100)
        time.sleep(0.3)
        path_headroom = record_raw(adapter.ws_send, f"cal_headroom_{abs(level_db)}", 0.5)
        adapter.note_off(69)
        time.sleep(0.1)
        ur22_hr = load_ur22_segment(f"cal_headroom_{abs(level_db)}", sr)
        if ur22_hr:
            hr_l, hr_r, _ = ur22_hr
            peak_l = float(np.max(np.abs(hr_l)))
            peak_r = float(np.max(np.abs(hr_r)))
            clipped = peak_l >= 0.99 or peak_r >= 0.99
            clip_results[level_db] = {"peak_l": peak_l, "peak_r": peak_r, "clipped": clipped}
            if clipped and analog_clip_db is None:
                analog_clip_db = level_db
    cal["headroom_results"] = clip_results
    cal["analog_clip_onset_db"] = analog_clip_db
    if clip_results:
        last_level = next((level for level in reversed(clip_levels) if level in clip_results), None)
        last = clip_results[last_level] if last_level is not None else None
    else:
        last = None
    if last is not None:
        cal["peak_headroom_l_db"] = round(20 * np.log10(max(1e-10, 1.0 - last["peak_l"])), 1)
        cal["peak_headroom_r_db"] = round(20 * np.log10(max(1e-10, 1.0 - last["peak_r"])), 1)
    else:
        cal["peak_headroom_l_db"] = None
        cal["peak_headroom_r_db"] = None
    print(f"    Headroom: clip onset at {analog_clip_db}dBFS" if analog_clip_db else "    Headroom: no analog clip detected")

    # 5. K6 — Crosstalk/Polarity (send only L, measure R leakage)
    # Play sine on L only (pan hard left)
    adapter.set_param("osc_engine", 0)
    adapter.set_param("osc_level", 1.0)
    adapter.set_param(14, -1.0)  # osc1_pan = hard left
    adapter.set_param("master_volume", 0.8)
    adapter.set_param("filter_cutoff", 20000)
    adapter.fx_bypass()
    time.sleep(0.1)
    adapter.note_on(69, 100)
    time.sleep(0.3)
    path_xtalk = record_raw(adapter.ws_send, "cal_crosstalk_l", 0.5)
    adapter.note_off(69)
    adapter.set_param(14, 0.0)  # restore center pan
    time.sleep(0.1)

    ur22_xt = load_ur22_segment("cal_crosstalk_l", sr)
    if ur22_xt:
        xt_l, xt_r, _ = ur22_xt
        xt_l_rms = rms_db(xt_l)
        xt_r_rms = rms_db(xt_r)
        cal["crosstalk_lr_db"] = round(xt_r_rms - xt_l_rms, 1) if xt_l_rms > -100 else None
        # Polarity: L and R should have same sign at peaks
        if len(xt_l) > 100 and len(xt_r) > 100:
            corr = float(np.corrcoef(xt_l[:min(len(xt_l), len(xt_r))],
                                      xt_r[:min(len(xt_l), len(xt_r))])[0, 1])
            cal["polarity_ok"] = corr > -0.5  # anti-phase would be < -0.5
        else:
            cal["polarity_ok"] = None
    else:
        cal["crosstalk_lr_db"] = None
        cal["polarity_ok"] = None
    cal["crosstalk_rl_db"] = cal.get("crosstalk_lr_db")  # symmetric assumption
    print(f"    Crosstalk: L→R={cal['crosstalk_lr_db']}dB, Polarity={'OK' if cal.get('polarity_ok') else 'N/A'}")

    # Calibration status
    cal["calibration_status"] = "K1,K2,K3,K4,K6"
    cal["calibration_blocks"] = ["K1", "K2", "K3", "K4", "K6"]
    # K5 (Frequency Response) is optional — requires sweep generator
    cal.setdefault("frequency_response_measured", False)

    # 6. Metadata
    cal["sample_rate"] = sr
    cal["timestamp"] = datetime.now().isoformat()

    # Write mandatory artifacts
    WAV_DIR.mkdir(parents=True, exist_ok=True)
    (WAV_DIR / "calibration.json").write_text(json.dumps(cal, indent=2))

    metadata = collect_run_metadata()
    (WAV_DIR / "run_metadata.json").write_text(json.dumps(metadata, indent=2))

    print("    Calibration complete. Artifacts written.")
    return cal



def _apply_channel_offsets(cal: dict, ur22_l, ur22_r, sr: int) -> None:
    """Loopback level offset per channel.

    The loopback is stereo and the two inputs of the interface have their own
    gain (3 dB apart on the current setup), so one mono offset is only right
    for centred material.
    """
    path = WAV_DIR / "cal_level_ref.f32raw"
    if not path.exists():
        return
    eng_l, eng_r, _ = load_capture(path, sr)
    n = min(len(eng_l), len(ur22_l))
    if n < 1:
        return
    cal["engine_ref_l_db"] = float(rms_db(eng_l[:n]))
    cal["engine_ref_r_db"] = float(rms_db(eng_r[:n]))
    cal["gain_offset_l_db"] = round(float(rms_db(ur22_l[:n])) - cal["engine_ref_l_db"], 2)
    cal["gain_offset_r_db"] = round(float(rms_db(ur22_r[:n])) - cal["engine_ref_r_db"], 2)
    cal["lr_gain_delta_db"] = round(cal["gain_offset_l_db"] - cal["gain_offset_r_db"], 2)


def _apply_burst_alignment(cal: dict, sr: int) -> bool:
    """Take the UR22 latency from where the sync burst was found in the session.

    The value is the distance between the position predicted from timestamps
    and the position confirmed by content. A burst that could not be located
    yields no latency instead of a number that looks like one.
    """
    alignment = get_ur22_alignment("cal_burst")
    if alignment is None:
        return False
    cal["alignment_clock"] = alignment.clock
    cal["burst_corr"] = round(float(alignment.corr), 4)
    if alignment.located:
        cal["ur22_polarity"] = int(alignment.polarity)
        cal["latency_samples"] = int(alignment.lag_frames())
        cal["latency_ms"] = round(alignment.lag_frames() / sr * 1000, 2)
    else:
        cal["latency_samples"] = None
        cal["latency_ms"] = None
    return True


def recalibrate_ur22(cal: dict) -> dict:
    """Re-read UR22 calibration segments after session file is available locally.

    Called after ur22_capture_stop() copies the session file from the appliance.
    Updates cal dict in-place with actual UR22 noise floor, gain offset, latency etc.
    """
    sr = cal.get("sample_rate", SAMPLE_RATE)
    updated = False

    # K1: Noise Floor
    ur22_silence = load_ur22_segment("cal_silence", sr)
    if ur22_silence:
        ur22_l, ur22_r, _ = ur22_silence
        # The floor of what can be heard: below 20 Hz the loop wanders by
        # up to 30 dB from one second to the next (see audible_rms_db).
        cal["ur22_noise_floor_db"] = float(audible_rms_db((ur22_l + ur22_r) * 0.5, sr))
        cal["noise_floor_l_dbfs"] = float(rms_db(ur22_l))
        cal["noise_floor_r_dbfs"] = float(rms_db(ur22_r))
        cal["lr_noise_delta_db"] = round(cal["noise_floor_l_dbfs"] - cal["noise_floor_r_dbfs"], 2)
        updated = True

    # K2: Level / Gain Offset
    ur22_ref = load_ur22_segment("cal_level_ref", sr)
    if ur22_ref:
        ur22_l, ur22_r, _ = ur22_ref
        cal["ur22_ref_db"] = float(rms_db((ur22_l + ur22_r) * 0.5))
        cal["gain_offset_db"] = round(cal["ur22_ref_db"] - cal.get("engine_ref_db", 0), 2)
        ur22_ref_l = float(rms_db(ur22_l))
        ur22_ref_r = float(rms_db(ur22_r))
        cal["gain_offset_l_db"] = round(ur22_ref_l - cal.get("engine_ref_db", 0), 2)
        cal["gain_offset_r_db"] = round(ur22_ref_r - cal.get("engine_ref_db", 0), 2)
        cal["lr_gain_delta_db"] = round(cal["gain_offset_l_db"] - cal["gain_offset_r_db"], 2)
        _apply_channel_offsets(cal, ur22_l, ur22_r, sr)
        updated = True

    # K4: Latency
    if load_ur22_segment("cal_burst", sr) and _apply_burst_alignment(cal, sr):
        updated = True

    if updated:
        # Re-write calibration.json
        WAV_DIR.mkdir(parents=True, exist_ok=True)
        (WAV_DIR / "calibration.json").write_text(json.dumps(cal, indent=2))
        print(f"  [CAL] UR22 recalibrated: NF={cal['ur22_noise_floor_db']:.1f}dB, "
              f"Offset={cal.get('gain_offset_db', 0):+.1f}dB (L={cal.get('gain_offset_l_db',0):+.1f} R={cal.get('gain_offset_r_db',0):+.1f}), "
              f"Latency={cal.get('latency_ms', 0)}ms")
    else:
        print("  [CAL] UR22 recalibration: no segments found")
    return cal


def _engine_build() -> dict:
    try:
        from audio_ears.core.engine_info import engine_info
        info = engine_info() or {}
    except Exception:
        info = {}
    return {
        "engine_build": info.get("build", "unknown"),
        "engine_voices": info.get("voices"),
        # The commit the measured engine was built from and when (engine_info).
        "engine_commit": info.get("commit") or "unknown",
        "engine_built": info.get("built"),
        # What it ran at (engine_info), not what the suites assume.
        "sample_rate": info.get("sample_rate"),
        "period_frames": info.get("period_frames"),
    }


def _engine_oversampling() -> str:
    """How often the engine's nonlinear stages run by the quality layer A is set to (dsp/quality.zig)."""
    try:
        from audio_ears.core.ws import engine_layer_values
        return {0: "1x", 1: "2x", 2: "4x"}.get(round(engine_layer_values(0)[195]), "unknown")
    except Exception:
        return "unknown"


def _source_commit() -> tuple[str, str]:
    """The commit and state of the audio_ears source this run came from: asked
    of the tree the module lies in, not of the directory the run started in
    (a chain or the appliance starts outside any tree)."""
    here = Path(__file__).resolve().parent
    try:
        commit = subprocess.check_output(["git", "-C", str(here), "rev-parse", "HEAD"],
                                         stderr=subprocess.DEVNULL).strip().decode()
        dirty = "dirty" if subprocess.call(["git", "-C", str(here), "diff", "--quiet"],
                                           stderr=subprocess.DEVNULL) != 0 else "clean"
        return commit, dirty
    except Exception:
        return "unknown", "unknown"


def metadata_problems(metadata: dict) -> list[str]:
    """What a run's metadata lacks to say what was measured: a result without
    the engine's commit and build cannot be told from another (#547; all 37
    results of the chain of 2026-12-02 read git_commit "unknown"). A run with
    any of these is an error, not a result."""
    problems = []
    if metadata.get("git_commit") in (None, "", "unknown"):
        problems.append("the engine measured did not name its commit (engine_info)")
    if metadata.get("engine_build") in (None, "", "unknown"):
        problems.append("the engine measured did not name its build (engine_info)")
    from audio_ears.core.engine_info import runtime_refusal
    runtime = runtime_refusal({"sample_rate": metadata.get("sample_rate"),
                               "period_frames": metadata.get("period_frames")})
    if runtime:
        problems.append(runtime)
    return problems


def collect_run_metadata() -> dict:
    """Collect reproducibility metadata for this run."""
    # What was measured is the engine: its commit, from engine_info. Before,
    # git rev-parse ran in the directory the run started in, outside any tree
    # in the chain and on the appliance, and wrote "unknown".
    engine = _engine_build()
    git_commit = engine["engine_commit"]
    source_commit, git_dirty = _source_commit()

    # The engine's own block and quality; what it does not say stays unknown.
    buffer_size = engine["period_frames"] or "unknown"
    oversampling = _engine_oversampling()

    return {
        "git_commit": git_commit,
        "source_commit": source_commit,
        "git_dirty": git_dirty,
        "buffer_size": buffer_size,
        "oversampling": oversampling,
        "random_seed": None,  # deterministic — no random in DSP
        "plugin_format": "standalone",  # or "clap" / "vst3"
        # The engine measured (#547): its build, voices, commit and build time.
        **engine,
        "os": platform.platform(),
        "cpu": platform.processor() or platform.machine(),
        "python": platform.python_version(),
        "audio_ears_version": "2.0.0",
        "nfs_mount": _site_nfs(),
        "ur22_device": "Steinberg UR22",
        "timestamp": datetime.now().isoformat(),
    }
