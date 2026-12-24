"""Mix test suite — the mix of distortion, delay and reverb can be moved.

For each of the three effects (engine parameters 72, 65 and 61), under a held
sine:

  <effect>-Ride    the mix turned from 0 to 1 and back leaves no steps
  <effect>-OnOff   the effect switched off and on does not click

Reverb, delay and distortion read their mix once a block and used it as it
came, so every move of the knob was a step in the dry signal; switched on
under a sound, delay and reverb were fed that sound at full level from one
sample to the next.

A step is everywhere in the spectrum; what an effect does to a sine is not:
a delay and a reverb leave it a sine, a distortion adds harmonics. So the
measure is the energy that lies neither near the tone nor near one of its
harmonics, against the whole (`between_harmonics_db`). It is taken on a
recording with the effect steady, and the recordings with the mix moving may
not have more of it (3 dB, or stay below -70 dB).

Every quantity is measured twice: on the capture of the engine and on what
came back through the UR22 loopback (`score_ur22_semantic`).
"""
import threading
import time

import numpy as np

from ..core.capture import record_raw, load_capture
from ..core import reference_take
from ..core.transport import TransportAdapter
from ..core.reading import TARGET
from .chorus_flanger_phaser import _note_hz, _steady

_RECORDING_MAP: dict[str, list[str]] = {}

SINE = 0
TONE = 83  # B5, 987.8 Hz
# A fade of 16 ms is not a step, but it reaches a few hundred hertz either
# way of the tone: within 400 Hz of the tone and of each harmonic nothing is
# counted. A step is as strong at 450 Hz from the tone as anywhere.
GUARD_HZ = 400.0

# name, mix parameter, what else to set (parameter, value)
EFFECTS = (
    ("Distortion", 72, ((71, 0.3),)),          # a moderate drive
    ("Delay", 65, ((85, 0.0), (66, 90.0), (84, 110.0))),  # two short times, so that echoes fall into the recording; linked, the right one is not heard
    ("Reverb", 61, ()),
)

RECORDINGS: dict[str, list[str]] = {}
for _name, _, _ in EFFECTS:
    _key = _name.lower()[:4]
    RECORDINGS[f"{_name}-Ride"] = [f"mix_{_key}_static", f"mix_{_key}_ride"]
    RECORDINGS[f"{_name}-OnOff"] = [f"mix_{_key}_static", f"mix_{_key}_onoff"]


def get_result_recording_map() -> dict[str, list[str]]:
    return dict(_RECORDING_MAP)


def between_harmonics_db(signal: np.ndarray, sr: int, f0: float, guard_hz: float = GUARD_HZ,
                         top_hz: float | None = None) -> float:
    """Energy further than `guard_hz` from the tone and from each of its harmonics, against the whole, in dB.

    From 20 Hz up, to `top_hz` if one is given. Nuttall window: its skirts
    are far below anything measured here.
    """
    x = signal.astype(np.float64)
    turn = 2.0 * np.pi * np.arange(len(x)) / len(x)
    window = 0.355768 - 0.487396 * np.cos(turn) + 0.144232 * np.cos(2 * turn) - 0.012604 * np.cos(3 * turn)
    spectrum = np.abs(np.fft.rfft(x * window)) ** 2
    freqs = np.fft.rfftfreq(len(x), 1.0 / sr)
    nearest = np.round(freqs / f0) * f0
    away = (np.abs(freqs - nearest) > guard_hz) | (nearest < 0.5 * f0)
    audible = freqs > 20.0
    if top_hz is not None:
        audible &= freqs <= top_hz
    return float(10.0 * np.log10(spectrum[audible & away].sum() / (spectrum[audible].sum() + 1e-30) + 1e-30))


