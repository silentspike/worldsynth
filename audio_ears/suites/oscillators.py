"""Oscillator test suite v2 — strict two-phase: capture first, analyze second.

Phase 1 (CAPTURE): Only setup + play + record. Zero analysis. Engine under RT load.
Phase 2 (ANALYZE): Engine idle. Load files, run all FFT/scipy/librosa. Low priority.

Filter is always OPEN (cutoff=20kHz, reso=0) for all OSC tests.
MIDI Panic between engine switches.
"""
import json
import subprocess
import time
import numpy as np
from pathlib import Path
from datetime import datetime
from ..core.capture import record_and_load, load_capture, SAMPLE_RATE, WAV_DIR
from ..core import engine_status, take_events, wav_import, window_takes
from ..core.transport import TransportAdapter
from . import led_take, wt_morph
from .osc_test_registry import ENGINE_FM, ENGINE_WT, WT_SHAPE_REFERENCES
from .osc_analyzers import is_clipped, is_finite


# ── Progress ──
_PROGRESS_LOG = WAV_DIR.parent / "progress.log"
_progress_state = {"cap_idx": 0, "ana_idx": 0, "total": 0}



# A control goes its whole way while they record (led_take.py).
LED_TAKES = ("osc_click_sweep_saw", "osc_click_sweep_sq", "osc_quantize_sweep", "osc_motion_pwm", "osc_motion_warp")


def notes_alone(spec) -> bool:
    """Whether the steps of a take are all notes: they go out in one message, and its analyzer counts from the onset."""
    return bool(spec.steps) and all(kind in ("on", "off") for _, kind, *_ in spec.steps)


def led_from_a_note(spec) -> bool:
    """Whether a take is notes and then one control on its way: the window plays both from one message."""
    return bool(spec.steps) and spec.steps[-1][1] == "course" and all(kind in ("on", "off") for _, kind, *_ in spec.steps[:-1]) \
        and len(spec.steps) > 1


def keys_of(steps) -> list[tuple]:
    """The steps of a take that are all notes, (seconds, "on" or "off", key[, velocity 100]), as Rig.play_keys takes them:
    from the first on."""
    return [(at - steps[0][0], key, (*velocity, 100)[0] if kind == "on" else None) for at, kind, key, *velocity in steps]


def play_steps(rig, spec, started: float, sounding: list[int]) -> None:
    """Play `spec.steps` from `started` on. `sounding`: the keys that are held, noted before they go out, so that whoever
    records can let them go whatever becomes of the take."""
    notes = [step for step in spec.steps if step[1] in ("on", "off")]
    held = [key for key, kind in {key: kind for _, kind, key, *_ in notes}.items() if kind == "on"]
    if notes_alone(spec) or led_from_a_note(spec):
        sounding.extend(held)
        rig.at(started, notes[0][0])
        if notes_alone(spec):
            rig.play_keys(keys_of(notes))
            return
        at, _, name, *way = spec.steps[-1]
        if rig.ride(keys_of(notes), name, at - notes[0][0], *way):
            return
        sounding.clear()  # no window that leads: nothing was played
    for at, kind, key, *velocity in spec.steps:
        rig.at(started, at)
        if kind == "midi":
            rig.midi(key, *velocity)
        elif kind == "course":
            rig.lead(started, at, key, *velocity)
        elif kind == "on":
            rig.note_on(key, *velocity)
            sounding.append(key)
        elif kind == "off":
            rig.note_off(key)
            sounding.remove(key)
        else:
            raise ValueError(f"{spec.name}: no step of the kind {kind!r}")


def failure_result(rec_name: str, group: str, detail: str) -> dict:
    """A recording that is missing or holds NaN: the worst a test can find,
    a hard failure. Marked gate "C" it was read by no gate (#538 A2)."""
    return {
        "name": rec_name, "group": group,
        "objective_score": 0, "passed": False,
        "detail": detail,
        "suite": "oscillators", "gate": "hard",
    }

def _plog(line: str):
    print(line, flush=True)
    with open(_PROGRESS_LOG, "a") as f:
        f.write(line + "\n")
        f.flush()


def _sr_meta_path(name: str) -> Path:
    return WAV_DIR / f"{name}.sr"


def _write_capture_sr(name: str, sample_rate: int) -> None:
    _sr_meta_path(name).write_text(str(int(sample_rate)))


def _read_capture_sr(name: str) -> int:
    try:
        return int(_sr_meta_path(name).read_text().strip())
    except Exception:
        return SAMPLE_RATE


def _why_no_engine_restart() -> str | None:
    """Why the suite may not restart the engine it measures; None if it may.

    The restart ends every `worldsynth` of its machine (pkill -x) and starts
    the appliance's engine again. On a development desktop that would end the
    engines and windows of every instance (#536): only the appliance's own
    engine is restarted.
    """
    import os
    from ..core.site import APPLIANCE_ENGINE_HOST
    from ..core.ws import WS_HOST
    if os.environ.get("WORLDSYNTH_INSTANCE", "").strip():
        return "the engine of an instance is not restarted by the suite"
    if WS_HOST != APPLIANCE_ENGINE_HOST:
        return f"only the appliance's engine is restarted, not the one at {WS_HOST}"
    return None


def _restart_remote_engine(adapter: TransportAdapter, sample_rate: int = SAMPLE_RATE) -> int:
    """Restart the appliance engine with an explicit sample-rate override."""
    from ..core.ws import start_drain, ws_connect, ws_send_text

    refused = _why_no_engine_restart()
    if refused:
        raise RuntimeError(refused)

    target_sr = int(sample_rate or SAMPLE_RATE)
    log_path = f"/tmp/worldsynth-o27-{target_sr}.log"
    # The xrun counters start at zero again after the restart; keep what the
    # engine counted so far, otherwise Gate B cannot judge this run.
    engine_status.note_restart()
    # The engine that runs, started again: not the one at the standard path,
    # which a test run overwrites with a debug build (#547).
    remote_cmd = (
        'exe=$(readlink /proc/$(pgrep -x worldsynth | head -1)/exe 2>/dev/null); exe="${exe% (deleted)}"; '
        '[ -x "$exe" ] || exe=/tmp/worldsynth/synth/zig-out/bin/worldsynth; '
        "pkill -x worldsynth; sleep 2; "
        f'nohup "$exe" --headless --ws-port 9090 '
        f"--capture --device UR22 --midi UR22 --sample-rate {target_sr} "
        f"> {log_path} 2>&1 &"
    )
    from ..core.site import appliance_command
    subprocess.run(
        appliance_command(remote_cmd),
        check=True,
        capture_output=True,
        text=True,
    )

    deadline = time.time() + 15.0
    while time.time() < deadline:
        ws_state = subprocess.run(
            appliance_command('ss -tlnp | grep 9090'),
            capture_output=True,
            text=True,
        )
        if ws_state.returncode == 0:
            break
        time.sleep(0.5)
    else:
        raise RuntimeError(f"engine WS did not come back after sample-rate switch to {target_sr}Hz")

    old_ws = getattr(adapter, "_ws_sock", None)
    if old_ws is not None:
        try:
            old_ws.close()
        except Exception:
            pass

    last_exc = None
    while time.time() < deadline:
        try:
            ws = ws_connect()
            start_drain(ws)  # send-only connection, see start_drain
            adapter._ws_sock = ws

            def _send(text: str, _adapter=adapter) -> None:
                ws_send_text(_adapter._ws_sock, text)

            adapter.ws_send = _send
            break
        except Exception as exc:
            last_exc = exc
            time.sleep(0.5)
    else:
        raise RuntimeError(
            f"engine reconnect after sample-rate switch to {target_sr}Hz failed: {last_exc}"
        )

    # The connection for MIDI, once a take has opened it, leads to the engine
    # that was stopped: the next take opens a new one. Here and not in
    # MidiWire.send: a connection that breaks within a take stays an error.
    from ..core import midi_wire
    midi_wire.use(None)

    # The UI test client still holds its connection to the engine that was
    # stopped; the first UI command after the restart ended in a broken pipe.
    ui_client = getattr(adapter, "client", None)
    if ui_client is not None:
        ui_client.reconnect()

    try:
        backend_info = subprocess.run(
            appliance_command(f"grep 'Backend:' {log_path} | tail -1"),
            capture_output=True,
            text=True,
            timeout=5,
        )
        info = backend_info.stdout.strip()
        if info:
            _plog(f"    Engine: {info}")
    except Exception:
        pass

    # The rate the device runs at, not the one asked for: with a capture on
    # the same clock the UR22 kept 48 kHz, and every O27 take ran at 48 kHz
    # while it was analysed as 44.1 or 96 kHz (#538).
    from ..core.engine_info import engine_info
    rate, _ = _engine_runs_at(engine_info())
    if rate != target_sr:
        raise RuntimeError(f"engine runs at {rate} Hz after the restart for {target_sr} Hz "
                           "(a stream on the same clock holds the rate)")
    return rate


# ── MIDI Note → Frequency ──
def _note_to_freq(note: int | list[int]) -> float:
    """Convert MIDI note to frequency in Hz. For chords, return first note's freq."""
    n = note[0] if isinstance(note, list) else note
    return 440.0 * (2.0 ** ((n - 69) / 12.0))


# ── Load recording from disk ──
def _load(name: str, stereo: bool = False) -> tuple[np.ndarray, int]:
    """Load an f32raw recording from WAV_DIR.
    If stereo=True, returns shape (N, 2) array. Otherwise mono (N,)."""
    name = window_takes.file_name(name)
    path = WAV_DIR / f"{name}.f32raw"
    sample_rate = _read_capture_sr(name)
    if not path.exists():
        raw_path = WAV_DIR / f"{name}.raw"
        if raw_path.exists():
            left, right, _ = load_capture(raw_path, sample_rate)
            if stereo:
                n = min(len(left), len(right))
                return np.column_stack([left[:n], right[:n]]).astype(np.float32), sample_rate
            return window_takes.mono(left, right), sample_rate
        return np.zeros(1, dtype=np.float32), sample_rate
    raw = np.fromfile(path, dtype=np.float32)
    if len(raw) > 100:
        left = raw[0::2]
        right = raw[1::2]
        if stereo:
            n = min(len(left), len(right))
            return np.column_stack([left[:n], right[:n]]), sample_rate
        mono = window_takes.mono(left, right)
        return mono, sample_rate
    return raw, sample_rate


def _take_on_time(adapter, name: str, file_name: str, take) -> bool:
    """Record `name` with `take()`, and once more each time a note of it came late: that take alone, not the run.

    One whose notes were late every time is no recording. Its files go, so nothing is read of it or of an earlier
    run's, and the tests judged on it are entered as not measured: neither passed nor failed, and the run is open.
    """
    from ..core.take_events import TakeTimingError
    from ..core.transport import REPEATS
    for again in range(REPEATS + 1):
        try:
            take()
            return True
        except TakeTimingError as late:
            why = str(late)
            _plog(f"    {file_name}: no measurement: {why}")
            adapter.silence()
            time.sleep(0.3)
        if again < REPEATS:
            adapter.ledger.repeated(1, why)
    for file in WAV_DIR.glob(f"{file_name}.*"):
        file.unlink()
    adapter.ledger.not_measured([name, *(test for test, judged_on in get_judged_recordings().items() if name in judged_on)],
                                f"its notes were late in each of {REPEATS + 1} takes: {why}")
    return False


