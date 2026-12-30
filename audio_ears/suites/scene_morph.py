"""WP-193 Scene Morph Suite — Audio Ears 2-layer (real logic).

Tests the 4-corner bilinear morph system:
  SCN1-MorphClickFree      No steps during a 2s morph_x sweep, on either side
  SCN2-BilinearSpectrum    Each corner sounds with the pitch and the warp of its scene, the
                           middle (0.8,0.75) at their weighted mean
  SCN3-DiscreteHysteresis  Engine dominance switches at x≥0.55 after 50 ms dwell,
                           no chatter in the deadband x=0.50±0.02 for 500 ms.

WorldSynth Engine dependencies:
  * ParamIDs 210/211/212 (morph_x/y/enable) — defined in param.zig (Task 2)
  * scene_save/scene_recall commands in ws_server.zig (Task 9)
  * scene_state + param_values push events (Task 9)

Transport: TransportAdapter (audio_ears/core/transport.py), ws_send uses raw WS.
Capture: record_raw/load_capture (engine), load_ur22_segment (UR22 loopback, score_ur22_semantic).
Scoring: binary (SCN1/SCN3) + graded deviation (SCN2). No fake scores.
"""
from __future__ import annotations

import json
import math
import threading
import time
from pathlib import Path

import numpy as np

from ..analyzers.objective.pitch import fundamental_hz
from ..analyzers.objective.spectrum import (
    PARTIALS_DIFFERENT_DB,
    PARTIALS_FLOOR_DB,
    compare_partials,
    measure_spectral_centroid,
    partial_levels_db,
    rms_db,
)
from ..analyzers.objective.transient import level_swing_db, step_score, swept_without_step
from ..core.capture import load_capture, load_ur22_segment, record_raw
from ..core.transport import TransportAdapter
from ..core.reading import TARGET


# ── Morph param IDs (WP-193) ─────────────────────────────────────
PARAM_MORPH_X = 210
PARAM_MORPH_Y = 211
PARAM_MORPH_ENABLE = 212

# ── Scene corner layout (matches scenes.zig CORNERS) ─────────────
CORNERS = [
    {"idx": 0, "label": "A", "x": 0.0, "y": 0.0},
    {"idx": 1, "label": "B", "x": 1.0, "y": 0.0},
    {"idx": 2, "label": "C", "x": 0.0, "y": 1.0},
    {"idx": 3, "label": "D", "x": 1.0, "y": 1.0},
]

# ── Hysteresis thresholds (matches scenes.zig worker_loop) ───────
HYST_ON = 0.55     # switch ON at weight ≥ 0.55
HYST_OFF = 0.45    # deadband upper bound
DWELL_MS = 50


# ═══════════════════════════════════════════════════════════════
# WS Helper Commands
# ═══════════════════════════════════════════════════════════════

def save_scene(ws_send, idx: int) -> None:
    """Send scene_save command (Task 9 ws_server.zig)."""
    ws_send(json.dumps({"cmd": "scene_save", "idx": int(idx)}))
    time.sleep(0.06)


def recall_scene(ws_send, idx: int) -> None:
    """Send scene_recall command (Task 9)."""
    ws_send(json.dumps({"cmd": "scene_recall", "idx": int(idx)}))
    time.sleep(0.06)


def set_morph(ws_send, x: float, y: float) -> None:
    """Set morph_x/y via raw WS (two set_param commands)."""
    ws_send(json.dumps({"cmd": "set_param", "id": PARAM_MORPH_X, "val": float(x)}))
    ws_send(json.dumps({"cmd": "set_param", "id": PARAM_MORPH_Y, "val": float(y)}))


def toggle_enable(ws_send, on: bool) -> None:
    """Enable or disable morph worker (param 212)."""
    ws_send(json.dumps({"cmd": "set_param", "id": PARAM_MORPH_ENABLE, "val": 1.0 if on else 0.0}))
    time.sleep(0.06)


# ═══════════════════════════════════════════════════════════════
# Patch Setup
# ═══════════════════════════════════════════════════════════════

