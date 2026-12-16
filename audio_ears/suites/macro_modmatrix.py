"""Macro / Mod Matrix test suite — routing, ranges, modulation latency."""
import threading
import time
from ..core.capture import record_and_load
from ..core.loop_verdicts import judge_copies
from ..core.transport import TransportAdapter
from .lfo_env import A_LOWER_SINE_HZ, HELD_NOTE, judge_smooth, report

# The first parameter of the matrix's slots (src/engine/param.zig): source,
# target and amount of slot 0, then slot 1.
MOD_MATRIX_BASE = 220

# Which gate reads each case. Without one the results of this suite counted
# in neither Gate C nor Gate D, and its UR22 path was skipped (#538, A3).
GATES = {
    "1-CutoffSweep": "quality",
    "2-ResoSweep": "quality",
    "3-VolSweep": "hard",
    "4-MatrixLfoCutoff": "quality",
}


RECORDINGS = {
    "1-CutoffSweep": ["macro_cutoff_sweep"],
    "2-ResoSweep": ["macro_reso_sweep"],
    "3-VolSweep": ["macro_vol_sweep"],
    "4-MatrixLfoCutoff": ["macro_matrix_lfo_cutoff"],
}


def get_result_recording_map() -> dict[str, list[str]]:
    """Map the scored tests to the recordings that represent them."""
    return {name: list(takes) for name, takes in RECORDINGS.items()}


# What is held against the same sine of 1047 Hz in every test, on the
# recording and on its copy: what it does, by how much the level has to move
# at least, and how near the windows are that a bend is held against.
# The resonance stands at a cutoff of 1 kHz and lifts the sine by some 18 dB
# on its way, the level runs over 20 dB: a knob that moves either by less
# than 6 dB did not arrive.
JUDGED = {
    "1-CutoffSweep": ("cutoff 200 Hz to 10 kHz in 40 steps under a 1047 Hz sine", {}),
    "2-ResoSweep": ("resonance from 0.3 to 0 at once and to 0.9 in 40 steps under a 1047 Hz sine at a cutoff of 1 kHz", {"moves_db": 6.0, "beside_s": 0.05, "as_at_hz": A_LOWER_SINE_HZ}),
    "3-VolSweep": ("level 0.1 to 1 and back in 40 steps of 1 dB under a 1047 Hz sine", {"moves_db": 6.0, "beside_s": 0.05, "as_at_hz": A_LOWER_SINE_HZ}),
    "4-MatrixLfoCutoff": ("LFO at 20 Hz through the matrix on the cutoff under a 1047 Hz sine", {}),
}


def judge(name: str, takes, copy: bool = False) -> dict:
    """One test of the suite on its recording or on the copy of it."""
    what, how = JUDGED[name]
    return judge_smooth(takes, name, what, copy=copy, **how)


def score_ur22_semantic(results: list[dict], calibration: dict) -> None:
    """Every test on the loopback by the rule of the capture; the lower score stands."""
    judge_copies(results, calibration, {name: (takes, lambda got, name=name: judge(name, got, copy=True))
                                        for name, takes in RECORDINGS.items()})