def _rms_db(signal: np.ndarray) -> float:
    r = float(np.sqrt(np.mean(np.square(signal)) + 1e-30))
    return 20 * np.log10(r) if r > 1e-20 else -200.0


# ══════════════════════════════════════════════════════════════
# RESULT RECORDING MAP (for HTML report + UR22/UI scoring)
# ══════════════════════════════════════════════════════════════

def get_result_recording_map() -> dict[str, list[str]]:
    """Map group names to their recording names."""
    from .osc_test_registry import get_result_recording_map as _get
    return _get()


def get_judged_recordings() -> dict[str, list[str]]:
    """Test -> every recording it is judged on: with the one it is compared with, which may be no test of its group."""
    from .osc_test_registry import RECORDINGS
    single = {name: [name, *([] if (other := _reference_of(name, spec.group)) is None else [other])] for name, spec in RECORDINGS.items()}
    groups = {group: list(dict.fromkeys(other for name in names for other in single.get(name, [name])))
              for group, names in get_result_recording_map().items()}
    return single | groups


# ══════════════════════════════════════════════════════════════
# TEST FILTER EXPANSION
# ══════════════════════════════════════════════════════════════

def expand_test_filter(test_filter: set[str]) -> set[str]:
    """Expand group IDs like 'O1-Pitch' to individual recording names."""
    from .osc_test_registry import RECORDINGS
    from .test_names import recordings_of
    found = recordings_of("oscillators", test_filter)
    # What a take is compared with is recorded with it: without it the take is not measured.
    return found | {other for name in found if (other := _reference_of(name, RECORDINGS[name].group)) is not None}


def takes_of_group(group: str, needed: set[str]) -> list[str]:
    """What to record of a group, in its order. A take that others are only compared with is no test of the group
    (O24's without expression), and stands first: not recorded, it left all of them without a verdict."""
    from .osc_test_registry import AGGREGATES, RECORDINGS
    if group not in AGGREGATES:
        return []
    tests = AGGREGATES[group].recordings
    compared = [name for name, spec in RECORDINGS.items() if spec.group == group and name not in tests]
    return [name for name in (*compared, *tests) if name in needed]


# ══════════════════════════════════════════════════════════════
# CONTEXT BUILDING (per-group analyzer context)
# ══════════════════════════════════════════════════════════════

# Settings of the engine at run time, not parameters: osc_setup leaves them
# to the capture loop. Sent as parameters they went to ids 900 and 48000,
# and nothing changed (O26 ran every take at 128 frames until 2026-11-25).
RUNTIME_SETTINGS = ("sample_rate", "buffer_size")

# Set while the take runs, by the take: sent with the setup as well, the
# engine of O23 was switched before the note began, and the take held one
# engine from its first sample to its last (audit 2026-11-25, K1).
SET_DURING_THE_TAKE = ("engine_switch_to",)


def played_engines(spec) -> set[int]:
    """The engines an oscillator has at any time of a take, by their numbers."""
    later = [(spec.extra_setup or {}).get(name) for name in ("osc2_engine", "osc3_engine", "engine_switch_to")]
    return {int(engine) for engine in (spec.setup.get("osc", 1), *later) if engine is not None}

# The engine's period outside O26.
ENGINE_PERIOD = 128

# The attack every recording has that names none of its own, in seconds.
ATTACK_S = 0.005


def _reference_of(rec_name: str, group: str) -> str | None:
    """The take a recording is compared with, if any (same path)."""
    if group == "O13-Warp" and rec_name != "osc_warp_none":
        return "osc_warp_none"
    if rec_name == "osc_noise_keytrack":
        return "osc_noise_white"
    if group == "O24-MPECombo" and rec_name != "osc_mpe_plain":
        return "osc_mpe_plain"
    if group == "O26-BufSizeSens" and rec_name != f"osc_bufsz_{ENGINE_PERIOD}":
        return f"osc_bufsz_{ENGINE_PERIOD}"
    if group == "O27-SampleRateSens" and rec_name != f"osc_sr_{SAMPLE_RATE}":
        return f"osc_sr_{SAMPLE_RATE}"
    return WT_SHAPE_REFERENCES.get(rec_name)


def _engine_runs_at(info: dict | None) -> tuple[int, int]:
    """(rate, period in frames) the engine reports; engines before #538 report no period."""
    if not info or "period_frames" not in info:
        raise RuntimeError(f"engine_info names no period_frames (an engine before #538?): {info}")
    return int(info.get("sample_rate", 0)), int(info["period_frames"])


def _set_engine_period(adapter: TransportAdapter, frames: int) -> int:
    """The engine's period to `frames`, checked against what it runs at (engine_info).

    The device may keep its period: on the UR22 a running capture holds it
    for the playback (#538), and the engine reported the request as done.
    """
    from ..core.engine_info import engine_info
    adapter.ws_send(json.dumps({"cmd": "set_buffer_size", "val": int(frames)}))
    deadline = time.time() + 5.0
    info = None
    while time.time() < deadline:
        time.sleep(0.2)
        info = engine_info()
        if info and _engine_runs_at(info)[1] == int(frames):
            return int(frames)
    raise RuntimeError(f"engine period did not become {frames} frames: engine_info {info}")


def _unison_of(spec) -> dict:
    """The voices a take of O6 or O14 plays: what each has to be by the law of the unison."""
    from ..analyzers.unison_voices import voices
    extra = spec.extra_setup or {}
    osc = f"osc{(spec.wanted or {}).get('unison_on', 1)}"
    # What is not set stands where _apply_setup puts it: one voice, the exponential curve, a full blend.
    return {"voice_hz": _note_to_freq(spec.note), "voice_gain": 100.0 / 127.0 * extra.get("master_volume", 0.8),
            "voices": voices(int(extra.get(f"{osc}_uni_count", 1)), float(extra.get(f"{osc}_uni_detune", 0.0)),
                             float(extra.get(f"{osc}_uni_spread", 0.0)), int(extra.get(f"{osc}_uni_curve", 1)))}


def _mix_of(spec) -> tuple[list[dict], float]:
    """The oscillators a take of O12 plays, and the gain of its velocity and its master."""
    from .osc_test_registry import WAVE_SAW, WAVE_SQUARE, WAVE_TRIANGLE
    waves = {WAVE_SAW: "saw", WAVE_SQUARE: "square", WAVE_TRIANGLE: "triangle"}
    extra = spec.extra_setup or {}
    from ..analyzers.mix_parts import start_phase
    first = start_phase(spec.note, 1)
    parts = [dict(name="osc1", wave=waves[spec.setup["osc"]], ratio=1.0, level=1.0, start=first)]
    for n in (2, 3):
        if extra.get(f"osc{n}_level"):
            parts.append(dict(name=f"osc{n}", wave=waves[extra[f"osc{n}_waveform"]], level=extra[f"osc{n}_level"],
                              ratio=2.0 ** (extra.get(f"osc{n}_detune", 0.0) / 1200.0), start=start_phase(spec.note, n)))
    if extra.get("sub_level"):
        # The sub leaves in step with oscillator 1, an octave down.
        parts.append(dict(name="sub", wave="sine", ratio=0.5, level=extra["sub_level"], start=first / 2.0))
    # Every take of the suite strikes 100 of 127 (rec) at a master of 0.8 (_apply_setup).
    return parts, 100.0 / 127.0 * extra.get("master_volume", 0.8)


def _unison_cents(count: int, detune: float) -> tuple[float, ...]:
    """The voices of a unison of `count` in cents, on the suite's curve (exponential, src/dsp/unison.zig)."""
    from ..analyzers.unison_voices import voices
    return tuple(v["cents"] for v in voices(count, detune, 0.0, 1))


def _held_with(rec_name: str, spec) -> tuple[str, bool]:
    """What the take knows of its held note that the measure of steps has to know: what sounds beside it, and whether
    the run leads a control under it (analyzers/off_course.py)."""
    put = {**spec.setup, **(spec.extra_setup or {})}
    others = isinstance(spec.note, (list, tuple)) or any(
        float(put.get(level, 0.0)) > 0.0 for level in ("osc2_level", "osc3_level", "sub_level", "noise_level"))
    voices = int(put.get("osc1_uni_count", 1)) > 1
    far = voices and float(put.get("osc1_uni_detune", 0.0)) > 30.0
    return ("others" if others or far else "voices" if voices else "",
            rec_name.startswith("osc_motion_") or rec_name == "osc_quantize_sweep")


