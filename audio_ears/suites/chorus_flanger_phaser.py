"""Chorus test suite — what the chorus of the engine does to a sound.

All tests drive engine parameters 68 to 70 (Chorus Mix, Rate, Depth):

  1-Width        a mono patch becomes wide and stays whole in a mono sum
  2-Loudness     switching the chorus in does not change the level
  3-BassSteady   a bass note does not swell and fade under the chorus
  4-PitchCentre  the chorus thickens a tone without bending its pitch
  5-KnobRide     mix and depth can be turned without steps
  6-OnOff        switching the chorus on and off does not click

The limits follow from how the chorus is built (src/dsp/effects/chorus.zig),
not from what a run happened to measure: the lows reach the delays 24 dB
down at 49 Hz, which bounds the level movement of that note to 1.1 dB; the
two voices of a side bend against each other, which keeps the pitch centre;
dry and wet are mixed at equal power.

Every quantity is measured twice: on the capture of the engine and on what
came back through the UR22 loopback (`score_ur22_semantic`), so a fault
between the engine and the loudspeaker shows as well.

Flanger and phaser of the same module are not in the engine yet and are not
tested here.
"""
import threading
import time

import numpy as np

from ..core.capture import record_raw, load_capture
from ..core import reference_take
from ..core.transport import TransportAdapter
from ..core.reading import TARGET

_RECORDING_MAP: dict[str, list[str]] = {}

SINE, SAW = 0, 1
BASS_NOTE = 31      # G1, 49.0 Hz
PITCH_NOTE = 81     # A5, 880 Hz
RIDE_NOTE = 83      # B5, 987.8 Hz


def get_result_recording_map() -> dict[str, list[str]]:
    return dict(_RECORDING_MAP)


def _note_hz(note: int) -> float:
    return 440.0 * 2.0 ** ((note - 69) / 12.0)


def _steady(signal: np.ndarray, sr: int, skip_s: float = 0.3) -> np.ndarray:
    return signal[int(sr * skip_s):].astype(np.float64)


def _rms_db(signal: np.ndarray) -> float:
    return float(10.0 * np.log10(np.mean(np.square(signal, dtype=np.float64)) + 1e-30))


def _correlation(left: np.ndarray, right: np.ndarray) -> float:
    left = left.astype(np.float64)
    right = right.astype(np.float64)
    denom = np.sqrt(np.sum(left * left) * np.sum(right * right))
    return float(np.sum(left * right) / denom) if denom > 0 else 1.0


