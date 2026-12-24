"""Long-Run / Stress Suite — 5-10 min sustained load, many voices, modulation sweeps.

Tests:
  - High voice count (16+ simultaneous notes)
  - Rapid parameter automation
  - Preset switching under load
  - CPU load stability (must not increase over time)
  - No XRuns, no clicks, no silence gaps
"""
import threading
import time

import numpy as np

from ..core.calibrate import _record_with_action
from ..core.capture import record_and_load
from ..core.reading import TARGET
from ..analyzers.objective import rms_db, audio_health_check, hf_bursts, level_swing_db, step_score, swept_without_step


# S4: four segments of 15 s, one minute in all, each with the same cycle of
# cutoff and resonance running while it is recorded.
LONG_RUN_SEGMENTS = 4
LONG_RUN_SEGMENT_S = 15.0
LONG_RUN_CYCLE_S = 3.0
# Each segment holds five whole cycles of the same sweep, so the segments
# sound alike but for the timing of the WebSocket; 1 dB between them is
# already a change of the sound, not of the timing.
LONG_RUN_SPREAD_DB = 1.0
# The sweep crosses the note (C4, 262 Hz): its level must move within each
# segment, or nothing was modulated while it was recorded.
LONG_RUN_MOVED_DB = 6.0


def moved_db(signal: np.ndarray, sr: int, window_s: float = 0.05) -> float:
    """How far the level of 50 ms windows moves: 95th against 5th percentile, in dB."""
    win = max(1, int(sr * window_s))
    n = len(signal) // win
    if n < 4:
        return 0.0
    frames = np.asarray(signal[: n * win], dtype=np.float64).reshape(n, win)
    levels = 10 * np.log10(np.mean(frames ** 2, axis=1) + 1e-20)
    return float(np.percentile(levels, 95) - np.percentile(levels, 5))


def moved_throughout_db(signal: np.ndarray, sr: int) -> float:
    """How far the level moves in the cycle of the sweep in which it moves least; what is left at the end counts with the last."""
    cycle = int(LONG_RUN_CYCLE_S * sr)
    starts = [*range(0, len(signal) - cycle + 1, cycle), len(signal) - cycle] if len(signal) >= cycle else [0]
    return min(moved_db(signal[start:start + cycle], sr) for start in starts)


def judge_long_run(takes: list[tuple[np.ndarray, int]]) -> dict:
    """S4 from its recordings: healthy, as loud as each other, without a step, and modulated while each was recorded."""
    rms_values, seg_issues, seg_bends, seg_moved = [], [], [], []
    seconds = [len(sig) / sr for sig, sr in takes]
    for seg, (sig, sr) in enumerate(takes):
        steady = sig[int(sr * 0.3):]
        rms_values.append(rms_db(steady))
        seg_moved.append(moved_throughout_db(steady, sr))
        hs = audio_health_check(steady, sr, f"S4-LongRun-{seg}")
        if not hs["healthy"]:
            seg_issues.append(f"segment {seg}: {', '.join(hs['issues'])}")
        seg_bends.append(swept_without_step(steady, sr, beside_s=0.05)["worst"])

    rms_spread = max(rms_values) - min(rms_values)
    healthy = not seg_issues
    whole = len(takes) == LONG_RUN_SEGMENTS and min(seconds) >= 0.9 * LONG_RUN_SEGMENT_S
    modulated = all(m >= LONG_RUN_MOVED_DB for m in seg_moved)
    long_ok = (rms_spread < LONG_RUN_SPREAD_DB and all(r > -40 for r in rms_values) and healthy
               and modulated and whole)
    score = 3 if not healthy else step_score(max(seg_bends)) if long_ok else 5
    long_ok = long_ok and score >= TARGET
    detail = (f"{sum(seconds):.0f}s, spread={rms_spread:.2f}dB over "
              f"{len(rms_values)} segments, bend at most {', '.join(f'{b:.2f}' for b in seg_bends)} times what the sine itself does, "
              f"level moved at least {', '.join(f'{m:.1f}' for m in seg_moved)} dB in each cycle")
    if not whole: detail += f" | {len(takes)} recordings, the shortest of {min(seconds):.1f}s: {LONG_RUN_SEGMENTS} of {LONG_RUN_SEGMENT_S:.0f}s were asked for"
    if seg_issues: detail += f" | HEALTH: {'; '.join(seg_issues)}"
    return {"name": "S4-LongRun", "objective_score": score, "passed": long_ok,
            "gate": "rt_safety", "detail": detail,
            "segment_rms_db": [round(r, 2) for r in rms_values],
            "segment_moved_db": [round(m, 1) for m in seg_moved]}