def _build_context(rec_name: str, ref_signal: np.ndarray | None = None) -> dict:
    """Build analyzer context dict for a recording based on its group."""
    from .osc_test_registry import RECORDINGS
    spec = RECORDINGS.get(rec_name)
    if spec is None:
        return {}

    group = spec.group
    ctx = {}

    if group == "O1-Pitch":
        ctx["expected_hz"] = _note_to_freq(spec.note)
    elif group == "O2-SineTHD":
        ctx["expected_freq"] = _note_to_freq(spec.note)
    elif group == "O3-Aliasing":
        ctx["expected_freq"] = _note_to_freq(spec.note)
        ctx["budget_db"] = 65  # High tier default
    elif group == "O4-Drift":
        extra = spec.extra_setup or {}
        ctx["drift_enabled"] = extra.get("drift_amount", 0) > 0
        ctx["expected_hz"] = _note_to_freq(spec.note)
    elif group == "O5-DCOffset":
        pass  # no context needed
    elif group == "O6-Supersaw":
        ctx.update(_unison_of(spec))
    elif group == "O7-ClickFree":
        ctx["allow_periodic_spikes"] = True
        if "sweep" not in rec_name:
            # The glide has its own measure (analyzers/off_glide.off_glide) and is not judged by it yet: at a limit of the
            # levels of the wave's tables the engine itself steps.
            ctx["held_hz"] = _note_to_freq(spec.note)
            ctx["held_with"] = _held_with(rec_name, spec)
            ctx["held_how"] = "ends" if "noteoff" in rec_name else "begins"
            ctx["held_attack_s"] = (spec.extra_setup or {}).get("env_attack", ATTACK_S)
        if "sweep" not in rec_name:
            ctx["expected_freq"] = _note_to_freq(spec.note)
        if "noteoff" in rec_name:
            event_t = max(0.35, float(spec.dur) * 0.5)
            ctx["analysis_windows_s"] = ((max(0.0, event_t - 0.18), min(float(spec.dur), event_t + 0.22)),)
    elif group == "O8-NoiseFloor":
        pass  # no context needed
    elif group == "O9-WaveChar":
        ctx["expected_freq"] = _note_to_freq(spec.note)
        ctx["wave"] = rec_name.removeprefix("osc_char_")
    elif group == "O10-HardSync":
        ctx["master_freq"] = _note_to_freq(spec.note)
    elif group == "O23-EngineSwitch":
        ctx["expected_hz"] = _note_to_freq(spec.note)
    elif group == "O11-CrossMod":
        ctx.update(_cross_mod_of(spec))
    elif group == "O12-MultiOsc":
        ctx["mix_hz"] = _note_to_freq(spec.note)
        ctx["mix"], ctx["mix_gain"] = _mix_of(spec)
    elif group == "O13-Warp":
        # Load bypass recording as reference for spectral diff comparison
        ctx["warp_variant"] = rec_name.removeprefix("osc_warp_")
        ctx["expected_freq"] = _note_to_freq(spec.note)
        if rec_name == "osc_warp_dual_return_clean":
            ctx["return_to_clean"] = True
        if rec_name == "osc_warp_dual_alias_eco":
            ctx["alias_budget_db"] = 25.0
        if rec_name != "osc_warp_none":
            if ref_signal is not None and len(ref_signal) > 100:
                ctx["ref_signal"] = ref_signal
            else:
                ref_mono, _ = _load("osc_warp_none")
                if len(ref_mono) > 100:
                    ctx["ref_signal"] = ref_mono
    elif group in ("O15-Wavetable", "O15b-WTStability") and spec.wanted:
        ctx["hz"] = _note_to_freq(spec.note)
        ctx.update(spec.wanted)
    elif group == "O15c-WTShape":
        # Each test against its own reference recording (the sound without the fold, without the spread).
        ctx["expected_freq"] = _note_to_freq(spec.note)
        reference = WT_SHAPE_REFERENCES.get(rec_name)
        if reference is not None:
            if ref_signal is not None and len(ref_signal) > 100:
                ctx["ref_signal"] = ref_signal
            else:
                ref_mono, _ = _load(reference)
                if len(ref_mono) > 100:
                    ctx["ref_signal"] = ref_mono
    elif group == "O15d-WTAlias":
        ctx["expected_freq"] = _note_to_freq(spec.note)
    elif group == "O14-Unison":
        ctx.update(_unison_of(spec))
    elif group == "O16-FM":
        extra = spec.extra_setup or {}
        ctx["carrier_freq"] = _note_to_freq(spec.note)
        ctx["mod_ratio"] = extra.get("fm_ratio_1", 1.0)
        ctx["fm_pair"] = (spec.wanted or {}).get("fm_pair")
    elif group == "O17-Noise":
        extra = spec.extra_setup or {}
        color = extra.get("noise_color", 0)
        ctx["expected_slope"] = {0: 0, 1: -3, 2: -6}.get(color, 0)
        ctx["expect_decorrelated"] = bool(extra.get("noise_stereo"))
        if extra.get("noise_keytrack"):
            # The corner the noise is filtered at, against the same noise
            # without keytrack (#540: 16 times the note at the full amount).
            ctx["keytrack_corner_hz"] = 16.0 * float(extra["noise_keytrack"]) * _note_to_freq(spec.note)
            reference = _reference_of(rec_name, group)
            if ref_signal is not None and len(ref_signal) > 100:
                ctx["ref_signal"] = ref_signal
            elif reference is not None:
                ref_mono, _ = _load(reference)
                if len(ref_mono) > 100:
                    ctx["ref_signal"] = ref_mono
    elif group == "O18-SubOsc":
        extra = spec.extra_setup or {}
        octave_val = extra.get("sub_octave", 0)
        div = {0: 2, 1: 4, 2: 8}.get(octave_val, 2)
        ctx["expected_sub_freq"] = _note_to_freq(spec.note) / div
    elif group == "O19-Phase":
        if rec_name == "osc_phase_retrigger":
            ctx["compare_two_takes"] = True
            ctx["skip_health_check"] = True
            ctx["retrigger_windows_s"] = ((0.08, 0.28), (0.45, 0.65))
    elif group == "O20-Stereo":
        ctx["test_type"] = rec_name.removeprefix("osc_stereo_")
    elif group == "O21-Perf":
        ctx["perf_rec_name"] = rec_name
        ctx["allow_periodic_spikes"] = True
        ctx["expected_freq"] = _note_to_freq(spec.note)
        if rec_name == "osc_perf_denormal":
            ctx["denormal_check"] = True
        elif not isinstance(spec.note, list):  # sixteen pitches leave no middle between their partials
            ctx["held_hz"] = _note_to_freq(spec.note)
            ctx["held_with"] = _held_with(rec_name, spec)
    elif group == "O23-EngineSwitch":
        ctx["switch_time_s"] = float(spec.dur) * 0.5
    elif group == "O24-MPECombo":
        ctx.update(spec.wanted)
        reference = _reference_of(rec_name, group)
        if ref_signal is not None and len(ref_signal) > 100:
            ctx["ref_signal"] = ref_signal
        elif reference is not None:
            ref_mono, _ = _load(reference)
            if len(ref_mono) > 100:
                ctx["ref_signal"] = ref_mono
    elif group == "O26-BufSizeSens":
        ctx["allow_periodic_spikes"] = True
        ctx["expected_freq"] = _note_to_freq(spec.note)
        reference = _reference_of(rec_name, group)
        if reference is not None:
            if ref_signal is not None and len(ref_signal) > 100:
                ctx["ref_signal"] = ref_signal
            else:
                ref_mono, _ = _load(reference)
                if len(ref_mono) > 100:
                    ctx["ref_signal"] = ref_mono
    elif group == "O27-SampleRateSens":
        ctx["expected_freq"] = _note_to_freq(spec.note)
        # The take at 48 kHz, at its own rate; that take itself is the
        # reference (the analyzer fails the others without it).
        reference = _reference_of(rec_name, group)
        ctx["rate_reference"] = reference is None
        if reference is not None:
            ref_mono, ref_rate = _load(reference)
            if len(ref_mono) > 100:
                ctx["ref_signal"] = ref_mono
                ctx["ref_sr"] = ref_rate
    elif group == "O28-QuantizeMotion":
        if rec_name == "osc_quantize_click":
            ctx["held_hz"] = _note_to_freq(spec.note)
            ctx["held_with"] = _held_with(rec_name, spec)
            # The stairs of a period, as the engine counts them (src/dsp/warp.zig, quantize).
            ctx["held_stairs"] = 256.0 - 252.0 * float((spec.extra_setup or {})["osc1_warp1_amount"])
        ctx["ignore_onset_only"] = True
        ctx["allow_periodic_spikes"] = True
        ctx["expected_freq"] = _note_to_freq(spec.note)
    elif group == "O22-ChordPoly":
        ctx["ignore_onset_only"] = True
        ctx["allow_periodic_spikes"] = True
        ctx["band_spread_target_db"] = 13.0
        # Dense chord/unison patches need a slightly later sustain window so
        # the balance metric measures the settled spectrum, not the attack bloom.
        ctx["steady_skip_pct"] = 0.4
        if spec.steps and "voice_limit" in (spec.extra_setup or {}):
            ctx["voice_limit"] = int(spec.extra_setup["voice_limit"])
            ctx["attack_s"] = float(spec.extra_setup["env_attack"])
            ctx["strikes"] = [(at, key) for at, kind, key, *_ in spec.steps if kind == "on"]
            ctx["held_until"] = spec.dur
        elif rec_name == "osc_chord_legato":
            ctx["legato"] = [(at, key) for at, kind, key, *_ in spec.steps if kind == "on"]
        elif isinstance(spec.note, (list, tuple)):
            extra = spec.extra_setup or {}
            ctx["chord"] = list(spec.note)
            ctx["held_s"] = spec.dur
            # The fundamental of a saw of one voice at the suite's velocity (_mix_of) and the take's master.
            from ..analyzers.unison_voices import VOICE_PEAK
            ctx["note_level"] = VOICE_PEAK * 100.0 / 127.0 * extra.get("master_volume", 0.8) * 2.0 / np.pi
            ctx["voice_cents"] = _unison_cents(int(extra.get("osc1_uni_count", 1)), float(extra.get("osc1_uni_detune", 0.0)))
    elif group == "O29-MotionPWM":
        ctx["ignore_onset_only"] = True
        ctx["allow_periodic_spikes"] = True
        ctx["expected_freq"] = _note_to_freq(spec.note)
        ctx["motion_kind"] = "pwm"
    elif group == "O30-MotionWarp":
        ctx["ignore_onset_only"] = True
        ctx["allow_periodic_spikes"] = True
        ctx["expected_freq"] = _note_to_freq(spec.note)
        ctx["motion_kind"] = "warp"

    reference = _reference_of(rec_name, group)
    if reference is not None and group != "O27-SampleRateSens":  # (its analyzer says itself what is missing, and at which rate)
        ctx["reference"] = reference
    return ctx


# ══════════════════════════════════════════════════════════════
# PHASE 1: CAPTURE
# ══════════════════════════════════════════════════════════════

def _needs_runtime_setting(spec) -> bool:
    """A recording at a rate or period of its own (O26, O27)."""
    return any(key in (spec.extra_setup or {}) for key in RUNTIME_SETTINGS)