def run_macro_modmatrix_suite(adapter: TransportAdapter, calibration: dict) -> list[dict]:
    """Run mod matrix sub-tests."""
    fixture = adapter.fixture
    ws_send = adapter.ws_send

    def record_during_ramps(name: str, record_s: float, ramps: list[tuple], even_db: bool = False):
        """Record while the parameter moves. The ramps used to run before the
        recording started, so the recording held the settled sound and the
        test could never see a zipper or a click. `even_db`: every step the
        same in dB, as a hand or a fade moves a level."""
        def run():
            time.sleep(0.2)  # the recording has started
            for param_id, start, end, duration_s, steps in ramps:
                for i in range(steps + 1):
                    adapter.set_param(param_id, start * (end / start) ** (i / steps) if even_db else start + (end - start) * i / steps)
                    time.sleep(duration_s / steps)
        mover = threading.Thread(target=run, daemon=True)
        mover.start()
        recorded = record_and_load(ws_send, name, record_s)
        mover.join(timeout=record_s + 2.0)
        return recorded
    results = []

    def sp(param_id, value):
        """Send param via raw WS."""
        adapter.set_param(param_id, value)

    def setup():
        sp(fixture.get("osc_engine", 10), 1)
        sp(fixture.get("osc_level", 13), 1.0)
        sp(fixture.get("filter_cutoff", 31), 1000)
        sp(fixture.get("filter_resonance", 32), 0.3)
        for pid in fixture.get("fx_bypass_params", []):
            sp(pid, 0.0)
        time.sleep(0.02)

    # 1: The cutoff swept under a held sine leaves no steps.
    # (This test swept it under a saw and counted clicks and "zipper": both
    # measures read the edges of the saw, 135 clicks in every run, whatever
    # the filter did.)
    print("\n  [1/4] Cutoff swept under a held sine...")
    setup()
    sp(fixture.get("osc_engine", 10), 0)  # a sine: no edges of its own
    sp(fixture.get("filter_cutoff", 31), 200)
    time.sleep(0.05)
    adapter.note_on(HELD_NOTE, 100)  # 1047 Hz: the sweep passes it
    time.sleep(0.5)
    sig, sr = record_during_ramps("macro_cutoff_sweep", 2.5, [(fixture.get("filter_cutoff", 31), 200, 10000, 2.0, 40)])
    adapter.note_off(HELD_NOTE)
    report(results, judge("1-CutoffSweep", [(sig, sr)]))

    # 2 and 3 as 1: under a saw the click detector read the saw's edges or,
    # blind to anything under 50 times the usual step, nothing at all.
    print("\n  [2/4] Resonance swept under a held sine...")
    setup()
    sp(fixture.get("osc_engine", 10), 0)
    # From the resonance of `setup` the first step of the ramp throws the knob
    # to 0 under the note: the level of the filter's type stepped there.
    adapter.note_on(HELD_NOTE, 100)  # beside the cutoff of 1 kHz, where the resonance lifts it
    time.sleep(0.5)
    sig, sr = record_during_ramps("macro_reso_sweep", 2.5, [(fixture.get("filter_resonance", 32), 0.0, 0.9, 2.0, 40)])
    adapter.note_off(HELD_NOTE)
    report(results, judge("2-ResoSweep", [(sig, sr)]))

    # Down to a tenth, not to nothing: where the level is zero there is no
    # wave to hold a bend against. In steps of 1 dB: at equal steps of 0.045
    # the first would be half the level itself, and bend the sine by itself.
    # Not covered, for want of a measure: the way down to nothing and up again.
    print("\n  [3/4] Volume swept under a held sine...")
    setup()
    sp(fixture.get("osc_engine", 10), 0)
    sp(fixture.get("osc_level", 13), 0.1)
    time.sleep(0.05)
    adapter.note_on(HELD_NOTE, 100)
    time.sleep(0.5)
    sig, sr = record_during_ramps("macro_vol_sweep", 2.5, [
        (fixture.get("osc_level", 13), 0.1, 1.0, 1.0, 20),
        (fixture.get("osc_level", 13), 1.0, 0.1, 1.0, 20),
    ], even_db=True)
    adapter.note_off(HELD_NOTE)
    report(results, judge("3-VolSweep", [(sig, sr)]))
    sp(fixture.get("osc_engine", 10), 1)

    # 4: An LFO through the matrix on the cutoff leaves no steps. The matrix
    # gave its targets once a block, and the cutoff stepped every 2.7 ms
    # where the LFO's own route to it (lfo_env, 3-Smoothness) runs per sample
    # (#532). Slot 0: LFO 1 (source 0) to the cutoff (target 0).
    print("\n  [4/4] LFO through the matrix on the cutoff under a held sine...")
    setup()
    sp(fixture.get("osc_engine", 10), 0)  # sine
    sp(fixture.get("filter_resonance", 32), 0.0)
    sp(fixture.get("env_attack", 40), 0.01)
    sp(fixture.get("env_sustain", 42), 1.0)
    slot0 = MOD_MATRIX_BASE
    sp(slot0, 0.0)
    sp(slot0 + 1, 0.0)
    sp(slot0 + 2, 1.0)
    # 20 Hz, as a wobble moves it: at 6 Hz the step a block was too small to
    # tell from the sine's own bend.
    sp(fixture.get("lfo_rate", 51), 20.0)
    sp(fixture.get("lfo_depth", 52), 1.0)
    time.sleep(0.05)
    adapter.note_on(HELD_NOTE, 100)  # 1047 Hz: the cutoff swings across it
    time.sleep(0.5)
    sig, sr = record_and_load(ws_send, "macro_matrix_lfo_cutoff", 2.5)
    adapter.note_off(HELD_NOTE)
    sp(slot0 + 2, 0.0)
    sp(fixture.get("lfo_depth", 52), 0.0)
    report(results, judge("4-MatrixLfoCutoff", [(sig, sr)]))

    for result in results:
        result.setdefault("gate", GATES.get(result["name"], "quality"))
    total = sum(r["objective_score"] for r in results)
    print(f"\n  Macro/ModMatrix Suite: {total:.1f}/{len(results)*10}")
    return results