def long_run(adapter) -> dict:
    """S4: one minute of one note, its cutoff and resonance moving while it is recorded.

    The sweep used to run between the recordings, the segments had other settings each, the health was read on the last
    one and the minute was 33 s."""
    sp = adapter.set_param
    adapter.reset()
    sp(10, 0); sp(13, 1.0); sp(30, 1); sp(31, 2000); sp(32, 0.5)  # sine, ladder
    time.sleep(0.2)
    adapter.note_on(60, 100)
    time.sleep(1.0)

    stop = threading.Event()

    def _modulate():
        t0 = time.time()
        while not stop.is_set():
            phase = ((time.time() - t0) % LONG_RUN_CYCLE_S) / LONG_RUN_CYCLE_S
            tri = 1.0 - abs(2.0 * phase - 1.0)
            # In octaves, as a cutoff is turned: linear in Hz the sweep
            # spent 4 % of its time under 300 Hz, where the note fades.
            sp(31, 150.0 * (4000.0 / 150.0) ** tri)
            sp(32, 0.1 + tri * 0.7)
            time.sleep(0.05)

    modulator = threading.Thread(target=_modulate, daemon=True)
    modulator.start()
    takes = []
    try:
        for seg in range(LONG_RUN_SEGMENTS):
            takes.append(record_and_load(adapter.ws_send, f"stress_long_{seg}", LONG_RUN_SEGMENT_S))
    finally:
        stop.set()
        modulator.join(timeout=2.0)
        adapter.note_off(60)  # a take that breaks off leaves no note to the next test
    time.sleep(0.3)
    return judge_long_run(takes)


def get_result_recording_map() -> dict[str, list[str]]:
    return {
        "S1-HighVoice": ["stress_16voice"],
        "S2-Automation": ["stress_automation"],
        "S3-FilterSwitch": ["stress_switch"],
        "S4-LongRun": [f"stress_long_{seg}" for seg in range(LONG_RUN_SEGMENTS)],
        "S5-StalledClient": ["stress_stalled"],
    }