def _capture_all(adapter: TransportAdapter, use_ui: bool = False,
                 test_filter: set | None = None, name_prefix: str = "",
                 runtime_takes: bool | None = None) -> list[dict]:
    """Record all OSC test signals. Returns list of capture metadata.
    NO analysis — only param setup, note_on/off, record.

    `runtime_takes`: None records everything; False leaves out the
    recordings at a rate or period of their own (the UR22 session holds the
    device's rate and period, #538); True records only those, each with a
    UR22 take of its own.
    """
    from contextlib import nullcontext
    from .osc_test_registry import RECORDINGS
    from ..core.ur22 import Ur22Take

    from ..core.engine_info import engine_info
    active_sample_rate, active_period = _engine_runs_at(engine_info())
    if (active_sample_rate, active_period) != (SAMPLE_RATE, ENGINE_PERIOD):
        raise RuntimeError(f"engine runs at {active_sample_rate} Hz / {active_period} frames, "
                           f"not {SAMPLE_RATE} Hz / {ENGINE_PERIOD} frames")
    captures = []
    adapter.internal_mode = not use_ui

    if test_filter is not None:
        needed = expand_test_filter(test_filter)
    else:
        needed = set(RECORDINGS.keys())
    if runtime_takes is not None:
        needed = {n for n in needed if n in RECORDINGS and _needs_runtime_setting(RECORDINGS[n]) == runtime_takes}

    def set_user_table(spec):
        """The series of the take into the user's first key frame; for the import, as the UI reads it from a file."""
        series = spec.wanted["series"]
        if spec.name == "osc_wt_import":
            path = Path(WAV_DIR) / f"{name_prefix}{spec.name}_table.wav"
            path.parent.mkdir(parents=True, exist_ok=True)
            wav_import.write_wav(path, series)
            series = wav_import.read_as_the_ui_does(path)
            print(f"    {spec.name}: the table's file, {wav_import.read_by()}", flush=True)
        for n in range(wt_morph.USER_HARMONICS):
            adapter.set_param(wt_morph.USER_BASE + n, series[n] if n < len(series) else 0.0)
        # On the way through the window a value only waits until here; the table is built off the audio thread.
        adapter.flush_ui()
        time.sleep(0.5)

    def osc_setup(spec):
        """Full-state reset: filter OPEN + OSC params from spec."""
        adapter.silence()
        time.sleep(0.1)
        adapter.reset()
        time.sleep(0.2)
        # OSC from setup dict
        setup = spec.setup
        adapter.set_param("osc_engine", setup.get("osc", 1))
        adapter.set_param("osc2_engine", 0)
        adapter.set_param("osc3_engine", 0)
        adapter.set_param("osc_level", 1.0)
        adapter.set_param("osc1_detune", 0.0)
        adapter.set_param("osc1_octave", 0.0)
        adapter.set_param("osc2_level", 0.0)
        adapter.set_param("osc3_level", 0.0)
        adapter.set_param("osc1_pan", 0.0)
        adapter.set_param("osc2_pan", 0.0)
        adapter.set_param("osc3_pan", 0.0)
        adapter.set_param("osc2_detune", 0.0)
        adapter.set_param("osc3_detune", 0.0)
        adapter.set_param("osc2_octave", 0.0)
        adapter.set_param("osc3_octave", 0.0)
        adapter.set_param("osc1_phase_mode", 0)
        adapter.set_param("osc2_phase_mode", 0)
        adapter.set_param("osc3_phase_mode", 0)
        adapter.set_param("osc2_sync", 0)
        adapter.set_param("osc3_sync", 0)
        adapter.set_param("osc2_ring", 0)
        adapter.set_param("osc3_ring", 0)
        adapter.set_param("osc2_xmod_mode", 0)
        adapter.set_param("osc2_xmod_amount", 0.0)
        adapter.set_param("osc3_xmod_mode", 0)
        adapter.set_param("osc3_xmod_amount", 0.0)
        adapter.set_param("osc1_warp1_mode", 0)
        adapter.set_param("osc1_warp1_amount", 0.0)
        adapter.set_param("osc2_warp1_mode", 0)
        adapter.set_param("osc2_warp1_amount", 0.0)
        adapter.set_param("osc3_warp1_mode", 0)
        adapter.set_param("osc3_warp1_amount", 0.0)
        adapter.set_param("osc1_warp2_mode", 0)
        adapter.set_param("osc1_warp2_amount", 0.0)
        adapter.set_param("osc2_warp2_mode", 0)
        adapter.set_param("osc2_warp2_amount", 0.0)
        adapter.set_param("osc3_warp2_mode", 0)
        adapter.set_param("osc3_warp2_amount", 0.0)
        # What only one engine reads, and the window shows for that engine alone, is set where it plays. Elsewhere the reset has put it at its default.
        plays = played_engines(spec)
        if ENGINE_WT in plays:
            adapter.set_param("wt_frame_pos", 0.0)
            adapter.set_param("wt_table_spread", 0.0)
        if ENGINE_FM in plays:
            adapter.set_param("fm_ratio_1", 1.0)
            adapter.set_param("fm_ratio_2", 1.0)
            adapter.set_param("fm_ratio_3", 1.0)
            adapter.set_param("fm_level_1", 0.0)
            adapter.set_param("fm_level_2", 0.0)
            adapter.set_param("fm_level_3", 0.0)
            adapter.set_param("fm_feedback", 0.0)
            for row in range(3):
                for col in range(3):
                    adapter.set_param(f"fm_matrix_{row}{col}", 0.0)
        # Sub must default to OFF. Otherwise stale sub settings leak into
        # core oscillator tests and dominate pitch/THD at subharmonic ratios.
        adapter.set_param("sub_level", 0.0)
        adapter.set_param("sub_shape", 0)
        adapter.set_param("sub_octave", 0)
        # Noise feature params must be neutral unless a recording explicitly
        # enables them. Otherwise O17/O20 inherit stale stereo/color state.
        adapter.set_param("noise_color", 0)
        adapter.set_param("noise_stereo", 0.0)
        adapter.set_param("noise_keytrack", 0.0)
        adapter.set_param("drift_amount", 0.0)
        adapter.set_param("quality_tier", 0)
        # Master
        adapter.set_param("master_volume", 0.8)
        adapter.set_param("master_pan", 0.0)
        # Test groups run in sequence. Reset feature-state here so O10 sync/xmod/FM
        # does not leak into later recordings like O11 or O15.
        adapter.set_param("engine_switch_to", setup.get("osc", 1))
        # Filter out of the way for OSC tests: bypassed (ParamID 28,
        # 1 = the filters of every voice are out of the signal). The
        # cutoff is opened as well, for an engine that does not know the
        # switch: after a reset it is back at 1 kHz, and the whole suite
        # once measured through a 12 dB/oct lowpass that way.
        adapter.set_param(28, 1.0)
        adapter.set_param("filter_type", 0)
        adapter.set_param("filter_cutoff", 20000)
        adapter.set_param("filter_resonance", 0.0)
        adapter.set_param("filter_drive", 0.0)
        # FX stay off through their mix parameters, which the reset puts at 0.
        adapter.fx_bypass()
        # Envelope
        adapter.set_param("env_attack", ATTACK_S)
        adapter.set_param("env_decay", 0.1)
        adapter.set_param("env_sustain", 1.0)
        adapter.set_param("env_release", 0.05)
        # Default back to a mono single-voice OSC path unless a test overrides it.
        adapter.set_param("voice_limit", 0)
        adapter.set_param("osc1_uni_count", 1)
        adapter.set_param("osc1_uni_detune", 0.0)
        adapter.set_param("osc1_uni_spread", 0.0)
        adapter.set_param("osc1_uni_curve", 1)
        adapter.set_param("osc1_uni_phase", 0.0)
        adapter.set_param("osc1_uni_blend", 1.0)
        adapter.set_param("osc2_uni_count", 1)
        adapter.set_param("osc2_uni_detune", 0.0)
        adapter.set_param("osc2_uni_spread", 0.0)
        adapter.set_param("osc2_uni_curve", 1)
        adapter.set_param("osc2_uni_phase", 0.0)
        adapter.set_param("osc2_uni_blend", 1.0)
        adapter.set_param("osc3_uni_count", 1)
        adapter.set_param("osc3_uni_detune", 0.0)
        adapter.set_param("osc3_uni_spread", 0.0)
        adapter.set_param("osc3_uni_curve", 1)
        adapter.set_param("osc3_uni_phase", 0.0)
        adapter.set_param("osc3_uni_blend", 1.0)
        # LFO off
        adapter.set_param(51, 0.0)  # rate
        adapter.set_param(52, 0.0)  # depth
        # Extra setup (unison, warp, xmod, drift, etc.)
        if spec.extra_setup:
            for k, v in spec.extra_setup.items():
                if k in RUNTIME_SETTINGS or k in SET_DURING_THE_TAKE:
                    continue
                adapter.set_param(k, v)
        if "series" in (spec.wanted or {}):
            set_user_table(spec)
        time.sleep(0.2)

    def record_led(file_name, param_name, start_val, end_val, dur, steps):
        """Record `file_name` while the control goes its whole way."""
        import threading
        from ..core.ws import engine_param_values
        number = adapter.fixture[param_name]
        led_take.beside(WAV_DIR, file_name).unlink(missing_ok=True)
        rec_thread = threading.Thread(
            target=record_and_load,
            args=(adapter.ws_send, file_name, dur))
        began = time.monotonic()
        rec_thread.start()
        try:
            led = led_take.lead(lambda value: adapter.set_param(param_name, value),
                                lambda: engine_param_values([number], timeout=0.5).get(number),
                                start_val, end_val, dur, steps, began)
        finally:
            rec_thread.join()
        led_take.write(WAV_DIR, file_name, led)

    def rec_motion(name, param_name, start_val, end_val, note=60, dur=3.0, steps=led_take.STEPS):
        """Play note + sweep parameter during recording."""
        adapter.note_on(note, 100)
        time.sleep(0.3)
        file_name = f"{name_prefix}{name}"
        record_led(file_name, param_name, start_val, end_val, dur, steps)
        adapter.note_off(note)
        time.sleep(0.2)
        _write_capture_sr(file_name, active_sample_rate)

    def rec(name, note=60, dur=1.5, sync_note_on: bool = False):
        """Play note(s), record, stop."""
        file_name = f"{name_prefix}{name}"

        if sync_note_on:
            # Phase retrigger checks need note-on at a stable position inside the file.
            # Starting capture first avoids transport-start jitter between takes.
            import threading
            rec_thread = threading.Thread(
                target=record_and_load,
                args=(adapter.ws_send, file_name, dur))
            rec_thread.start()
            time.sleep(0.1)
            if isinstance(note, list):
                adapter.note_on_many(note, 100)
            else:
                adapter.note_on(note, 100)
            rec_thread.join()
        else:
            if isinstance(note, list):
                adapter.note_on_many(note, 100)
            else:
                adapter.note_on(note, 100)
            time.sleep(0.8)
            record_and_load(adapter.ws_send, file_name, dur)

        if isinstance(note, list):
            adapter.note_off_many(note)
        else:
            adapter.note_off(note)
        time.sleep(0.3)
        _write_capture_sr(file_name, active_sample_rate)
        captures.append({"name": name, "file_name": file_name, "sr": active_sample_rate})

    def rec_steps(spec):
        """Record, and play `spec.steps` against the start of the recording.

        A note the engine played more than 20 ms from its step (a take of notes
        in one message: 2 ms from its distance to the others), or a value sent
        that late, raises TakeTimingError with what was planned and what came:
        the take is made again (_take_on_time), it gets no score.
        """
        from ..core.checks import Rig
        from ..core.take_events import MOVED_S
        file_name = f"{name_prefix}{spec.name}"
        rig = Rig(adapter)
        rig.test = spec.name
        # Notes alone go out in one message, and their analyzers count from the onset. A course led from here or MIDI goes
        # out step by step beside them: there a note that came late says that the rest did not come evenly either. (A
        # course that the window leads by its own clock goes out with its notes: Rig.ride.)
        rig.moved_s = MOVED_S if notes_alone(spec) else 0.0
        sounding: list[int] = []
        if spec.tuning:
            adapter.ws_send(json.dumps({"cmd": "tuning_load", "factory": spec.tuning}))

        try:
            rig.record(file_name, spec.dur, lambda started: play_steps(rig, spec, started, sounding))
        finally:
            for key in sounding:
                adapter.note_off(key)
            if spec.tuning:
                adapter.ws_send(json.dumps({"cmd": "tuning_off"}))
        time.sleep(0.3)
        _write_capture_sr(file_name, active_sample_rate)
        captures.append({"name": spec.name, "file_name": file_name, "sr": active_sample_rate})

    def rec_retrigger(name, note=60, dur=1.5):
        """Record two fixed-phase note-ons in one file for retrigger comparison."""
        import threading

        file_name = f"{name_prefix}{name}"
        rec_thread = threading.Thread(
            target=record_and_load,
            args=(adapter.ws_send, file_name, dur))
        rec_thread.start()

        pre_roll = 0.1
        note_len = 0.25
        gap = 0.15

        time.sleep(pre_roll)
        adapter.note_on(note, 100)
        time.sleep(note_len)
        adapter.note_off(note)
        time.sleep(gap)
        adapter.note_on(note, 100)
        time.sleep(note_len)
        adapter.note_off(note)

        rec_thread.join()
        time.sleep(0.3)
        _write_capture_sr(file_name, active_sample_rate)
        captures.append({"name": name, "file_name": file_name, "sr": active_sample_rate})

    def rec_click(spec):
        """Capture the actual O7 event instead of a steady-state hold."""
        import threading

        file_name = f"{name_prefix}{spec.name}"
        note = spec.note[0] if isinstance(spec.note, list) else spec.note

        if "noteon" in spec.name:
            rec_thread = threading.Thread(
                target=record_and_load,
                args=(adapter.ws_send, file_name, spec.dur))
            rec_thread.start()
            time.sleep(0.1)
            adapter.note_on(note, 100)
            rec_thread.join()
            adapter.note_off(note)
        elif "noteoff" in spec.name:
            adapter.note_on(note, 100)
            time.sleep(0.35)
            rec_thread = threading.Thread(
                target=record_and_load,
                args=(adapter.ws_send, file_name, spec.dur))
            rec_thread.start()
            time.sleep(spec.dur * 0.5)
            adapter.note_off(note)
            rec_thread.join()
        else:
            adapter.note_on(note, 100)
            time.sleep(0.1)
            record_led(file_name, "osc1_detune", 0.0, 100.0, spec.dur, 48)  # the whole way of the parameter (param.zig)
            adapter.note_off(note)

        time.sleep(0.3)
        _write_capture_sr(file_name, active_sample_rate)
        captures.append({"name": spec.name, "file_name": file_name, "sr": active_sample_rate})

    def rec_engine_switch(spec):
        """Record a sustained note and switch osc1 engine mid-take.

        O23 measures the transient of the runtime engine change itself, not the
        note-on attack. Start the note before recording, let it settle, then
        switch to the target engine halfway through the take.
        """
        import threading

        switch_to = (spec.extra_setup or {}).get("engine_switch_to")
        if switch_to is None:
            rec(spec.name, note=spec.note, dur=spec.dur)
            return

        file_name = f"{name_prefix}{spec.name}"
        settle_s = 0.35
        switch_time_s = spec.dur * 0.5
        tail_s = max(0.0, spec.dur - switch_time_s)

        if isinstance(spec.note, list):
            adapter.note_on_many(spec.note, 100)
        else:
            adapter.note_on(spec.note, 100)
        time.sleep(settle_s)

        rec_thread = threading.Thread(
            target=record_and_load,
            args=(adapter.ws_send, file_name, spec.dur))
        rec_thread.start()

        time.sleep(switch_time_s)
        adapter.set_param("engine_switch_to", switch_to)
        time.sleep(tail_s)

        rec_thread.join()
        if isinstance(spec.note, list):
            adapter.note_off_many(spec.note)
        else:
            adapter.note_off(spec.note)
        time.sleep(0.3)
        _write_capture_sr(file_name, active_sample_rate)
        captures.append({"name": spec.name, "file_name": file_name, "sr": active_sample_rate})

    # Progress
    total_count = len(needed)
    total_dur = sum(RECORDINGS[n].expected_dur_s for n in needed if n in RECORDINGS)
    path_label = "UI" if use_ui else "Internal"
    print(f"\n  ═══ OSC CAPTURE ({path_label}) — {total_count} recordings ~{total_dur:.0f}s ═══")

    with open(_PROGRESS_LOG, "a") as f:
        f.write(f"═══ OSC {datetime.now().strftime('%H:%M:%S')} {total_count} recordings ~{total_dur:.0f}s ═══\n")

    cap_idx = [0]
    def record_one(sp, rn):
        """Play and record one recording the way its group needs."""
        # Motion-Tests: sweep warp amount 0→1 during recording
        if sp.steps:
            rec_steps(sp)
        elif rn.startswith("osc_motion_"):
            param = "osc1_warp1_amount"
            rec_motion(sp.name, param, 0.0, 1.0, note=sp.note, dur=sp.dur)
        elif rn == "osc_quantize_sweep":
            rec_motion(sp.name, "osc1_warp1_amount", 0.0, 1.0, note=sp.note, dur=sp.dur)
        elif rn == "osc_perf_denormal":
            # Denormal: play, release, wait, then record silence
            note = sp.note[0] if isinstance(sp.note, list) else sp.note
            adapter.note_on(note, 100)
            time.sleep(0.5)
            adapter.note_off(note)
            time.sleep(1.0)
            file_name = f"{name_prefix}{sp.name}"
            record_and_load(adapter.ws_send, file_name, sp.dur)
            _write_capture_sr(file_name, active_sample_rate)
            captures.append({"name": sp.name, "file_name": file_name, "sr": active_sample_rate})
        elif rn == "osc_phase_retrigger":
            rec_retrigger(sp.name, note=sp.note, dur=sp.dur)
        elif sp.group == "O7-ClickFree":
            rec_click(sp)
        elif sp.group == "O23-EngineSwitch":
            rec_engine_switch(sp)
        else:
            rec(sp.name, note=sp.note, dur=sp.dur, sync_note_on=(sp.group in ("O12-MultiOsc", "O19-Phase")))

    prev_group = [None]
    # The rates whose loop response this run has recorded (O27).
    responded: set[int] = set()

    # Process recordings in group order
    seen_groups = []
    for spec in RECORDINGS.values():
        if spec.group not in seen_groups:
            seen_groups.append(spec.group)

    for group in seen_groups:
        group_recs = takes_of_group(group, needed)
        if not group_recs:
            continue

        # MIDI Panic between groups (engine switch safety)
        if prev_group[0] is not None and prev_group[0] != group:
            adapter.silence()
            time.sleep(0.2)
        prev_group[0] = group

        for rn in group_recs:
            sp = RECORDINGS[rn]
            cap_idx[0] += 1
            if sp.not_built is not None:
                _plog(f"  CAP {cap_idx[0]}/{total_count} {rn} not run: {sp.not_built[0]}")
                continue
            _plog(f"  CAP {cap_idx[0]}/{total_count} {rn} ~{sp.expected_dur_s:.0f}s")
            target_sr = int((sp.extra_setup or {}).get("sample_rate", SAMPLE_RATE))
            if target_sr != active_sample_rate and _why_no_engine_restart():
                _plog(f"    {rn} not run at {target_sr} Hz: {_why_no_engine_restart()}")
                continue
            if target_sr != active_sample_rate:
                _plog(f"    Restart engine @ {target_sr}Hz")
                active_sample_rate = _restart_remote_engine(adapter, target_sr)
                active_period = _engine_runs_at(engine_info())[1]
                time.sleep(1.0 if use_ui else 0.3)
            target_period = int((sp.extra_setup or {}).get("buffer_size", ENGINE_PERIOD))
            if target_period != active_period:
                _plog(f"    Engine period → {target_period} frames")
                active_period = _set_engine_period(adapter, target_period)
                time.sleep(0.3)
            if runtime_takes and sp.group == "O27-SampleRateSens" and active_sample_rate not in responded:
                # The loop's frequency response at this rate, before O27's
                # first take at it: the converters answer each rate a little
                # differently, and O27 compares the loop's take with the
                # engine's at the same rate through it (ur22_response).
                import dataclasses
                cal_name = f"cal_resp_{active_sample_rate}"
                noise = dataclasses.replace(RECORDINGS["osc_noise_white"], name=cal_name, dur=RESPONSE_TAKE_S)
                _plog(f"    {cal_name}: white noise {RESPONSE_TAKE_S:.0f} s for the loop's response")
                osc_setup(noise)
                with Ur22Take(f"{name_prefix}{cal_name}", active_sample_rate, WAV_DIR):
                    rec(cal_name, note=noise.note, dur=noise.dur)
                responded.add(active_sample_rate)
            # The take starts once the engine runs at the recording's rate
            # and period; the UR22's capture takes both over (#538).
            take = Ur22Take(f"{name_prefix}{sp.name}", active_sample_rate, WAV_DIR) if runtime_takes else None

            def set_up_and_record(sp=sp, rn=rn, take=take):
                osc_setup(sp)
                with take if take is not None else nullcontext():
                    record_one(sp, rn)

            if not _take_on_time(adapter, sp.name, f"{name_prefix}{sp.name}", set_up_and_record):
                continue
            if take is not None:
                setup = take.setup
                _plog(f"    UR22 take: {setup.get('rate')} Hz, period {setup.get('period_size')}, "
                      f"buffer {setup.get('buffer_size')}, {take.overruns} overrun(s)")
                if setup.get("period_size") != active_period:
                    raise RuntimeError(f"UR22 take {sp.name} ran with a period of {setup.get('period_size')}, "
                                       f"the engine with {active_period}")

            # O21-Perf: measure CPU timing via separate WS connection
            if sp.group == "O21-Perf" and rn != "osc_perf_denormal":
                cpu_file = WAV_DIR / f"{name_prefix}{rn}_cpu.json"
                # A failed reading leaves no figure of an earlier run behind.
                cpu_file.unlink(missing_ok=True)
                try:
                    from ..core.ws import ws_connect as _ws_c, read_cpu_timing
                    import json as _json
                    _ws_cpu = _ws_c()
                    try:
                        cpu = read_cpu_timing(_ws_cpu, n_frames=10, timeout=1.5)
                    finally:
                        _ws_cpu.close()
                    with open(cpu_file, "w") as _f:
                        _json.dump(cpu, _f)
                    _plog(f"    CPU load={cpu.get('cpu_load_avg', 0):.1%} (latency {cpu.get('latency_ms_avg', 0):.2f} ms)")
                except Exception as _e:
                    _plog(f"    CPU timing failed: {_e}")

    if active_sample_rate != SAMPLE_RATE:
        _plog(f"  RESTORE engine @ {SAMPLE_RATE}Hz")
        active_sample_rate = _restart_remote_engine(adapter, SAMPLE_RATE)
        active_period = _engine_runs_at(engine_info())[1]
    if active_period != ENGINE_PERIOD:
        _plog(f"  RESTORE engine period {ENGINE_PERIOD} frames")
        _set_engine_period(adapter, ENGINE_PERIOD)
        time.sleep(1.0 if use_ui else 0.3)

    return captures


