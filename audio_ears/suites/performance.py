"""Performance test suite — CPU load, polyphony, stability."""
import time
import numpy as np
from ..core.capture import record_and_load, SAMPLE_RATE
from ..core.transport import TransportAdapter
from ..analyzers.objective import rms_db, detect_clicks


def get_result_recording_map() -> dict[str, list[str]]:
    """The recording of each test, for the judgement of its UR22 copy (gate D, #538). Every test of this
    suite makes sound (8, 32, 64 voices held): none of them measures time alone."""
    return {f"{count}v-Stability": [f"perf_{count}v"] for count in VOICE_COUNTS}


VOICE_COUNTS = (8, 32, 64)


def run_performance_suite(adapter: TransportAdapter, calibration: dict) -> list[dict]:
    """Run performance sub-tests at various polyphony levels."""
    fixture = adapter.fixture
    ws_send = adapter.ws_send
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

    voice_counts = list(VOICE_COUNTS)

    for count in voice_counts:
        print(f"\n  [{voice_counts.index(count)+1}/{len(voice_counts)}] {count} Voices...")
        setup()
        # The volume goes down with the root of the number of voices, as a
        # player turns it down for a chord this large. The engine used to do
        # that by itself for every voice; it no longer does (#444), and at
        # volume 1 the sum of 48 keys is 4 dB over full scale: this test
        # would then judge what the output stage does with it (measured:
        # two "unexpected onsets" in 2.3 s that are not there at a quarter of
        # the volume, with the same envelope), not whether the voices hold.
        # The levels are within 2 dB of what they were.
        volume = min(1.0, 2.0 / np.sqrt(count))
        sp(fixture.get("master_volume", 5), volume)
        # Play N voices
        base = 36
        for n in range(count):
            adapter.note_on(base + (n % 48), 80)
            time.sleep(0.005)
        time.sleep(1.0)

        sig, sr = record_and_load(ws_send, f"perf_{count}v", 2.0)

        # All notes off
        for n in range(count):
            adapter.note_off(base + (n % 48))
            time.sleep(0.005)

        rms = rms_db(sig)
        has_nan = bool(np.any(np.isnan(sig)))
        has_inf = bool(np.any(np.isinf(sig)))
        clicks = detect_clicks(sig, sr)

        stable = not has_nan and not has_inf and rms > -60
        print(f"    RMS={rms:.1f}dB, NaN={has_nan}, Inf={has_inf}, clicks={clicks['click_count']}")
        score = 10 if stable and not clicks["has_clicks"] else 7 if stable else 3
        results.append({"name": f"{count}v-Stability", "objective_score": score,
                         "passed": stable, "gate": "quality", "detail": f"RMS={rms:.1f}dB clicks={clicks['click_count']} at volume {volume:.2f}"})

    sp(fixture.get("master_volume", 5), 1.0)

    total = sum(r["objective_score"] for r in results)
    print(f"\n  Performance Suite: {total:.1f}/{len(results)*10}")
    return results