def run_stress_suite(
    adapter,
    cal,
    duration_minutes: float = 5.0,
    use_ui: bool = False,
) -> list[dict]:
    """Run stress test. Returns list of test results."""
    results = []
    adapter.internal_mode = not use_ui
    sp = adapter.set_param

    print("\n  ═══ STRESS SUITE ═══")

    # Reset
    adapter.reset()
    time.sleep(0.5)

    # ── 1. High Voice Count ──
    print("  [S1] High Voice Count (16 voices)...")
    sp(5, 0.5)  # master level moderate
    sp(10, 0)   # sine — saw resets false-trigger click detection
    sp(13, 1.0)
    sp(30, 0)   # SVF filter
    sp(31, 2000)
    sp(32, 0.3)
    time.sleep(0.3)

    # Play 16 notes (C2 to C5)
    notes = [36, 39, 43, 48, 51, 55, 60, 63, 67, 72, 75, 79, 84, 87, 91, 96]
    for n in notes:
        adapter.note_on(n, 80)
    time.sleep(1.0)

    sig, sr = record_and_load(adapter.ws_send, "stress_16voice", 3.0)
    for n in notes:
        adapter.note_off(n)
    time.sleep(0.3)

    steady = sig[int(sr * 0.3):]
    h = audio_health_check(steady, sr, "S1-HighVoice")
    rms = rms_db(steady)
    # Sixteen sines, the highest at 2093 Hz: above 6 kHz there is nothing but
    # what a jump puts there. (The step detector wanted a jump of about the
    # whole height of the sound, and ten of them were let through.)
    click_count = len(hf_bursts(steady, sr))
    voice_ok = rms > -40 and click_count == 0 and h["healthy"]
    score = 3 if not h["healthy"] else 10 if voice_ok and rms > -30 else 8 if rms > -40 and click_count <= 1 else 5
    detail = f"16 voices, RMS={rms:.1f}dB, {click_count} clicks"
    if not h["healthy"]:
        detail += f" | HEALTH: {', '.join(h['issues'])}"
    print(f"    RMS={rms:.1f}dB clicks={click_count} health={'OK' if h['healthy'] else 'FAIL'} {'PASS' if voice_ok else 'FAIL'}")
    results.append({"name": "S1-HighVoice", "objective_score": score, "passed": voice_ok,
                     "gate": "rt_safety", "detail": detail})

    # ── 2. Rapid Parameter Automation ──
    print("  [S2] Rapid Parameter Automation...")
    adapter.reset()
    sp(10, 0); sp(13, 1.0); sp(30, 0); sp(31, 1000); sp(32, 0.5)  # sine
    time.sleep(0.2)
    adapter.note_on(60, 100)
    time.sleep(0.5)

    def _automation_sweep():
        for i in range(100):
            sp(31, 200 + (i / 99.0) * 15000)
            sp(32, (i % 50) / 49.0 * 0.95)
            time.sleep(0.02)

    sig, sr = _record_with_action(
        lambda: record_and_load(adapter.ws_send, "stress_automation", 3.0),
        _automation_sweep,
        start_delay_s=0.2,
    )

    adapter.note_off(60)
    time.sleep(0.3)

    steady = sig[int(sr * 0.3):]
    h = audio_health_check(steady, sr, "S2-Automation")
    rms = rms_db(steady)
    swept, swing_db = swept_without_step(sig, sr, beside_s=0.05), level_swing_db(sig, sr)
    score = 3 if not h["healthy"] else step_score(swept["worst"]) if rms > -40 and swing_db >= 1.0 else 0
    auto_ok = score >= TARGET
    detail = (f"100 changes of cutoff and resonance under a 262 Hz sine: level swings by {swing_db:.1f} dB, bend at most "
              f"{swept['worst']:.2f} times what the sine itself does (at {swept['at_s']:.2f} s)")
    if not h["healthy"]: detail += f" | HEALTH: {', '.join(h['issues'])}"
    print(f"    RMS={rms:.1f}dB {detail} {'PASS' if auto_ok else 'FAIL'}")
    results.append({"name": "S2-Automation", "objective_score": score, "passed": auto_ok,
                     "gate": "rt_safety", "detail": detail})

    # ── 3. Filter Type Switching Under Load ──
    print("  [S3] Filter Switching Under Load...")
    adapter.reset()
    sp(10, 0); sp(13, 1.0); sp(31, 1500); sp(32, 0.4)  # sine
    time.sleep(0.2)
    # Play chord
    for n in [48, 55, 60, 64, 67]:
        adapter.note_on(n, 90)
    time.sleep(0.5)

    def _filter_switches():
        for i in range(40):
            sp(30, i % 8)  # cycle through all 8 filter types
            time.sleep(0.05)

    sig, sr = _record_with_action(
        lambda: record_and_load(adapter.ws_send, "stress_switch", 3.0),
        _filter_switches,
        start_delay_s=0.2,
    )

    for n in [48, 55, 60, 64, 67]:
        adapter.note_off(n)
    time.sleep(0.3)

    steady = sig[int(sr * 0.05):]
    h = audio_health_check(steady, sr, "S3-FilterSwitch")
    rms = rms_db(steady)
    # The chord's partials lie under 400 Hz: a switch that jumps shows as a
    # burst above 6 kHz. Level and finiteness alone passed 40 hard jumps
    # (#538, A11).
    bursts = hf_bursts(steady, sr)
    switch_ok = rms > -40 and np.all(np.isfinite(steady)) and h["healthy"] and not bursts
    score = 10 if switch_ok else 3 if not h["healthy"] else 5 if len(bursts) > 2 else 8
    loudest = min((b["under_signal_db"] for b in bursts), default=None)
    detail = f"40 type switches, RMS={rms:.1f}dB, {len(bursts)} clicks"
    if loudest is not None:
        detail += f" (loudest {loudest:.0f} dB under the signal)"
    if not h["healthy"]: detail += f" | HEALTH: {', '.join(h['issues'])}"
    print(f"    {detail} health={'OK' if h['healthy'] else 'FAIL'} {'PASS' if switch_ok else 'FAIL'}")
    results.append({"name": "S3-FilterSwitch", "objective_score": score, "passed": switch_ok,
                     "gate": "rt_safety", "detail": detail, "clicks": len(bursts),
                     "click_times_s": [round(b["time_s"], 3) for b in bursts]})

    # ── 4. Long-Run Stability ──
    print(f"  [S4] Long-Run Stability ({LONG_RUN_SEGMENTS * LONG_RUN_SEGMENT_S:.0f}s, modulated while recorded)...")
    results.append(long_run(adapter))
    print(f"    {results[-1]['detail']} {'PASS' if results[-1]['passed'] else 'FAIL'}")

    # ── 5. A client that stops reading ──
    # A connection that never reads fills up and is dropped by the engine.
    # The engine used to close its socket while the entry stayed in the
    # client list; the descriptor number went to the next capture file and
    # the metering frames (20 per second, 4140 bytes) were written into every
    # recording from then on. Recordings came out 21 % too long.
    print("  [S5] Stalled client (a connection that never reads)...")
    import json
    import socket
    from ..core.capture import record_raw, load_capture
    from ..core.ws import ws_connect, ws_send_text, start_drain

    sp(10, 0)
    sp(13, 1.0)
    flush_ui = getattr(adapter, "flush_ui", None)
    if callable(flush_ui):
        flush_ui()
    time.sleep(0.2)
    # This test is about the engine and its clients, not about the UI path:
    # the note is sent directly. The connection of the UI test client reads
    # nothing meanwhile either, so the engine drops it as well; it is
    # connected again afterwards.
    was_internal = adapter.internal_mode
    adapter.internal_mode = True
    stalled = ws_connect()
    # The receive buffer of this client is held at about 400 KB. Left to
    # itself the kernel lets it grow as fast as the path allows: through a
    # tunnel it stays at a few megabytes, on the loopback device it reaches
    # 33 MB, and then 12 MB never fill it and the engine has no reason to
    # drop anyone. (Not smaller either: below two segments of the loopback
    # device the kernel no longer announces that room has become free.)
    stalled.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 524288)
    feeder = ws_connect()
    start_drain(feeder)
    # A relayed message goes to every client. 240 of them are 12 MB, more
    # than the buffers between the engine (at most 4 MB of send buffer) and a
    # client that reads nothing.
    filler = json.dumps({"cmd": "ui_test_result", "action": "noop", "ok": True, "pad": "x" * 50_000})
    sent_mb = 0.0
    for _ in range(240):
        try:
            ws_send_text(feeder, filler)
        except Exception:
            break
        sent_mb += len(filler) / 1e6
        time.sleep(0.01)
    time.sleep(1.5)

    adapter.note_on(60, 90)
    time.sleep(0.4)
    path = record_raw(adapter.ws_send, "stress_stalled", 1.0)
    adapter.note_off(60)
    left, right, sr = load_capture(path)
    expected_frames = int(round(1.3 * sr))  # the engine records 0.3 s more than asked
    length_ok = len(left) == expected_frames
    sig = ((left + right) * 0.5).astype(np.float32)
    h = audio_health_check(sig, sr, "stalled")

    # Was the client dropped? Then its queued data ends with the end of the
    # stream. The engine has shut the connection down long before; what is
    # still queued on its side (up to 4 MB) arrives only as fast as the
    # kernel probes a window that stood at zero for seconds, so the wait for
    # the end is long. Measured on the appliance: 3 MB and the end within
    # 12 s, nothing within 2 s.
    dropped = False
    stalled.settimeout(15.0)
    try:
        while True:
            if not stalled.recv(1 << 20):
                dropped = True
                break
    except (socket.timeout, OSError):
        pass
    for conn in (stalled, feeder):
        try:
            conn.close()
        except Exception:
            pass
    adapter.internal_mode = was_internal
    ui_client = getattr(adapter, "client", None)
    if ui_client is not None and hasattr(ui_client, "reconnect"):
        try:
            ui_client.reconnect()
        except Exception as exc:
            print(f"    UI test client did not reconnect: {exc}")

    stalled_ok = length_ok and h["healthy"] and dropped
    score = 10 if stalled_ok else 5 if (length_ok and h["healthy"]) else 0
    detail = (f"{len(left)} frames (expected {expected_frames}), "
              f"client {'dropped' if dropped else 'NOT dropped'} after {sent_mb:.0f} MB")
    if not h["healthy"]: detail += f" | HEALTH: {', '.join(h['issues'])}"
    print(f"    {detail} {'PASS' if stalled_ok else 'FAIL'}")
    results.append({"name": "S5-StalledClient", "objective_score": score, "passed": stalled_ok,
                     "gate": "rt_safety", "detail": detail})

    adapter.reset()
    for r in results:
        r.setdefault("suite", "stress")
        r.setdefault("class", "rt_check")
    print(f"  ═══ STRESS: {sum(1 for r in results if r['passed'])}/{len(results)} passed ═══")
    return results
