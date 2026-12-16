"""Macro / Mod Matrix test suite — routing, ranges, modulation latency."""
import threading
import time
import numpy as np
from ..core.capture import record_and_load, SAMPLE_RATE
from ..core.transport import TransportAdapter
from ..analyzers.objective import level_swing_db, rms_db, step_score, swept_without_step
from ..analyzers.perceptual import measure_motion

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


def get_result_recording_map() -> dict[str, list[str]]:
    """Map the scored tests to the recordings that represent them."""
    return {
        "1-CutoffSweep": ["macro_cutoff_sweep"],
        "2-ResoSweep": ["macro_reso_sweep"],
        "3-VolSweep": ["macro_vol_sweep"],
        "4-MatrixLfoCutoff": ["macro_matrix_lfo_cutoff"],
    }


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
    adapter.note_on(84, 100)  # 1047 Hz: the sweep passes it
    time.sleep(0.5)
    sig, sr = record_during_ramps("macro_cutoff_sweep", 2.5, [(fixture.get("filter_cutoff", 31), 200, 10000, 2.0, 40)])
    adapter.note_off(84)
    swept = swept_without_step(sig, sr)
    score = step_score(swept["worst"])
    ok = score >= 8
    print(f"    bend against the level at that moment: at most {swept['worst']:.2f} times what the sine itself does "
          f"(at {swept['at_s']:.2f} s) {'PASS' if ok else 'FAIL'}")
    results.append({"name": "1-CutoffSweep", "objective_score": score, "passed": ok,
                     "detail": f"200 Hz to 10 kHz in 40 steps under a 1047 Hz sine: bend against the level at that "
                               f"moment at most {swept['worst']:.2f} times what the sine itself does (at {swept['at_s']:.2f} s)"})

    def swept_sine(name: str, what: str, sig, sr):
        """The score of a control moved under a held sine; 0 when it never reached the sound."""
        swept, swing_db = swept_without_step(sig, sr, beside_s=0.05), level_swing_db(sig, sr)
        score = step_score(swept["worst"]) if swing_db >= 1.0 else 0
        detail = (f"{what}: level swings by {swing_db:.1f} dB, bend at most {swept['worst']:.2f} times what the sine "
                  f"itself does (at {swept['at_s']:.2f} s)")
        print(f"    {detail} {'PASS' if score >= 8 else 'FAIL'}")
        results.append({"name": name, "objective_score": score, "passed": score >= 8, "detail": detail})

    # 2 and 3 as 1: under a saw the click detector read the saw's edges or,
    # blind to anything under 50 times the usual step, nothing at all.
    print("\n  [2/4] Resonance swept under a held sine...")
    setup()
    sp(fixture.get("osc_engine", 10), 0)
    adapter.note_on(72, 100)  # 523 Hz under a cutoff of 1 kHz: the resonance lifts it by some dB
    time.sleep(0.5)
    sig, sr = record_during_ramps("macro_reso_sweep", 2.5, [(fixture.get("filter_resonance", 32), 0.0, 0.9, 2.0, 40)])
    adapter.note_off(72)
    swept_sine("2-ResoSweep", "resonance 0 to 0.9 in 40 steps under a 523 Hz sine", sig, sr)

    # Down to a tenth, not to nothing: where the level is zero there is no
    # wave to hold a bend against. In steps of 1 dB: at equal steps of 0.045
    # the first would be half the level itself, and bend the sine by itself.
    # Not covered, for want of a measure: the way down to nothing and up again.
    print("\n  [3/4] Volume swept under a held sine...")
    setup()
    sp(fixture.get("osc_engine", 10), 0)
    sp(fixture.get("osc_level", 13), 0.1)
    adapter.note_on(72, 100)
    time.sleep(0.5)
    sig, sr = record_during_ramps("macro_vol_sweep", 2.5, [
        (fixture.get("osc_level", 13), 0.1, 1.0, 1.0, 20),
        (fixture.get("osc_level", 13), 1.0, 0.1, 1.0, 20),
    ], even_db=True)
    adapter.note_off(72)
    swept_sine("3-VolSweep", "level 0.1 to 1 and back in 40 steps of 1 dB under a 523 Hz sine", sig, sr)
    sp(fixture.get("osc_engine", 10), 1)

    # 4: An LFO through the matrix on the cutoff leaves no steps. The matrix
    # gave its targets once a block, and the cutoff stepped every 2.7 ms
    # where the LFO's own route to it (lfo_env, 3-Smoothness) runs per sample
    # (#532). Slot 0: LFO 1 (source 0) to the cutoff (target 0).
    print("\n  [4/4] LFO through the matrix on the cutoff under a held sine...")
    from .lfo_env import envelope_of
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
    adapter.note_on(84, 100)  # 1047 Hz: the cutoff swings across it
    time.sleep(0.5)
    sig, sr = record_and_load(ws_send, "macro_matrix_lfo_cutoff", 2.5)
    adapter.note_off(84)
    sp(slot0 + 2, 0.0)
    sp(fixture.get("lfo_depth", 52), 0.0)
    swept = swept_without_step(sig, sr)
    level = envelope_of(sig, sr)[int(0.1 * sr): -int(0.1 * sr)]
    swing_db = float(20.0 * np.log10(level.max() / max(level.min(), 1e-9)))
    score = step_score(swept["worst"]) if swing_db >= 1.0 else 0
    ok = score >= 8
    print(f"    the level swings by {swing_db:.1f} dB; bend against the level at that moment at most "
          f"{swept['worst']:.2f} times what the sine itself does {'PASS' if ok else 'FAIL'}")
    results.append({"name": "4-MatrixLfoCutoff", "objective_score": score, "passed": ok,
                     "detail": f"LFO at 20 Hz through the matrix on the cutoff under a 1047 Hz sine: level swings by "
                               f"{swing_db:.1f} dB, bend at most {swept['worst']:.2f} times what the sine itself does"})

    for result in results:
        result.setdefault("gate", GATES.get(result["name"], "quality"))
    total = sum(r["objective_score"] for r in results)
    print(f"\n  Macro/ModMatrix Suite: {total:.1f}/{len(results)*10}")
    return results