def _clean_setup(adapter: TransportAdapter) -> None:
    """Reset to single-OSC / no-filter / no-FX state. Morph OFF during setup."""
    prev = adapter.internal_mode
    adapter.internal_mode = True
    try:
        adapter.silence()
        time.sleep(0.1)
        adapter.reset()
        time.sleep(0.3)
        toggle_enable(adapter.ws_send, False)
        set_morph(adapter.ws_send, 0.0, 0.0)
        # Single-OSC audible path
        adapter.set_param(10, 0)       # osc1_engine = subtractive
        adapter.set_param(13, 0.7)     # osc1_level
        adapter.set_param(11, 0.0)     # osc1_detune
        adapter.set_param(12, 0.0)     # osc1_octave
        adapter.set_param(14, 0.0)     # osc1_pan
        adapter.set_param(15, 0)       # osc2_engine
        adapter.set_param(18, 0.0)     # osc2_level
        adapter.set_param(20, 0)       # osc3_engine
        adapter.set_param(23, 0.0)     # osc3_level
        adapter.set_param(27, 0.0)     # sub_level
        # Filter fully open, no resonance/drive
        adapter.set_param(30, 0)       # filter_type = SVF
        adapter.set_param(31, 20000)   # filter_cutoff
        adapter.set_param(32, 0.0)     # filter_resonance
        adapter.set_param(33, 0.0)     # filter_drive
        # Envelope: fast attack, full sustain, fast release
        # (These went to 52 to 55, which are depth, sync, ratio and retrigger of the LFO.)
        adapter.set_param(40, 0.005)   # env_attack
        adapter.set_param(41, 0.08)    # env_decay
        adapter.set_param(42, 1.0)     # env_sustain
        adapter.set_param(43, 0.05)    # env_release
        adapter.set_param(5, 0.8)      # master_volume
        adapter.fx_bypass()
        time.sleep(0.2)
    finally:
        adapter.internal_mode = prev


def _apply_corner_patch(adapter: TransportAdapter, patch: dict) -> None:
    """Apply a param-id → value patch, internal mode."""
    prev = adapter.internal_mode
    adapter.internal_mode = True
    try:
        for key, val in patch.items():
            adapter.set_param(key, val)
        time.sleep(0.15)
    finally:
        adapter.internal_mode = prev


def _save_corners(adapter: TransportAdapter, patches: list[dict]) -> None:
    """For each patch: apply it, then send scene_save for slot 0..3."""
    assert len(patches) == 4, "need exactly 4 corner patches"
    for idx, patch in enumerate(patches):
        _apply_corner_patch(adapter, patch)
        time.sleep(0.1)
        save_scene(adapter.ws_send, idx)
        time.sleep(0.15)


# ═══════════════════════════════════════════════════════════════
# Sweep Worker (runs in parallel thread during record_raw)
# ═══════════════════════════════════════════════════════════════

class _Sweeper(threading.Thread):
    """Linear sweep of morph_x (optionally morph_y) while the main thread records.

    update_hz=50 matches the bridge's param_values push rate; lower rates smooth
    but hide click-origin, higher rates waste WS bandwidth.
    """

    def __init__(
        self,
        ws_send,
        x_from: float,
        x_to: float,
        y_fixed: float,
        duration_s: float,
        update_hz: float = 50.0,
        start_delay_s: float = 0.0,
    ):
        super().__init__(daemon=True)
        self.ws_send = ws_send
        self.x_from = float(x_from)
        self.x_to = float(x_to)
        self.y_fixed = float(y_fixed)
        self.duration_s = float(duration_s)
        self.update_hz = float(update_hz)
        self.start_delay_s = float(start_delay_s)
        self.samples: list[tuple[float, float, float]] = []  # (t, x, y)

    def run(self) -> None:
        time.sleep(self.start_delay_s)
        step_s = 1.0 / self.update_hz
        t0 = time.time()
        while True:
            elapsed = time.time() - t0
            if elapsed >= self.duration_s:
                break
            ratio = elapsed / self.duration_s
            x = self.x_from + (self.x_to - self.x_from) * ratio
            set_morph(self.ws_send, x, self.y_fixed)
            self.samples.append((elapsed, x, self.y_fixed))
            # Sleep remainder of the tick, but never past end
            remaining = step_s - ((time.time() - t0) - elapsed)
            if remaining > 0:
                time.sleep(remaining)
        # Snap to final value
        set_morph(self.ws_send, self.x_to, self.y_fixed)


# ═══════════════════════════════════════════════════════════════
# SCN1 — MorphClickFree
# ═══════════════════════════════════════════════════════════════