def _judge(load) -> list[dict]:
    """Measure and score all tests on one path.

    `load(name)` returns (left, right, sample_rate) of a recording, or None
    when that path has no such recording; a test without its recordings is
    left out.
    """
    judged: list[dict] = []
    tone_hz = _note_hz(TONE)
    for name, _, _ in EFFECTS:
        key = name.lower()[:4]
        static = load(f"mix_{key}_static")
        if static is None:
            continue
        left, right, sr = static
        steady = between_harmonics_db(_steady(left + right, sr), sr, tone_hz)
        rest = _steady(left + right, sr), sr
        for test, recording in ((f"{name}-Ride", f"mix_{key}_ride"), (f"{name}-OnOff", f"mix_{key}_onoff")):
            moved = load(recording)
            if moved is None:
                continue
            left, right, sr = moved
            blind = reference_take.blind([rest], (_steady(left + right, sr), sr), tone_hz, steady)
            if blind:
                judged.append(reference_take.not_judged(test, blind))
                continue
            found = between_harmonics_db(_steady(left + right, sr), sr, tone_hz)
            score = reference_take.moved_score(found, steady)
            judged.append({
                "name": test, "objective_score": score, "passed": score >= TARGET, "gate": "quality",
                "detail": f"between the harmonics {found:.1f}dB (steady {steady:.1f}dB)",
                "between_db": found, "between_steady_db": steady,
            })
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


def run_fx_mix_suite(adapter: TransportAdapter, calibration: dict) -> list[dict]:
    """Run the mix tests of distortion, delay and reverb."""
    fixture = adapter.fixture
    ws_send = adapter.ws_send
    _RECORDING_MAP.clear()
    _RECORDING_MAP.update(RECORDINGS)
    captures: dict[str, tuple] = {}

    def sp(param_id, value):
        adapter.set_param(param_id, value)

    def flush():
        flush_ui = getattr(adapter, "flush_ui", None)
        if callable(flush_ui):
            flush_ui()
        time.sleep(0.05)

    def record(name: str, duration_s: float = 4.0, during=None):
        """Hold the tone and record it in stereo. `during(t0)` runs meanwhile."""
        flush()
        adapter.note_on(TONE, 100)
        time.sleep(0.8)  # attack, and the effect has settled
        box: dict = {}
        thread = threading.Thread(target=lambda: box.update(path=record_raw(ws_send, name, duration_s)))
        started = time.time()
        thread.start()
        if during is not None:
            during(started)
        thread.join()
        adapter.note_off(TONE)
        time.sleep(0.6)
        captures[name] = load_capture(box["path"])

    for number, (name, mix_id, settings) in enumerate(EFFECTS, start=1):
        key = name.lower()[:4]
        print(f"\n  [{number}/{len(EFFECTS)}] {name}: steady, the mix turned, the mix switched...")
        adapter.reset()
        sp(fixture.get("osc_engine", 10), SINE)
        sp(fixture.get("osc_level", 13), 1.0)
        sp(28, 1.0)  # filter_bypass: the plain oscillator
        for param_id, value in settings:
            sp(param_id, value)

        sp(mix_id, 0.5)
        record(f"mix_{key}_static")

        def ride(started: float, duration_s: float = 4.0, steps: int = 160, mix_id=mix_id):
            for step in range(steps + 1):
                t = step / steps
                sp(mix_id, 1.0 - abs(2.0 * t - 1.0))  # 0 -> 1 -> 0
                wait = started + t * duration_s - time.time()
                if wait > 0:
                    time.sleep(wait)

        sp(mix_id, 0.0)
        record(f"mix_{key}_ride", during=ride)

        def on_off(started: float, mix_id=mix_id):
            for at, mix in ((1.0, 0.0), (2.0, 0.5), (3.0, 0.0)):
                wait = started + at - time.time()
                if wait > 0:
                    time.sleep(wait)
                sp(mix_id, mix)

        sp(mix_id, 0.5)
        record(f"mix_{key}_onoff", during=on_off)
        sp(mix_id, 0.0)
    sp(28, 0.0)
    flush()

    results = _judge(captures.get)
    for result in results:
        print(f"    {result['name']:<18} {result['objective_score']:>4.1f}  {result['detail']}")
    total = sum(r["objective_score"] for r in results)
    print(f"\n  FX Mix Suite: {total:.1f}/{len(RECORDINGS) * 10}")
    return results