# ══════════════════════════════════════════════════════════════
# PHASE 2a: ANALYZE INTERNAL
# ══════════════════════════════════════════════════════════════

def _analyze_all(captures: list[dict], calibration: dict,
                 test_filter: set | None = None) -> list[dict]:
    """Analyze all OSC recordings. Engine must be idle."""
    from ..analyzers.objective import audio_health_check
    from ..core.reading import TARGET, not_built
    from .osc_analyzers import analyze_osc_recording
    from .osc_test_registry import RECORDINGS, AGGREGATES

    results = []
    if test_filter is not None:
        needed = expand_test_filter(test_filter)
    else:
        needed = set(RECORDINGS.keys())

    ana_idx = [0]
    total = len(needed)

    for rec_name in sorted(needed):
        if rec_name not in RECORDINGS:
            continue
        spec = RECORDINGS[rec_name]
        ana_idx[0] += 1
        _plog(f"  ANA {ana_idx[0]}/{total} {rec_name}")
        if spec.not_built is not None:
            agg = AGGREGATES.get(spec.group)
            results.append({**not_built(rec_name, agg.gate if agg else "quality", *spec.not_built),
                            "group": spec.group, "suite": "oscillators"})
            continue

        # Load recording (stereo for unison/stereo/noise-stereo analysis)
        use_stereo = (
            spec.group in ("O6-Supersaw", "O14-Unison", "O20-Stereo")
            or rec_name in ("osc_noise_stereo", "osc_phase_retrigger")
        )
        mono, s = _load(rec_name, stereo=use_stereo)
        if (mono.ndim == 1 and len(mono) < 100) or (mono.ndim == 2 and mono.shape[0] < 100):
            results.append(failure_result(rec_name, spec.group, "no recording found"))
            continue

        if rec_name in LED_TAKES and (why := led_take.why_not_whole(WAV_DIR, window_takes.file_name(rec_name), len(mono) / s)):
            results.append(failure_result(rec_name, spec.group, why))
            continue

        ctx = _build_context(rec_name)
        if "motion_kind" in ctx:
            ctx["sent_s"] = led_take.sent_s(WAV_DIR, window_takes.file_name(rec_name))
        if "held_hz" in ctx:
            ctx["held_sides"], _ = _load(rec_name, stereo=True)

        # Health check (one side at a time)
        if ctx.get("skip_health_check"):
            checks = [{"is_finite": True, "clipped": False}]
        else:
            # Both sides of a stereo take: the right one was never looked at.
            checks = [audio_health_check(side, s, rec_name) for side in (mono.T if mono.ndim == 2 else [mono])]
        # (Both findings were read where the health check does not keep
        # them: a recording with NaN or with clipping was never marked.)
        if not all(is_finite(health) for health in checks):
            issues = [issue for health in checks for issue in health.get("issues", [])]
            results.append(failure_result(rec_name, spec.group, f"HEALTH FAIL: {issues}"))
            continue

        # Analyze with context
        m = analyze_osc_recording(rec_name, mono, s, spec.group, **ctx)

        score = m.get("score", 0)
        detail = m.get("detail", "")
        if notes_alone(spec):
            at, _, key, *_ = spec.steps[0]
            detail += take_events.began(WAV_DIR, window_takes.file_name(rec_name), take_events.Planned("note_on", key, at))

        # Health penalty
        if any(is_clipped(health) for health in checks):
            score = min(score, 5)
            detail += " [CLIP]"

        # Gate from AGGREGATES
        agg = AGGREGATES.get(spec.group)
        is_baseline = spec.role == "baseline"
        gate = "digital" if is_baseline else (agg.gate if agg else "quality")

        results.append({
            "name": rec_name,
            "group": spec.group,
            "objective_score": score,
            # The target of every test is 9; 8, the functional pass, was enough here.
            "passed": True if is_baseline else score >= TARGET,
            "informational": is_baseline,
            "detail": detail,
            "suite": "oscillators",
            "gate": gate,
            **{k: v for k, v in m.items() if k not in ("score", "detail")},
        })

    return results