def level_ripple_db(signal: np.ndarray, sr: int, f0: float, periods: int = 8) -> float:
    """How far the level of a tone moves, in dB peak to peak.

    RMS over windows of whole periods, so a steady tone reads constant.
    """
    window = int(round(periods * sr / f0))
    hop = max(1, window // 8)
    x = signal.astype(np.float64)
    if len(x) < 2 * window:
        return 0.0
    squares = np.concatenate(([0.0], np.cumsum(x * x)))
    starts = np.arange(0, len(x) - window, hop)
    levels = np.sqrt((squares[starts + window] - squares[starts]) / window)
    levels = levels[levels > 0]
    if len(levels) == 0:
        return 0.0
    return float(20.0 * np.log10(levels.max() / levels.min()))


def pitch_wander_cents(signal: np.ndarray, sr: int, f0: float, half_band_hz: float = 60.0) -> float:
    """RMS of how far the pitch centre of a tone strays, in cents.

    The pitch centre is the power-weighted mean frequency near the tone in
    frames of 171 ms. A vibrato moves it; two voices that bend against each
    other leave it where it is.
    """
    n, hop = 8192, 1024
    x = signal.astype(np.float64)
    if len(x) < n + hop:
        return 0.0
    window = np.hanning(n)
    freqs = np.fft.rfftfreq(n, 1.0 / sr)
    band = (freqs > f0 - half_band_hz) & (freqs < f0 + half_band_hz)
    centres, powers = [], []
    for start in range(0, len(x) - n, hop):
        spectrum = np.abs(np.fft.rfft(x[start:start + n] * window)) ** 2
        power = spectrum[band].sum()
        centres.append((freqs[band] * spectrum[band]).sum() / max(power, 1e-30))
        powers.append(power)
    centres = np.asarray(centres)
    powers = np.asarray(powers)
    keep = powers > 0.1 * powers.max()
    cents = 1200.0 * np.log2(np.maximum(centres[keep], 1e-9) / f0)
    return float(np.sqrt(np.mean((cents - cents.mean()) ** 2)))


def far_energy_db(signal: np.ndarray, sr: int, f0: float, guard_hz: float = 500.0) -> float:
    """Energy further than `guard_hz` from a tone, relative to the whole, in dB.

    A chorus keeps the energy of a tone near the tone however deep it is; a
    step or a click is everywhere. Nuttall window: its skirts are far below
    anything measured here.
    """
    x = signal.astype(np.float64)
    turn = 2.0 * np.pi * np.arange(len(x)) / len(x)
    window = 0.355768 - 0.487396 * np.cos(turn) + 0.144232 * np.cos(2 * turn) - 0.012604 * np.cos(3 * turn)
    spectrum = np.abs(np.fft.rfft(x * window)) ** 2
    freqs = np.fft.rfftfreq(len(x), 1.0 / sr)
    audible = freqs > 20.0
    far = spectrum[audible & (np.abs(freqs - f0) > guard_hz)].sum()
    return float(10.0 * np.log10(far / (spectrum[audible].sum() + 1e-30) + 1e-30))


RECORDINGS: dict[str, list[str]] = {
    "1-Width": ["cho_off", "cho_on"],
    "2-Loudness": ["cho_off", "cho_on"],
    "3-BassSteady": ["cho_bass_off", "cho_bass_on"],
    "4-PitchCentre": ["cho_pitch_off", "cho_pitch_on"],
    "5-KnobRide": ["cho_static", "cho_ride"],
    "6-OnOff": ["cho_static", "cho_onoff"],
}


def _judge(load) -> list[dict]:
    """Measure and score all tests on one path.

    `load(name)` returns (left, right, sample_rate) of a recording, or None
    when that path has no such recording; a test without its recordings is
    left out.
    """
    def pair(first: str, second: str):
        a, b = load(first), load(second)
        return (a, b) if a is not None and b is not None else None

    judged: list[dict] = []

    def add(name: str, score: float, detail: str, **values):
        judged.append({"name": name, "objective_score": score, "passed": score >= TARGET,
                       "detail": detail, "gate": "quality", **values})

    saw = pair("cho_off", "cho_on")
    if saw is not None:
        (off_l, off_r, sr), (on_l, on_r, _) = saw
        corr_off = _correlation(_steady(off_l, sr), _steady(off_r, sr))
        corr_on = _correlation(_steady(on_l, sr), _steady(on_r, sr))
        mono_loss = float(10.0 * np.log10(max((1.0 + corr_on) / 2.0, 1e-9)))
        if corr_on > 0.9:
            score = 3  # the chorus does not widen: it is not in the signal
        elif corr_off < 0.99 or corr_on < 0.2 or mono_loss < -3.0:
            score = 6
        else:
            score = 10
        add("1-Width", score, f"corr off={corr_off:.3f} on={corr_on:.3f} mono={mono_loss:+.2f}dB",
            correlation_off=corr_off, correlation_on=corr_on, mono_loss_db=mono_loss)

        level_off = _rms_db(np.concatenate([_steady(off_l, sr), _steady(off_r, sr)]))
        level_on = _rms_db(np.concatenate([_steady(on_l, sr), _steady(on_r, sr)]))
        change = level_on - level_off
        score = 10 if abs(change) <= 1.0 else 7 if abs(change) <= 2.0 else 4
        add("2-Loudness", score, f"level {change:+.2f}dB with the chorus", level_change_db=float(change))

    bass = pair("cho_bass_off", "cho_bass_on")
    if bass is not None:
        (off_l, off_r, sr), (on_l, on_r, _) = bass
        bass_hz = _note_hz(BASS_NOTE)
        ripple_off = level_ripple_db(_steady(off_l + off_r, sr), sr, bass_hz)
        ripple_on = level_ripple_db(_steady(on_l + on_r, sr), sr, bass_hz)
        added = ripple_on - ripple_off
        score = 10 if added <= 1.1 else 7 if added <= 2.2 else 3
        add("3-BassSteady", score, f"{bass_hz:.0f}Hz level moves {ripple_on:.2f}dB (off {ripple_off:.2f}dB)",
            ripple_off_db=ripple_off, ripple_on_db=ripple_on)

    tone = pair("cho_pitch_off", "cho_pitch_on")
    if tone is not None:
        (off_l, off_r, sr), (on_l, on_r, _) = tone
        tone_hz = _note_hz(PITCH_NOTE)
        wander_off = pitch_wander_cents(_steady(off_l + off_r, sr), sr, tone_hz)
        wander_on = max(
            pitch_wander_cents(_steady(on_l, sr), sr, tone_hz),
            pitch_wander_cents(_steady(on_r, sr), sr, tone_hz),
        )
        score = 10 if wander_on <= 3.0 else 7 if wander_on <= 6.0 else 4
        add("4-PitchCentre", score, f"pitch centre strays {wander_on:.2f}c (off {wander_off:.2f}c)",
            wander_off_cents=wander_off, wander_on_cents=wander_on)

    ride_hz = _note_hz(RIDE_NOTE)
    static = load("cho_static")
    if static is not None:
        left, right, sr = static
        far_static = far_energy_db(_steady(left + right, sr), sr, ride_hz)
        rest = _steady(left + right, sr), sr

        for name, recording, label in (("5-KnobRide", "cho_ride", "far_ride_db"),
                                       ("6-OnOff", "cho_onoff", "far_onoff_db")):
            moved = load(recording)
            if moved is None:
                continue
            left, right, sr = moved
            blind = reference_take.blind([rest], (_steady(left + right, sr), sr), ride_hz, far_static)
            if blind:
                judged.append(reference_take.not_judged(name, blind))
                continue
            far = far_energy_db(_steady(left + right, sr), sr, ride_hz)
            add(name, reference_take.moved_score(far, far_static), f"far energy {far:.1f}dB (steady {far_static:.1f}dB)",
                **{"far_static_db": far_static, label: far})

    return judged


def score_ur22_semantic(results: list[dict], calibration: dict) -> None:
    """Judge the loopback recordings by the same measurements as the captures.

    The runner has already checked that each loopback recording is the
    capture (level, position, added clicks). The lower of the two scores
    stands.
    """
    from ..core.capture import load_ur22_segment

    def load(name: str):
        return load_ur22_segment(name, calibration=calibration)

    by_name = {result.get("name"): result for result in results}
    for judged in _judge(load):
        result = by_name.get(judged["name"])
        if result is None:
            continue
        verify = result.get("ur22_verify_score")
        score = float(judged["objective_score"])
        if verify is not None:
            score = min(score, float(verify))
        result["ur22_score"] = round(score, 1)
        result["ur22_detail"] = judged["detail"] + (
            f" | capture match {float(verify):.1f}" if verify is not None else "")
        result["ur22_semantic"] = True


def run_chorus_phaser_suite(adapter: TransportAdapter, calibration: dict) -> list[dict]:
    """Run the chorus tests."""
    fixture = adapter.fixture
    ws_send = adapter.ws_send
    _RECORDING_MAP.clear()
    _RECORDING_MAP.update(RECORDINGS)
    captures: dict[str, tuple] = {}

    mix_id = fixture.get("fx_chorus_mix", 68)
    rate_id = fixture.get("fx_chorus_rate", 69)
    depth_id = fixture.get("fx_chorus_depth", 70)

    def sp(param_id, value):
        adapter.set_param(param_id, value)

    def flush():
        flush_ui = getattr(adapter, "flush_ui", None)
        if callable(flush_ui):
            flush_ui()
        time.sleep(0.05)

    def patch(wave: int):
        sp(fixture.get("osc_engine", 10), wave)
        sp(fixture.get("osc_level", 13), 1.0)
        sp(fixture.get("filter_cutoff", 31), 20000)
        sp(fixture.get("filter_resonance", 32), 0.0)
        sp(fixture.get("fx_reverb_mix", 61), 0.0)
        sp(fixture.get("fx_delay_mix", 65), 0.0)
        sp(fixture.get("fx_distortion_mix", 72), 0.0)

    def chorus(mix: float, rate: float = 0.6, depth: float = 0.5):
        sp(rate_id, rate)
        sp(depth_id, depth)
        sp(mix_id, mix)

    def record(name: str, note: int, duration_s: float = 4.0, during=None):
        """Hold a note and record it in stereo. `during(t0)` runs meanwhile."""
        flush()
        adapter.note_on(note, 100)
        time.sleep(0.6)  # attack, and the chorus fades in
        box: dict = {}
        thread = threading.Thread(target=lambda: box.update(path=record_raw(ws_send, name, duration_s)))
        started = time.time()
        thread.start()
        if during is not None:
            during(started)
        thread.join()
        adapter.note_off(note)
        time.sleep(0.4)
        captures[name] = load_capture(box["path"])

    print("\n  [1/6] Width, [2/6] Loudness: a saw without and with the chorus...")
    patch(SAW)
    chorus(0.0)
    record("cho_off", 60)
    chorus(0.5)
    record("cho_on", 60)

    print("  [3/6] Bass steady: a 49 Hz sine under the deepest chorus...")
    patch(SINE)
    chorus(0.0)
    record("cho_bass_off", BASS_NOTE)
    chorus(0.5, rate=1.0, depth=1.0)
    record("cho_bass_on", BASS_NOTE)

    print("  [4/6] Pitch centre: an 880 Hz sine through the wet chorus...")
    chorus(0.0)
    record("cho_pitch_off", PITCH_NOTE)
    chorus(1.0, rate=1.0, depth=0.7)
    record("cho_pitch_on", PITCH_NOTE)

    print("  [5/6] Knob ride, [6/6] On/off: a 988 Hz sine while the knobs move...")
    chorus(0.5, rate=1.0, depth=0.5)
    record("cho_static", RIDE_NOTE)

    def ride(started: float, duration_s: float = 4.0, steps: int = 160):
        for step in range(steps + 1):
            t = step / steps
            knob = 1.0 - abs(2.0 * t - 1.0)  # 0 -> 1 -> 0
            sp(mix_id, knob)
            sp(depth_id, knob)
            wait = started + t * duration_s - time.time()
            if wait > 0:
                time.sleep(wait)

    chorus(0.0, rate=1.0, depth=0.0)
    record("cho_ride", RIDE_NOTE, during=ride)

    def on_off(started: float):
        for at, mix in ((1.2, 0.0), (2.6, 0.5)):
            wait = started + at - time.time()
            if wait > 0:
                time.sleep(wait)
            sp(mix_id, mix)

    chorus(0.5, rate=1.0, depth=0.5)
    record("cho_onoff", RIDE_NOTE, during=on_off)
    chorus(0.0)
    flush()

    results = _judge(captures.get)
    for result in results:
        print(f"    {result['name']:<14} {result['objective_score']:>4.1f}  {result['detail']}")
    total = sum(r["objective_score"] for r in results)
    print(f"\n  Chorus Suite: {total:.1f}/{len(RECORDINGS) * 10}")
    return results