def _read_between(signal: np.ndarray, places: int = 4) -> list[np.ndarray]:
    """The recording as if sampled a quarter, a half and three quarters of a sample later, and as it is.

    The converters' band limit rounds a jump, and where its corner falls between two samples
    their bend is a third smaller: of 60 jumps of a hundredth 3 passed. Read at four places none did.
    """
    spectrum = np.fft.rfft(signal)
    wide = np.zeros(places * len(signal) // 2 + 1, dtype=complex)
    wide[:len(spectrum)] = spectrum
    dense = np.fft.irfft(wide, places * len(signal)) * places
    return [dense[k::places] for k in range(places)]


def swept_on_each_side(left: np.ndarray, right: np.ndarray, sr: int, copy: bool = False) -> dict:
    """No step of a sweep in the sound, on either side; the lower score of the two counts.

    The mean of the sides has half of a step that only one of them makes. A side without
    the sound, or one whose level the sweep did not move, is 0: nothing was heard of it.
    `copy`: the recording came through converters (_read_between).
    """
    found = {}
    for side, signal in (("left", left), ("right", right)):
        bend = max(swept_without_step(read, sr, beside_s=0.05)["worst"] for read in (_read_between(signal) if copy else [signal]))
        swing_db = level_swing_db(signal, sr)
        heard = swing_db >= 1.0 and rms_db(signal) > -60.0
        found[side] = {"bend": bend, "swing_db": swing_db, "rms_db": rms_db(signal), "score": step_score(bend) if heard else 0}
    return {
        "objective_score": float(min(side["score"] for side in found.values())),
        "sides": found,
        "detail": ", ".join(f"{name} bends {side['bend']:.2f} times the steady sound, level moves {side['swing_db']:.1f} dB"
                            for name, side in found.items()),
    }


def _test_scn1_morph_click_free(
    adapter: TransportAdapter, cal=None, name_prefix: str = "scn1"
) -> dict:
    """Sweep morph_x 0→1 across 4 continuous-parameter corners under a held sine: no step of it is in the sound.

    The detector this used looks for a jump of 50 times the usual one, in a
    sine about its whole height. How sharply the wave bends against its own
    shows a jump of a hundredth (swept_without_step). Judged on each side of
    the engine's recording here, of the UR22's in score_ur22_semantic.
    """
    _clean_setup(adapter)
    # 4 corners differ in osc1_level + osc1_detune (both continuous in whitelist).
    # A to B: the level has to rise by 2.7 dB, or the morph never ran.
    patches = [
        {13: 0.55, 11: -18.0},   # A
        {13: 0.75, 11: +12.0},   # B
        {13: 0.65, 11: +22.0},   # C
        {13: 0.85, 11: -6.0},    # D
    ]
    _save_corners(adapter, patches)

    toggle_enable(adapter.ws_send, True)
    set_morph(adapter.ws_send, 0.0, 0.0)
    time.sleep(0.2)

    adapter.note_on(72, 100)  # 523 Hz: the noise of the loopback bends little against it, a step of 1 % three times
    time.sleep(0.3)  # settle voice allocation + envelope attack

    sweep_dur = 2.0
    record_dur = 2.6  # sweep + 0.3s leadin + 0.3s tail
    sweeper = _Sweeper(adapter.ws_send, 0.0, 1.0, 0.0, sweep_dur, start_delay_s=0.3)
    sweeper.start()

    rec_name = f"{name_prefix}_click_sweep"
    engine_path = record_raw(adapter.ws_send, rec_name, record_dur)
    sweeper.join()

    time.sleep(0.15)
    adapter.note_off(72)
    toggle_enable(adapter.ws_send, False)

    judged = swept_on_each_side(*load_capture(engine_path))

    return {
        "name": "SCN1-MorphClickFree",
        "objective_score": judged["objective_score"],
        "passed": judged["objective_score"] >= TARGET,
        "detail": judged["detail"],
        "details": {
            "sides": judged["sides"],
            "sweep_samples": len(sweeper.samples),
            "capture": str(engine_path),
        },
    }


# ═══════════════════════════════════════════════════════════════
# SCN2 — BilinearSpectrum
# ═══════════════════════════════════════════════════════════════

def _record_static(
    adapter: TransportAdapter, name: str, dur_s: float = 1.2
) -> tuple[np.ndarray, int, float]:
    """Hold a note for `dur_s`, capture engine, return (mono, sr, centroid_hz)."""
    adapter.note_on(60, 100)
    time.sleep(0.25)
    path = record_raw(adapter.ws_send, name, dur_s)
    time.sleep(0.05)
    adapter.note_off(60)
    left, right, sr = load_capture(path)
    mono = (left + right) * 0.5
    # Trim silence at start/end — load_capture may include leading DC or padding
    centroid = measure_spectral_centroid(mono, sr) if rms_db(mono) > -60.0 else 0.0
    return mono, sr, centroid


# How far the pitch of a corner may be off the detune of its scene: the engine is within 0.03.
SCN2_CENTS = 1.0
# How far a partial of the center may be off the same sound set without a morph. Two recordings of one sound are within
# 0.2 dB (spectrum.py), about 1 dB is heard, and a warp that is 0.005 off moves one by 0.55 dB.
SCN2_PARTIAL_DB = 0.5
# Where the middle is heard. Not at (0.5, 0.5): the detunes cancel there to the 0 cents of a pitch that was reset. And
# where one corner weighs more than KIND_CHANGES_AT: under that the engine keeps the kind of warp of the corner played
# before, as it should (SCN3). Here D weighs 0.6, the pitch is 3 cents off that of D and 9 off a reset one.
SCN2_MIDDLE = (0.8, 0.75)
KIND_CHANGES_AT = 0.55  # scenes.zig, tick_once
# The pitch, the kind of the warp and its amount: what the four scenes differ in.
SCN2_PARAMS = [11, 140, 141]


def partials_off_db(signal: np.ndarray, wanted: np.ndarray, sr: int) -> float:
    """The partial that is furthest off the one of the sound it should be, of those less than 60 dB below the strongest."""
    found = [fundamental_hz(s, sr, NOTE_HZ) for s in (signal, wanted)]
    if not all(f["hz"] > 0 for f in found):
        return float("inf")
    a, b = (partial_levels_db(s, sr, f["hz"]) for s, f in zip((signal, wanted), found))
    partials = min(len(a), len(b))
    a, b = a[:partials], b[:partials]
    floor = max(a.max(), b.max()) - PARTIALS_FLOOR_DB
    return float(np.max(np.abs(np.maximum(a, floor) - np.maximum(b, floor))))


def scenes_heard(
    corners: list[np.ndarray], center: np.ndarray, direct: np.ndarray, sr: int, patches: list[dict], center_kind: int
) -> dict:
    """Whether four corners and the center sound as their scenes say: the pitch by the detune (11), the partials by the warp (141).

    `direct` is the sound of the center set without a morph: the center has to be that sound, not only another one than the
    corners. It is set with the kind of warp the engine holds there (`center_kind`), which has to be that of the corner
    with the most weight: two sines without a warp are alike at every amount of it.

    The correlation of the whole spectra stood here. Two corners without warp
    are two sines, and what it compared was the noise of the arithmetic 190 dB
    below them: 0.87 or 0.96 for the same two sounds, at a limit of 0.90.
    """
    detune, warp = [float(p[11]) for p in patches], [float(p[141]) for p in patches]
    found = [fundamental_hz(signal, sr, NOTE_HZ) for signal in (*corners, center)]
    wanted = [*detune, bilinear_expected(detune, *SCN2_MIDDLE)]
    cents_off = [f["cents_off"] - cents if f["hz"] > 0 else float("inf") for f, cents in zip(found, wanted)]

    def apart(a: int, b: int) -> float:
        if not (found[a]["hz"] > 0 and found[b]["hz"] > 0):
            return 0.0
        return compare_partials(corners[a], corners[b], sr, found[a]["hz"], f0_b=found[b]["hz"])["difference_db"]

    dry, warped = [i for i in range(4) if warp[i] == 0.0], [i for i in range(4) if warp[i] > 0.0]
    corners_db = min(apart(i, j) for i in dry for j in warped)
    center_off_db = partials_off_db(center, direct, sr)
    nearest = max(range(4), key=lambda i: bilinear_expected([float(i == k) for k in range(4)], *SCN2_MIDDLE))
    kind_ok = center_kind == patches[nearest][140]
    return {
        "cents_off": cents_off,
        "corners_apart_db": corners_db,
        "center_off_db": center_off_db,
        "corners_distinct": all(abs(c) <= SCN2_CENTS for c in cents_off[:4]) and corners_db >= PARTIALS_DIFFERENT_DB,
        "center_kind_ok": kind_ok,
        "center_is_mix": kind_ok and abs(cents_off[4]) <= SCN2_CENTS and center_off_db <= SCN2_PARTIAL_DB,
    }


def _test_scn2_bilinear_spectrum(
    adapter: TransportAdapter, cal=None, name_prefix: str = "scn2"
) -> dict:
    """4 distinct-timbre corners, record each pure corner + a middle beside the center.

    Each corner has to sound with the pitch of its detune, the corners with a
    warp with other partials than those without, and the center as the same
    sound does that is set without a morph, from the values the engine holds
    there (scenes_heard). A centroid is no measure here: that of a mix is not
    the mean of the centroids.

    Score: 4 for a sound in every recording, 3 for the corners, 3 for the
    center; at most 4 where a parameter is off the weighted corners.
    """
    _clean_setup(adapter)

    # 4 distinct-timbre corners: detune + warp-mode + warp-amount
    patches = [
        {11: -24.0, 140: 0, 141: 0.0},    # A: low pitch, no warp
        {11: +24.0, 140: 0, 141: 0.0},    # B: high pitch, no warp
        {11: -12.0, 140: 1, 141: 0.85},   # C: low pitch + fold-warp
        {11: +12.0, 140: 1, 141: 0.85},   # D: high pitch + fold-warp
    ]
    _save_corners(adapter, patches)
    toggle_enable(adapter.ws_send, True)

    # Record each corner at the pure corner position, D first and A last: A plays no warp, and the middle has to have
    # that of D. A kind of warp that stays with the corner played before is heard so.
    corner_signals: list[np.ndarray] = []
    corner_centroids: list[float] = []
    corner_rms: list[float] = []
    for c in reversed(CORNERS):
        set_morph(adapter.ws_send, c["x"], c["y"])
        time.sleep(0.3)
        mono, sr, cent = _record_static(
            adapter, f"{name_prefix}_corner_{c['label'].lower()}"
        )
        corner_signals.insert(0, mono)
        corner_centroids.insert(0, cent)
        corner_rms.insert(0, rms_db(mono))
        time.sleep(0.1)

    set_morph(adapter.ws_send, *SCN2_MIDDLE)
    time.sleep(0.3)
    center_mono, sr, center_centroid = _record_static(
        adapter, f"{name_prefix}_center"
    )
    center_rms = rms_db(center_mono)
    from ..core.ws import engine_param_values
    center_values = engine_param_values(SCN2_PARAMS)

    # Bilinear where it is decided, on the parameters: at the corners and at three
    # points between them, each continuous parameter must be the corners' values
    # weighted (1-x)(1-y), x(1-y), (1-x)y, xy. The sound alone passed a morph
    # that mixed A and B and ignored y (#538, A12).
    bilinear = _bilinear_checks(adapter, patches)

    toggle_enable(adapter.ws_send, False)
    unsaid = [number for number in SCN2_PARAMS if number not in center_values]
    if unsaid:
        return {"name": "SCN2-BilinearSpectrum", "passed": False, "objective_score": 0.0,
                "details": {"error": f"the engine did not say what it holds in the middle for {unsaid}"}}

    # The center once more, as a sound of its own: what the four scenes weigh there, not what the engine says it holds,
    # for a morph that mixes wrongly says the wrong value too.
    _apply_corner_patch(adapter, middle_patch(patches, center_values[140]))
    time.sleep(0.3)
    direct_mono, sr, _ = _record_static(adapter, f"{name_prefix}_direct")

    # Trim all signals to the same length for fair spectrum compare
    min_len = min(len(s) for s in corner_signals + [center_mono])
    corner_signals = [s[:min_len] for s in corner_signals]
    center_mono = center_mono[:min_len]

    heard = scenes_heard(corner_signals, center_mono, direct_mono, sr, patches, round(center_values[140]))

    score = 0.0
    rms_ok = center_rms > -60.0 and all(r > -60.0 for r in corner_rms)
    corners_distinct, center_is_mix = heard["corners_distinct"], heard["center_is_mix"]

    if rms_ok:
        score += 4.0
    if corners_distinct:
        score += 3.0
    if center_is_mix:
        score += 3.0

    bilinear_ok = bilinear["ok"]
    if not bilinear_ok:
        score = min(score, 4.0)
    passed = rms_ok and corners_distinct and center_is_mix and bilinear_ok

    return {
        "name": "SCN2-BilinearSpectrum",
        "objective_score": float(score),
        "passed": bool(passed),
        "details": {
            "corner_centroids_hz": [round(c, 1) for c in corner_centroids],
            "center_centroid_hz": round(center_centroid, 1),
            "corner_rms_db": [round(r, 1) for r in corner_rms],
            "center_rms_db": round(center_rms, 1),
            "cents_off": [round(c, 2) if math.isfinite(c) else None for c in heard["cents_off"]],  # None: no pitch
            "corners_apart_db": round(heard["corners_apart_db"], 1),
            "center_off_db": round(heard["center_off_db"], 3),
            "center_values": center_values,
            "rms_ok": rms_ok,
            "corners_distinct": corners_distinct,
            "center_is_mix": center_is_mix,
            "bilinear_ok": bilinear_ok,
            "bilinear_points": bilinear["points"],
        },
    }


def bilinear_expected(corner_values: list[float], x: float, y: float) -> float:
    """A=(0,0), B=(1,0), C=(0,1), D=(1,1), as src/engine/scenes.zig weights them."""
    a, b, c, d = corner_values
    return (1 - x) * (1 - y) * a + x * (1 - y) * b + (1 - x) * y * c + x * y * d


def middle_patch(patches: list[dict], kind: float) -> dict:
    """The sound of SCN2_MIDDLE set without a morph: pitch and amount of the warp as the scenes weigh there, its `kind` as given."""
    return {140: kind, **{pid: bilinear_expected([float(p[pid]) for p in patches], *SCN2_MIDDLE) for pid in (11, 141)}}


# The corners too: a scene that plays a warp of 0.5 for its 0.85 still sounds other than one without.
BILINEAR_POINTS = [(c["x"], c["y"]) for c in CORNERS] + [(0.25, 0.75), (0.5, 0.5), (0.8, 0.3)]
# What a value may be off the weighted corners: the engine computes in f64.
BILINEAR_TOLERANCE = {11: 0.01, 141: 0.001}


def _bilinear_checks(adapter: TransportAdapter, patches: list[dict]) -> dict:
    """The engine's continuous parameters at the corners and at points between them."""
    from ..core.ws import engine_param_values
    ids = list(BILINEAR_TOLERANCE)
    points = []
    ok = True
    for x, y in BILINEAR_POINTS:
        set_morph(adapter.ws_send, x, y)
        adapter.flush_ui()  # on the UI path a value waits for the next note, and none comes here
        # The cursor glides to its target: read until two reads agree.
        last = None
        values = {}
        for _ in range(10):
            time.sleep(0.2)
            values = engine_param_values(ids)
            if values and values == last:
                break
            last = values
        for pid in ids:
            expected = bilinear_expected([float(p[pid]) for p in patches], x, y)
            got = values.get(pid)
            good = got is not None and abs(got - expected) <= BILINEAR_TOLERANCE[pid]
            ok = ok and good
            points.append({"x": x, "y": y, "param": pid, "expected": round(expected, 5),
                           "engine": None if got is None else round(got, 5), "ok": good})
    return {"ok": ok, "points": points}


# ═══════════════════════════════════════════════════════════════
# SCN3 — DiscreteHysteresis
# ═══════════════════════════════════════════════════════════════

NOTE_HZ = 440.0 * 2.0 ** ((60 - 69) / 12.0)


def square_not_sine(signal: np.ndarray, sr: int, hz: float, frame_s: float = 0.04, hop_s: float = 0.02):
    """For every 20 ms: its time, and whether the tone is a square rather than a sine.

    Judged by the third partial against the fundamental: a square has a
    third of it, a sine none; the line is drawn at a sixth. Frames in which
    nothing sounds are left out.
    """
    signal = np.asarray(signal, dtype=np.float64)
    frame, hop = int(frame_s * sr), int(hop_s * sr)
    window = np.hanning(frame)
    n = np.arange(frame)
    first = np.exp(-2j * np.pi * hz * n / sr) * window
    third = np.exp(-2j * np.pi * 3.0 * hz * n / sr) * window
    times, square = [], []
    for start in range(0, len(signal) - frame, hop):
        piece = signal[start: start + frame]
        base = abs(np.sum(piece * first))
        if base * 2.0 / window.sum() < 1e-4:
            continue
        times.append((start + frame / 2) / sr)
        square.append(abs(np.sum(piece * third)) / base >= 1.0 / 6.0)
    return np.array(times), np.array(square, dtype=bool)


def _test_scn3_discrete_hysteresis(
    adapter: TransportAdapter, cal=None, name_prefix: str = "scn3"
) -> dict:
    """4 corners with different osc1_engine. Sweep morph_x 0→1 along y=0.

    Dominance (A→B) should switch exactly once when weight(B) crosses HYST_ON,
    and the deadband test at x=0.50 ±0.02 must produce 0 engine switches.

    Measurement: segment the recording by time and detect when the spectral
    character changes. With A=subtractive(waveform via engine dependent default)
    vs B=FM, the FFT shape differs significantly — we measure frame-by-frame
    spectral centroid and detect the biggest jump.
    """
    _clean_setup(adapter)

    # 4 engines with distinct audible signatures. Values match param.zig enum:
    # 0=subtractive, 1=wavetable, 2=FM, 4=formant (conservative selection).
    # If any engine value is unreachable on this build, the test falls back to
    # a centroid-jump measurement which still works across any 4 distinct tones.
    patches = [
        {10: 0, 13: 0.7},   # A: subtractive
        {10: 2, 13: 0.7},   # B: FM
        {10: 1, 13: 0.7},   # C: wavetable
        {10: 4, 13: 0.7},   # D: formant
    ]
    _save_corners(adapter, patches)

    toggle_enable(adapter.ws_send, True)
    set_morph(adapter.ws_send, 0.0, 0.0)
    time.sleep(0.25)

    # ── Sub-test a: sweep x 0→1 along y=0, expect one jump between A and B ──
    adapter.note_on(60, 100)
    time.sleep(0.3)

    sweep_dur = 2.5
    rec_dur = 2.9  # leadin 0.3s + sweep 2.5s + tail 0.1s
    sweeper = _Sweeper(adapter.ws_send, 0.0, 1.0, 0.0, sweep_dur, start_delay_s=0.3)
    sweeper.start()
    sweep_name = f"{name_prefix}_sweep_ab"
    sweep_path = record_raw(adapter.ws_send, sweep_name, rec_dur)
    sweeper.join()
    adapter.note_off(60)
    time.sleep(0.2)

    left, right, sr = load_capture(sweep_path)
    mono = (left + right) * 0.5

    # Corner A is a sine, corner B a square: the third partial is absent in
    # the one and a third of the fundamental in the other. (The spectral
    # centroid of frames of 40 ms stood here. For the steady sine it wandered
    # from 557 to 2289 Hz, with where a frame cut the wave; the square read
    # 2588 Hz, and the first frame of the sine that read above the middle
    # was taken for the switch: 0.32 s for a switch the engine makes at 1.72 s.)
    times, square = square_not_sine(mono, sr, NOTE_HZ)
    switches = [t for t, before, after in zip(times[1:], square[:-1], square[1:]) if before != after]
    switch_time_s: float | None = float(switches[0]) if switches else None
    began_as_a = bool(len(square) > 0 and not square[0])

    # B is taken when its weight has been at 0.55 or more for 50 ms (scenes.zig).
    # Within the sweep (0.3..2.8 s) the timeline is: x = (t-0.3) / 2.5
    expected_t = 0.3 + 0.55 * sweep_dur + 0.05  # ≈ 1.725 s
    tolerance_s = 0.3
    sweep_ok = bool(began_as_a and len(switches) == 1 and abs(switches[0] - expected_t) <= tolerance_s)

    # ── Sub-test b: chatter in deadband x=0.50 ± 0.02 for 500 ms ──
    set_morph(adapter.ws_send, 0.48, 0.0)
    time.sleep(0.2)
    adapter.note_on(60, 100)
    time.sleep(0.25)

    jitter_dur = 0.7
    rec_dur_c = 0.9
    # Sweep bounces x between 0.48 and 0.52 (step 0.02 across deadband line)
    def _chatter_worker(ws_send, duration_s, step_hz=25.0):
        t0 = time.time()
        step_s = 1.0 / step_hz
        x_values = [0.48, 0.52]
        i = 0
        while time.time() - t0 < duration_s:
            set_morph(ws_send, x_values[i % 2], 0.0)
            i += 1
            time.sleep(step_s)

    thr = threading.Thread(
        target=_chatter_worker,
        args=(adapter.ws_send, jitter_dur),
        daemon=True,
    )
    thr.start()
    chatter_name = f"{name_prefix}_chatter"
    chatter_path = record_raw(adapter.ws_send, chatter_name, rec_dur_c)
    thr.join()
    adapter.note_off(60)
    toggle_enable(adapter.ws_send, False)

    left_c, right_c, sr_c = load_capture(chatter_path)
    mono_c = (left_c + right_c) * 0.5
    # In the deadband (both weights below 0.55) the engine must not switch:
    # the sound stays what it was, sine or square, for the whole recording.
    _, square_c = square_not_sine(mono_c, sr_c, NOTE_HZ)
    chatter_jumps = int(np.sum(square_c[1:] != square_c[:-1])) if len(square_c) > 1 else 0
    chatter_ok = len(square_c) > 0 and chatter_jumps == 0

    passed = bool(sweep_ok and chatter_ok)
    score = 10.0 if passed else (5.0 if sweep_ok or chatter_ok else 0.0)

    return {
        "name": "SCN3-DiscreteHysteresis",
        "objective_score": score,
        "passed": passed,
        "details": {
            "sweep_switch_time_s": switch_time_s,
            "expected_switch_time_s": round(expected_t, 3),
            "sweep_switches": len(switches),
            "sweep_ok": sweep_ok,
            "chatter_jumps": chatter_jumps,
            "chatter_ok": chatter_ok,
        },
    }


# ═══════════════════════════════════════════════════════════════
# Public Entry Points
# ═══════════════════════════════════════════════════════════════

def run_scene_morph_suite(
    adapter: TransportAdapter, cal=None, **kwargs
) -> dict:
    """Run SCN1 + SCN2 + SCN3 sequentially. Returns an aggregate dict."""
    tests: dict[str, dict] = {}
    tests["SCN1-MorphClickFree"] = _test_scn1_morph_click_free(adapter, cal)
    tests["SCN2-BilinearSpectrum"] = _test_scn2_bilinear_spectrum(adapter, cal)
    tests["SCN3-DiscreteHysteresis"] = _test_scn3_discrete_hysteresis(adapter, cal)

    scores = [t["objective_score"] for t in tests.values()]
    return {
        "suite": "scene_morph",
        "total": len(tests),
        "passed": sum(1 for t in tests.values() if t["passed"]),
        "mean_score": float(np.mean(scores)) if scores else 0.0,
        "tests": tests,
    }


def run_single_scene_test(
    name: str, adapter: TransportAdapter, cal=None
) -> dict:
    """Dispatch a single SCN* test. Returns {name, objective_score, passed, details}.

    Schema matches audio_ears.suites.single_test.run_single_test so the CLI
    `python3 -m audio_ears_appliance --test SCN1-MorphClickFree` works.
    """
    if name == "SCN1-MorphClickFree":
        return _test_scn1_morph_click_free(adapter, cal)
    if name == "SCN2-BilinearSpectrum":
        return _test_scn2_bilinear_spectrum(adapter, cal)
    if name == "SCN3-DiscreteHysteresis":
        return _test_scn3_discrete_hysteresis(adapter, cal)
    raise KeyError(f"Unknown scene morph test: {name!r}")


def score_ur22_semantic(results: list[dict], calibration: dict) -> None:
    """SCN1 on the UR22 copy of its sweep, each side by the rule of the capture. The comparison of the
    copy with the capture (`ur22_verify_score`) stands where it is the lower one."""
    for result in results:
        if result.get("name") != "SCN1-MorphClickFree":
            continue
        loaded = load_ur22_segment("scn1_click_sweep", calibration=calibration)
        judged = swept_on_each_side(*loaded, copy=True) if loaded else {"objective_score": 0.0, "detail": "no loopback recording of scn1_click_sweep"}
        verify = result.get("ur22_verify_score")
        result["ur22_score"] = judged["objective_score"] if verify is None else min(judged["objective_score"], float(verify))
        result["ur22_detail"] = judged["detail"] + ("" if verify is None else f" | capture match {float(verify):.1f}")
        result["ur22_semantic"] = True


def get_result_recording_map() -> dict[str, list[str]]:
    """Map aggregate test names → recording file basenames (for UR22 attach)."""
    return {
        "SCN1-MorphClickFree": ["scn1_click_sweep"],
        "SCN2-BilinearSpectrum": [
            "scn2_corner_a",
            "scn2_corner_b",
            "scn2_corner_c",
            "scn2_corner_d",
            "scn2_center",
            "scn2_direct",
        ],
        "SCN3-DiscreteHysteresis": ["scn3_sweep_ab", "scn3_chatter"],
    }