# ══════════════════════════════════════════════════════════════
# PHASE 2b: UR22 SCORING
# ══════════════════════════════════════════════════════════════

def _add_ur22_scores(results: list[dict], calibration: dict) -> None:
    """Analyze UR22 analog recordings with the SAME analyzers as Internal."""
    from ..core.calibrate import recalibrate_ur22
    from ..core.capture import calibration_offsets_db, load_ur22_segment
    from .osc_analyzers import analyze_osc_recording
    from .osc_test_registry import RECORDINGS

    # The loopback is stereo and its two inputs have different gains (about
    # 3 dB apart). Stereo analyses need both channels at the level the engine
    # sent them; fed with the mono mix they reported "width=0.00, corr=1.000"
    # for every unison, supersaw and stereo test.
    try:
        recalibrate_ur22(calibration)
    except Exception:
        pass
    offsets = calibration_offsets_db(calibration)
    gain_l = 10.0 ** (-offsets[0] / 20.0) if offsets else 1.0
    gain_r = 10.0 ** (-offsets[1] / 20.0) if offsets else 1.0

    recording_map = get_result_recording_map()
    all_recording_names = set()
    for recs in recording_map.values():
        all_recording_names.update(recs)
    ur22_scored = 0
    responses: dict[int, dict | None] = {}

    for r in results:
        rec_name = r.get("name", "")
        # For atomic results, the recording IS the result
        recordings = [rec_name] if rec_name in RECORDINGS else []
        if not recordings or r.get("not_run"):
            r["ur22_score"] = None
            r["ur22_detail"] = "not run" if r.get("not_run") else "no recording"
            continue

        ur22_scores = []
        ur22_details = []
        open_reasons = []
        for rn in recordings:
            seg = load_ur22_segment(rn, SAMPLE_RATE, calibration)
            if seg is None:
                continue
            left, right, seg_sr = seg
            # At the level the engine sent, like the stereo signal below. The
            # mono mix went in 5.9 dB below it, and an analyzer that counts
            # lines above a level found 3 of 5 sidebands of osc_xmod_pm_oct
            # on the loopback where it found 5 in the engine's capture of the
            # same spectrum (#470).
            mono = ((left * gain_l + right * gain_r) * 0.5).astype(np.float32)
            if len(mono) < 100:
                continue

            if rn in LED_TAKES and (why := led_take.why_not_whole(WAV_DIR, rn, len(mono) / seg_sr)):
                open_reasons.append(why)
                continue

            group = RECORDINGS[rn].group if rn in RECORDINGS else ""
            # Same choice as the internal analysis (see _analyze_recordings).
            use_stereo = (
                group in ("O6-Supersaw", "O14-Unison", "O20-Stereo")
                or rn in ("osc_noise_stereo", "osc_phase_retrigger")
            )
            signal = np.stack([left * gain_l, right * gain_r], axis=1).astype(np.float32) if use_stereo else mono
            ctx = _build_context(rn)
            if "motion_kind" in ctx:
                ctx["sent_s"] = led_take.sent_s(WAV_DIR, rn)
            # An analyzer with a limit for each path takes the loop's here.
            ctx["path"] = "ur22"
            if "chord" in ctx:
                # The levels of the notes without the response of the loop.
                ctx["engine_signal"], _ = _load(rn)
            if "held_hz" in ctx:
                ctx["held_sides"] = np.stack([left * gain_l, right * gain_r], axis=1).astype(np.float32)
            if "held_stairs" in ctx or ctx.get("held_how"):
                # No converter keeps the edges of the stairs, and the loop bends the curve of an attack and a release: the copy is held
                # to the capture of the same take.
                ctx["held_capture"], own_sr = _load(rn, stereo=True)
                if len(ctx["held_capture"]) <= 100 or own_sr != seg_sr:
                    open_reasons.append("not measured: no capture of the engine to hold the copy to")
                    continue
            if "mix" in ctx:
                # What the loop makes of a lone saw, against the engine's.
                alone = load_ur22_segment("osc_mix_1osc", SAMPLE_RATE, calibration)
                if alone is not None:
                    ctx["loop_saw"] = ((alone[0] * gain_l + alone[1] * gain_r) * 0.5, _load("osc_mix_1osc")[0])
            ur22_reference = _reference_of(rn, group)
            if group == "O27-SampleRateSens":
                # Not the loop's take at 48 kHz: that compares the
                # converters' response at two rates (0.15 dB at 2 kHz),
                # not the synth's. The engine's own take at
                # this rate, and the loop's response at it.
                ur22_reference = None
                own, own_sr = _load(rn)
                if len(own) > 100:
                    ctx["ref_signal"] = own
                    ctx["ref_sr"] = own_sr
                ctx["loop_response"] = _loop_response(seg_sr, calibration, gain_l, gain_r, responses)
            if ur22_reference is not None:
                # The take over the loop or none: what _build_context put there is the engine's own.
                ctx.pop("ref_signal", None)
                ctx.pop("ref_sr", None)
                ref_seg = load_ur22_segment(ur22_reference, SAMPLE_RATE, calibration)
                if ref_seg is not None:
                    ref_l, ref_r, _ = ref_seg
                    ref_mono = ((ref_l * gain_l + ref_r * gain_r) * 0.5).astype(np.float32)
                    if len(ref_mono) > 100:
                        ctx["ref_signal"] = ref_mono
                        ctx["ref_sr"] = SAMPLE_RATE
            # A take of its own runs at the recording's rate (O27, #538).
            m = analyze_osc_recording(rn, signal, seg_sr, group, **ctx)
            if group == "O27-SampleRateSens" and m.get("rate_harmonic_diff_db", 0.0) is None and not m.get("rate_error"):
                # Not compared: no score, so that nothing reads it as passed
                # (Gate D counts it as not held, with this reason).
                open_reasons.append(m["detail"])
                continue
            if group == "O9-WaveChar":
                r["ur22_wave"] = {k: m[k] for k in WAVE_FEATURES if k in m}
            ur22_scores.append(m["score"])
            ur22_details.append(m["detail"])

        if ur22_scores:
            r["ur22_score"] = ur22_scores[0] if len(ur22_scores) == 1 else round(float(np.min(ur22_scores)), 1)
            r["ur22_detail"] = ur22_details[0] if len(ur22_details) == 1 else f"avg={np.mean(ur22_scores):.1f}"
            ur22_scored += 1
        elif open_reasons:
            r["ur22_score"] = None
            r["ur22_detail"] = open_reasons[0]
            ur22_scored += 1
        else:
            r["ur22_score"] = None
            r["ur22_detail"] = "no UR22 segments"

    print(f"  UR22 scoring: {ur22_scored}/{len(results)} OSC tests with analog data")
    for rate, resp in sorted(responses.items()):
        from ..core.ur22_response import summary
        print(f"  UR22 response {summary(resp) if resp else f'{rate} Hz: not measured'}")
    calibration["ur22_response"] = {str(k): v for k, v in responses.items() if v}


# Seconds of white noise for the loop's response at a rate: 3 s give 34
# Welch segments (0.17 s, half over each other) at every rate.
RESPONSE_TAKE_S = 3.0


def _loop_response(rate: int, calibration: dict, gain_l: float, gain_r: float,
                   cache: dict) -> dict | None:
    """The loop's response at `rate` from this run's `cal_resp_<rate>`, for the mono mix the analysis uses.

    None when the run recorded none (no UR22 take, or the suite ran
    without O27's rates): the comparison is then OFFEN (UR22), not judged.
    """
    if rate in cache:
        return cache[rate]
    from ..core.capture import load_ur22_segment
    from ..core.ur22_response import measure
    name = f"cal_resp_{rate}"
    cache[rate] = None
    seg = load_ur22_segment(name, SAMPLE_RATE, calibration)
    sent, sent_sr = _load(name)
    if seg is None or len(sent) < 100 or sent_sr != rate:
        return None
    left, right, seg_sr = seg
    if seg_sr != rate:
        return None
    received = (left * gain_l + right * gain_r) * 0.5
    try:
        cache[rate] = measure(sent, received, rate)
    except ValueError as e:
        _plog(f"  UR22 response at {rate} Hz: {e}")
    return cache[rate]


# ══════════════════════════════════════════════════════════════
# PHASE 2c: UI SCORING
# ══════════════════════════════════════════════════════════════

def _add_ui_scores(results: list[dict], calibration: dict,
                   test_filter: set | None = None) -> None:
    """Each recording's score through the window from the same analysis as its internal one."""
    from .osc_test_registry import RECORDINGS

    def recordings_of(rec_name: str) -> list[str]:
        reference = _reference_of(rec_name, RECORDINGS[rec_name].group) if rec_name in RECORDINGS else None
        return [rec_name] if reference is None else [rec_name, reference]

    def sides(file_name: str):
        both, _ = _load(file_name, stereo=True)
        return (both[:, 0], both[:, 1]) if both.ndim == 2 and len(both) >= 100 else None

    through = window_takes.judge(results, recordings_of, sides,
                                 lambda only: _analyze_all([], calibration, test_filter=only or test_filter))
    for r in results:
        # The waves are told apart later, and scored by it: not one that is no recording of the window.
        if r.get("group") == "O9-WaveChar" and r["name"] in through:
            r["ui_wave"] = {k: through[r["name"]][k] for k in WAVE_FEATURES if k in through[r["name"]]}


# ══════════════════════════════════════════════════════════════
# AGGREGATE ATOMIC → GROUP-LEVEL RESULTS
# ══════════════════════════════════════════════════════════════

# What two waves are told apart by (O9): each path's takes against that path's.
WAVE_FEATURES = ("centroid_hz", "flatness", "odd_even_db", "h2_h1_db", "h3_h1_db", "char_score")


def _wave_distance(a: dict, b: dict) -> float:
    """How far two waves lie from each other by the feature they differ most in; from 1.0 on they are two waves."""
    log_cent = abs(np.log2(max(a.get("centroid_hz", 1.0), 1.0) / max(b.get("centroid_hz", 1.0), 1.0)))
    log_flat = abs(np.log10(max(a.get("flatness", 1e-12), 1e-12) / max(b.get("flatness", 1e-12), 1e-12)))
    odd_even = abs(float(a.get("odd_even_db", 0.0)) - float(b.get("odd_even_db", 0.0))) / 20.0
    h2_h1 = abs(float(a.get("h2_h1_db", 0.0)) - float(b.get("h2_h1_db", 0.0))) / 12.0
    h3_h1 = abs(float(a.get("h3_h1_db", 0.0)) - float(b.get("h3_h1_db", 0.0))) / 10.0
    return float(max(log_cent / 0.35, log_flat / 0.25, odd_even, h2_h1, h3_h1))


def _distinct_score(d: float) -> int:
    return 9 if d >= 1.0 else 8 if d >= 0.7 else 5


def _judge_waves_by_distance(atomics: list[dict], path: str) -> None:
    """A wave without a series of its own (phase distortion) is judged over `path` ("ur22", "ui") as it is in the
    engine's capture, by how far it lies from the nearest other wave of the same path; and it has to be the wave of
    its own capture: nearer to it than to any other's, and by less than what makes two waves. Far from the others
    is a hum too."""
    from ..core.reading import TARGET
    taken = [(r, r[f"{path}_wave"]) for r in atomics if r.get(f"{path}_wave")]
    for r, features in taken:
        others = [(_wave_distance(features, other), q["name"]) for q, other in taken if q is not r]
        if features.get("char_score", 0) is not None or not others:
            continue
        d, name = min(others)
        score, detail = _distinct_score(d), f"nearest other wave {name} d={d:.2f} (9 from 1.0)"
        if "centroid_hz" not in r:
            score, detail = 0, "no capture of the engine to hold it against"
        else:
            captures = [(_wave_distance(features, q), q["name"]) for q in atomics if "centroid_hz" in q]
            own = _wave_distance(features, r)
            near, whose = min(captures)
            detail += f", its own capture d={own:.2f} (under 1.0)"
            if own >= 1.0 or near < own:
                score, detail = min(score, 5), f"{detail}: another wave than the capture, nearest to {whose}"
        r[f"{path}_score"] = score
        if path == "ui":
            r["ui_passed"] = score >= TARGET
        r[f"{path}_detail"] = f"{r.get(f'{path}_detail', '')} | {detail}"


def _aggregate_to_groups(atomic_results: list[dict], aggregates: dict) -> list[dict]:
    """Aggregate per-recording atomic results into group-level results.

    HTML report_html_v2 matches result['name'] against tests_catalog.yaml IDs.
    Catalog has group IDs like 'O1-Pitch', not atomic names like 'osc_pitch_saw_A4'.
    This function creates ONE result per group with aggregated scores.
    """
    from collections import defaultdict

    # Group atomic results by their 'group' field
    by_group = defaultdict(list)
    for r in atomic_results:
        g = r.get("group")
        if g:
            by_group[g].append(r)

    group_results = []
    for group_name, atomics in by_group.items():
        agg = aggregates.get(group_name)
        if not agg:
            continue

        # Exclude baseline recordings from group scoring (they are references, not features)
        from .osc_test_registry import RECORDINGS as _RECS
        scoring_atomics = [r for r in atomics if _RECS.get(r["name"], None) is None or _RECS[r["name"]].role != "baseline"]
        if not scoring_atomics:
            scoring_atomics = atomics  # fallback if all are baselines
        # What the engine does not do yet decides nothing, in its group
        # either; a group of nothing else is itself not run.
        waiting = [r for r in scoring_atomics if r.get("not_run")]
        scoring_atomics = [r for r in scoring_atomics if not r.get("not_run")]
        if waiting and not scoring_atomics:
            group_results.append({
                "name": group_name, "gate": agg.gate, "suite": "oscillators", "informational": True,
                "not_run": waiting[0]["not_run"], "objective_score": 0.0, "passed": False,
                "detail": f"NOT RUN: {waiting[0]['not_run']}", "ur22_score": None, "ui_score": None,
            })
            continue

        if group_name == "O9-WaveChar":
            for path in ("ur22", "ui"):
                _judge_waves_by_distance(scoring_atomics, path)
        int_scores = [r["objective_score"] for r in scoring_atomics if "objective_score" in r]
        ur22_scores = [r["ur22_score"] for r in scoring_atomics if r.get("ur22_score") is not None]
        ui_scores = [r["ui_score"] for r in scoring_atomics if r.get("ui_score") is not None]
        closest_pair = None
        if group_name == "O9-WaveChar" and len(scoring_atomics) >= 2:
            closest_score = float("inf")
            nearest = {r["name"]: float("inf") for r in scoring_atomics}
            for i, a in enumerate(scoring_atomics):
                for b in scoring_atomics[i + 1:]:
                    pair_score = _wave_distance(a, b)
                    nearest[a["name"]] = min(nearest[a["name"]], float(pair_score))
                    nearest[b["name"]] = min(nearest[b["name"]], float(pair_score))
                    if pair_score < closest_score:
                        closest_score = float(pair_score)
                        closest_pair = (a["name"], b["name"], pair_score)

            from ..core.reading import TARGET

            # A wave without a series of its own (phase distortion) is judged
            # by how far it lies from the nearest other wave.
            for r in scoring_atomics:
                if r.get("char_score", 0) is None:
                    d = nearest[r["name"]]
                    r["objective_score"] = _distinct_score(d)
                    r["internal_score"] = r["objective_score"]
                    r["passed"] = r["objective_score"] >= TARGET
                    r["detail"] = f"{r.get('detail', '')} | nearest other wave d={d:.2f} (9 from 1.0)"
            int_scores = [r["objective_score"] for r in scoring_atomics if "objective_score" in r]
            # The group: its waves apart from one another, and each as its series has it.
            group_score = min(_distinct_score(closest_score), round(float(np.min(int_scores)), 1))
        else:
            # The group is as good as its worst take. Not rounded to a whole
            # number: 8.6 is no 9.
            group_score = round(float(np.min(int_scores)), 1) if int_scores else 0
        all_passed = all(r.get("passed", False) for r in scoring_atomics)

        # Build detail string: list each atomic score
        detail_parts = []
        for r in atomics:
            s = r.get("objective_score", 0)
            status = "OK" if r.get("passed") else "FAIL"
            detail_parts.append(f"{r['name']}={s}")
        detail = f"{len(atomics)} tests: " + ", ".join(detail_parts)
        if group_name == "O9-WaveChar" and closest_pair is not None:
            detail += f" | closest={closest_pair[0]}~{closest_pair[1]} d={closest_pair[2]:.2f}"

        gr = {
            "name": group_name,
            "objective_score": group_score,
            "passed": all_passed,
            "detail": detail,
            "suite": "oscillators",
            "gate": agg.gate,
            "quality_target": 9,
            "target_met": group_score >= 9,
            "iteration_required": group_score < 9,
        }

        # Internal score = same as objective for group
        gr["internal_score"] = group_score
        gr["internal_detail"] = detail

        # UR22 aggregated
        if ur22_scores:
            gr["ur22_score"] = round(float(np.min(ur22_scores)), 1)
            ur22_parts = [f"{r['name']}={r.get('ur22_score', '?')}" for r in atomics if r.get("ur22_score") is not None]
            gr["ur22_detail"] = ", ".join(ur22_parts)
        else:
            gr["ur22_score"] = None
            gr["ur22_detail"] = "no UR22 data"

        # UI aggregated: a take that is not there leaves the group without a verdict, not to its other takes.
        no_take = [r["name"] for r in scoring_atomics if r.get("ui_score") is None and r.get("ui_passed") is False]
        if no_take:
            gr["ui_score"] = None
            gr["ui_passed"] = False
            gr["ui_detail"] = f"no recording through the window for: {', '.join(no_take)}"
        elif ui_scores:
            gr["ui_score"] = round(float(np.min(ui_scores)), 1)
            gr["ui_passed"] = all(r.get("ui_passed", True) for r in scoring_atomics)
            ui_parts = [f"{r['name']}={r.get('ui_score', '?')}" for r in atomics if r.get("ui_score") is not None]
            gr["ui_detail"] = ", ".join(ui_parts)
        else:
            gr["ui_score"] = None
            gr["ui_detail"] = "no UI data"

        group_results.append(gr)

    return group_results


# ══════════════════════════════════════════════════════════════
# MAIN ENTRY POINT
# ══════════════════════════════════════════════════════════════

def run_oscillator_suite(adapter: TransportAdapter, calibration: dict,
                         use_ui: bool = False, test_filter: set | None = None) -> list[dict]:
    """3-path OSC suite: INT capture, UR22 parallel, then UI capture separate.

    Phase 1a: Internal capture + UR22 parallel
    Phase 1b: UI capture (if use_ui=True)
    Phase 2a: Internal analysis → INT scores
    Phase 2b: UR22 analysis → ur22_score
    Phase 2c: UI analysis → ui_score
    """
    from .osc_test_registry import AGGREGATES

    # ── PREFLIGHT: All 3 paths must be ready ──
    # Memory rule: "IMMER 3 Pfade" — tests must NEVER start if any path is down
    preflight_ok = True
    preflight_errors = []

    # 1. Engine WS reachable? (the one measured: WORLDSYNTH_WS_HOST/PORT)
    from ..core.ws import WS_HOST as _ws_host, WS_PORT as _ws_port
    try:
        import socket as _sock
        _s = _sock.socket(_sock.AF_INET, _sock.SOCK_STREAM)
        _s.settimeout(3)
        _s.connect((_ws_host, _ws_port))
        _s.close()
    except Exception as e:
        preflight_errors.append(f"Engine WS {_ws_host}:{_ws_port} not reachable: {e}")
        preflight_ok = False

    # 2. UR22 device available? Only for a run with a UR22 session: one of
    # the internal path alone has none (--path internal, #536).
    # Run locally only when the suite itself runs on the appliance.
    # Otherwise ask the appliance over SSH, same deployment model as core.ur22.
    from ..core.ur22 import get_ur22_start_time as _ur22_started
    try:
        if _ur22_started() is None:
            raise LookupError("no UR22 session")
        import subprocess as _sp2
        from pathlib import Path as _Path
        from ..core.site import appliance_command as _appliance_command
        _arecord_cmd = _appliance_command("arecord -l")
        _arecord = _sp2.run(
            _arecord_cmd,
            capture_output=True, text=True, timeout=5)
        if _arecord.returncode != 0 or "UR22" not in _arecord.stdout:
            preflight_errors.append("UR22 device not found on appliance (arecord -l)")
            preflight_ok = False
    except LookupError:
        print("  UR22: no session in this run, the internal path only")
    except Exception as e:
        preflight_errors.append(f"UR22 check failed: {e}")
        preflight_ok = False

    # 3. UI client available? (only if use_ui=True)
    if use_ui:
        if adapter.client is None:
            preflight_errors.append("UI client not connected (TestHarness not responding)")
            preflight_ok = False

    if not preflight_ok:
        print(f"\n  ╔══════════════════════════════════════════════════════════╗")
        print(f"  ║  PREFLIGHT FAILED — OSC tests will NOT start            ║")
        print(f"  ╚══════════════════════════════════════════════════════════╝")
        for err in preflight_errors:
            print(f"  !! {err}")
        print(f"\n  All 3 paths (INT + UR22 + UI) must be ready before tests start.")
        print(f"  Fix the issues above and try again.")
        raise RuntimeError(f"OSC preflight failed: {'; '.join(preflight_errors)}")

    # ── Disk space check ──
    try:
        import subprocess as _sp
        from ..core.site import appliance_command as _appliance_command
        from ..core.site import ears_dir as _ears_dir
        _df = _sp.run(_appliance_command(f"df --output=avail {_ears_dir()}/ | tail -1"),
                      capture_output=True, text=True, timeout=5)
        _avail_kb = int(_df.stdout.strip()) if _df.returncode == 0 else 999999999
        _avail_gb = _avail_kb / (1024 * 1024)
        if _avail_gb < 1.0:
            raise RuntimeError(f"Appliance disk too full: {_avail_gb:.1f}GB free")
        print(f"  Appliance disk: {_avail_gb:.1f}GB free")
    except RuntimeError:
        raise
    except Exception:
        pass

    # ── Phase 1a: INT Capture + UR22 parallel ──
    # The UR22 session holds the device's rate and period for the playback
    # too (#538): the recordings at a rate or period of their own follow
    # after it, each with a UR22 take of its own.
    from ..core.ur22 import get_ur22_start_time
    # The rerun through the window keeps the direct recordings of the first pass: its scores of them are not read.
    window_only = use_ui and getattr(adapter, "window_only", False)
    ur22_session_on = get_ur22_start_time() is not None and not window_only
    captures = []
    if not window_only:
        print(f"\n  ═══ PHASE 1a: OSC CAPTURE (Internal + UR22 parallel) ═══")
        captures = _capture_all(adapter, use_ui=False, test_filter=test_filter,
                                runtime_takes=False if ur22_session_on else None)

    # UR22 stop + SCP
    try:
        from ..core.ur22 import ur22_capture_stop
        if ur22_session_on:
            ur22_capture_stop()
            from ..core.calibrate import recalibrate_ur22
            recalibrate_ur22(calibration)
    except Exception as e:
        print(f"  UR22 stop: {e}")

    if ur22_session_on:
        print(f"\n  ═══ PHASE 1a': OSC CAPTURE at other rates and periods (Internal + a UR22 take each) ═══")
        captures += _capture_all(adapter, use_ui=False, test_filter=test_filter, runtime_takes=True)

    # ── Engine Reset ──
    adapter.silence()
    time.sleep(0.5)
    try:
        adapter.set_param("osc_engine", 1)
        adapter.set_param("osc_level", 0.0)
        adapter.set_param("osc2_level", 0.0)
        adapter.set_param("osc3_level", 0.0)
        adapter.set_param("filter_type", 0)
        adapter.set_param("filter_cutoff", 5000)
        adapter.set_param("filter_resonance", 0)
        adapter.set_param("master_volume", 0.8)
    except Exception as e:
        print(f"  Engine reset: {e}")
    time.sleep(2.0)
    print(f"  Engine reset between phases: OK")

    # ── Phase 1b: UI Capture ──
    ui_captures = []
    if use_ui and adapter.client is not None:
        print(f"\n  ═══ PHASE 1b: OSC CAPTURE (UI — separate run) ═══")
        ui_captures = _capture_all(adapter, use_ui=True, test_filter=test_filter, name_prefix="ui_")

    # Ensure idle
    adapter.silence()
    time.sleep(1.0)
    print(f"\n  Engine idle. Starting OSC analysis...\n")

    # ── Phase 2a: Analyze INT ──
    results = _analyze_all(captures, calibration, test_filter=test_filter)

    # Set internal_detail
    for r in results:
        if isinstance(r, dict):
            r.setdefault("internal_score", r.get("objective_score"))
            r.setdefault("internal_detail", r.get("detail", ""))

    # ── Phase 2b: UR22 ──
    try:
        from ..core.path_scoring import fail_silent_copies
        from ..core.ur22 import get_ur22_start_time
        if get_ur22_start_time() is not None and not window_only:
            _add_ur22_scores(results, calibration)
            fail_silent_copies(results, {}, calibration)  # every result here is one recording
    except Exception as e:
        import traceback
        print(f"  UR22 scoring: {e}")
        traceback.print_exc()

    # ── Phase 2c: UI ──
    if ui_captures:
        _add_ui_scores(results, calibration, test_filter=test_filter)

    # ── Aggregate atomic results → group-level results ──
    # HTML report matches against catalog group IDs (O1-Pitch, O2-SineTHD, etc.)
    # Atomic results (osc_pitch_saw_A4) stay for the bottom detail section.
    group_results = _aggregate_to_groups(results, AGGREGATES)
    results = results + group_results

    # ── Gate Summary (on group-level results only) ──
    hard = [r for r in group_results if r.get("gate") == "hard"]
    quality = [r for r in group_results if r.get("gate") == "quality"]

    h_pass = sum(1 for r in hard if r.get("passed"))
    q_scores = [r["objective_score"] for r in quality if "objective_score" in r]
    q_avg = float(np.mean(q_scores)) if q_scores else 0

    print(f"\n  ╔══════════════════════════════════════════════════════════╗")
    print(f"  ║  OSC HARD GATE:    {'PASS' if h_pass==len(hard) else 'FAIL':4s}  ({h_pass}/{len(hard)})                       ║")
    print(f"  ║  OSC QUALITY GATE: {'PASS' if q_avg>=8.5 else 'FAIL':4s}  ({q_avg:.1f}/10, min 8.5)              ║")
    print(f"  ╚══════════════════════════════════════════════════════════╝")

    for r in group_results:
        bar = "█" * int(r.get("objective_score", 0)) + "░" * (10 - int(r.get("objective_score", 0)))
        gate = r.get("gate", "?")[0].upper()
        status = "PASS" if r.get("passed") else "FAIL"
        print(f"    [{gate}] {r['name']:30s} {bar} {r.get('objective_score', 0):.1f}/10 {status}")

    # Restore engine
    try:
        adapter.set_param("osc_engine", 1)
        adapter.set_param("osc_level", 1.0)
        adapter.set_param("master_volume", 0.8)
        adapter.set_param("filter_type", 0)
        adapter.set_param("filter_cutoff", 5000)
        adapter.set_param("filter_resonance", 0)
    except Exception:
        pass

    return results


def _cross_mod_of(spec) -> dict:
    """What a take of O11 plays: the pitch of the oscillator heard and of oscillator 1, the mode and its amount."""
    extra = spec.extra_setup or {}
    heard = next(n for n in (2, 3) if extra.get(f"osc{n}_level"))
    note = _note_to_freq(spec.note)
    return {"modulator_hz": note,
            "carrier_hz": note * 2.0 ** (extra.get(f"osc{heard}_octave", 0) + extra.get(f"osc{heard}_detune", 0.0) / 1200.0),
            "xmod_mode": int(extra.get(f"osc{heard}_xmod_mode", 0)), "xmod_amount": float(extra.get(f"osc{heard}_xmod_amount", 0.0)),
            # Every take of the suite strikes 100 of 127 (rec) at a master of 0.8 (_apply_setup).
            "voice_gain": 100.0 / 127.0 * extra.get("master_volume", 0.8)}
