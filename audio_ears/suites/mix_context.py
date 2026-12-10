"""Mix-Context Suite — Filter quality in musical context.

Tests filter behavior when mixed with other elements:
  - Bass + Kick: low-frequency interaction, pumping, masking
  - Lead + Drums: cutoff automation audibility under percussion
  - Pad in Mix: chord stability with other instruments

Uses internally generated reference signals (sine/noise bursts) as stems
since we don't have external audio files.
"""
import time

import numpy as np

from ..core.calibrate import _record_with_action
from ..core.capture import record_and_load
from ..analyzers.objective import rms_db, find_spectral_peaks, audio_health_check
from ..core.levels import PLAIN_VOICE_RMS_DB, at_voice_level

# A plain voice (one saw at full velocity) has this level since 2026-11-21:
# 12 dB of room below full scale (#444). It was -7.9 dBFS before, and the
# levels a single voice has to reach stood at -20 and -15 dBFS: 12 and 7 dB
# below a plain voice. They are kept at that distance.
LOUD_ENOUGH_DB = PLAIN_VOICE_RMS_DB - 12.0
WELL_LEVELLED_DB = PLAIN_VOICE_RMS_DB - 7.0
# The chord of four in M3 is as loud as it was: each of its voices used to be
# turned down by 8.3 dB for sounding with three others, and is 9 dB lower
# now. The level it must not fall below stays where it stood.
NOT_FADING_DB = -30.0


def get_result_recording_map() -> dict[str, list[str]]:
    return {
        "M1-BassIntegrity": ["mix_bass"],
        "M2-LeadClarity": ["mix_lead"],
        "M3-ChordStability": ["mix_chord"],
        "M4-FormantContext": ["mix_formant"],
    }


def run_mix_context_suite(adapter, cal, use_ui: bool = False) -> list[dict]:
    """Run mix-context tests. Returns list of test results."""
    results = []
    adapter.internal_mode = not use_ui
    sp = adapter.set_param

    print("\n  ═══ MIX-CONTEXT SUITE ═══")

    # ── M1: Bass Filter in Low Register ──
    # Test: Ladder filter on low saw, heavy resonance — should not distort or lose fundamental
    print("  [M1] Bass Filter Integrity...")
    adapter.reset()
    sp(10, 1); sp(13, 1.0)  # Saw
    sp(30, 1)  # Ladder
    sp(31, 300); sp(32, 0.7); sp(33, 0.3)  # Low cutoff, high reso, some drive
    sp(5, 1.0); sp(40, 0.005); sp(42, 1.0); sp(43, 0.05)
    time.sleep(0.3)

    adapter.note_on(36, 100)  # C2
    time.sleep(0.8)
    sig, sr = record_and_load(adapter.ws_send, "mix_bass", 2.0)
    adapter.note_off(36)
    time.sleep(0.3)

    steady = sig[int(sr * 0.3):]
    rms = rms_db(steady)
    peaks = find_spectral_peaks(steady, sr, min_height_dB=at_voice_level(-30), min_distance_hz=50)
    # Check fundamental is present (C2 ≈ 65Hz)
    fund_peaks = [p for p in peaks if 50 < p[0] < 90]
    has_fund = len(fund_peaks) > 0
    h = audio_health_check(steady, sr, "M1-BassIntegrity")
    ok = rms > LOUD_ENOUGH_DB and has_fund and h["healthy"]
    score = 10 if (ok and h["healthy"]) else 3 if not h["healthy"] else 5
    detail = f"RMS={rms:.1f}dB fund={has_fund}"
    if not h["healthy"]: detail += f" | HEALTH: {', '.join(h['issues'])}"
    print(f"    RMS={rms:.1f}dB fund={'YES' if has_fund else 'NO'} health={'OK' if h['healthy'] else 'FAIL'}")
    results.append({"name": "M1-BassIntegrity", "objective_score": score, "passed": ok,
                     "gate": "premium", "detail": detail})

    # ── M2: Lead Clarity Under Modulation ──
    # The cutoff of the SVF swept under a held lead: the lead stays without
    # steps. (This test swept under a saw and counted "clicks": the measure
    # read the edges of the saw, 24 in every run, with the old level and the
    # new one, whatever the filter did. A sine has no edges of its own.)
    print("  [M2] Lead Clarity Under Modulation...")
    from ..analyzers.objective import swept_without_step, step_score
    adapter.reset()
    sp(10, 0); sp(13, 1.0)  # Sine
    sp(30, 0)  # SVF
    sp(31, 1000); sp(32, 0.4)
    sp(5, 1.0); sp(40, 0.005); sp(42, 1.0); sp(43, 0.05)
    time.sleep(0.3)

    adapter.note_on(84, 100)  # C6, 1047 Hz: the sweep begins at its corner
    time.sleep(0.5)

    # Record while sweeping cutoff
    def _lead_sweep():
        for i in range(50):
            sp(31, 1000 + (i / 49.0) * 10000)
            time.sleep(0.03)

    sig, sr = _record_with_action(
        lambda: record_and_load(adapter.ws_send, "mix_lead", 2.0),
        _lead_sweep,
        start_delay_s=0.2,
    )

    adapter.note_off(84)
    time.sleep(0.3)

    steady = sig[int(sr * 0.3):]
    rms = rms_db(steady)
    swept = swept_without_step(sig, sr)
    smooth = step_score(swept["worst"])
    h = audio_health_check(steady, sr, "M2-LeadClarity")
    ok = rms > LOUD_ENOUGH_DB and smooth >= 8 and h["healthy"]
    score = (smooth if rms > WELL_LEVELLED_DB else min(smooth, 8)) if ok else 3 if not h["healthy"] else 5
    detail = (f"RMS={rms:.1f}dB, 1 kHz to 11 kHz in 50 steps under a 1047 Hz sine: bend against the level at that moment "
              f"at most {swept['worst']:.2f} times what the sine itself does (at {swept['at_s']:.2f} s)")
    if not h["healthy"]: detail += f" | HEALTH: {', '.join(h['issues'])}"
    print(f"    RMS={rms:.1f}dB bend={swept['worst']:.2f} health={'OK' if h['healthy'] else 'FAIL'}")
    results.append({"name": "M2-LeadClarity", "objective_score": score, "passed": ok,
                     "gate": "premium", "detail": detail})

    # ── M3: Chord Stability Through Filter ──
    # Test: 4-note chord through SallenKey, must stay stable
    print("  [M3] Chord Stability In Mix...")
    adapter.reset()
    sp(10, 1); sp(13, 1.0)  # Saw
    sp(30, 7)  # SallenKey
    sp(31, 3000); sp(32, 0.5)
    sp(5, 0.7); sp(40, 0.005); sp(42, 1.0); sp(43, 0.05)
    time.sleep(0.3)

    chord = [48, 55, 60, 64]  # C minor 7
    adapter.note_on_many(chord, 80)
    time.sleep(0.8)

    sig, sr = record_and_load(adapter.ws_send, "mix_chord", 3.0)
    adapter.note_off_many(chord)
    time.sleep(0.3)

    steady = sig[int(sr * 0.3):]
    # Check stability: split into 3 segments and compare RMS
    seg_len = len(steady) // 3
    rms_segs = [rms_db(steady[i*seg_len:(i+1)*seg_len]) for i in range(3)]
    spread = max(rms_segs) - min(rms_segs)
    h = audio_health_check(steady, sr, "M3-ChordStability")
    ok = spread < 3 and all(r > NOT_FADING_DB for r in rms_segs) and h["healthy"]
    score = 10 if (spread < 1 and ok and h["healthy"]) else 8 if ok else 3 if not h["healthy"] else 5
    detail = f"spread={spread:.1f}dB"
    if not h["healthy"]: detail += f" | HEALTH: {', '.join(h['issues'])}"
    print(f"    spread={spread:.1f}dB health={'OK' if h['healthy'] else 'FAIL'} {'PASS' if ok else 'FAIL'}")
    results.append({"name": "M3-ChordStability", "objective_score": score, "passed": ok,
                     "gate": "premium", "detail": detail})

    # ── M4: Formant Vowel Recognition ──
    # Test: Can we still identify vowels through the filter with some signal?
    print("  [M4] Formant In Context...")
    adapter.reset()
    sp(10, 1); sp(13, 1.0)  # Saw (richer than noise)
    sp(30, 3)  # Formant
    sp(31, 1000); sp(32, 0.0)  # Vowel A
    sp(5, 1.0); sp(40, 0.005); sp(42, 1.0); sp(43, 0.05)
    time.sleep(0.3)

    adapter.note_on(60, 100)
    time.sleep(0.8)
    sig, sr = record_and_load(adapter.ws_send, "mix_formant", 1.5)
    adapter.note_off(60)
    time.sleep(0.3)

    steady = sig[int(sr * 0.3):]
    peaks = find_spectral_peaks(steady, sr, min_height_dB=at_voice_level(-30), min_distance_hz=100)
    # Look for formant peaks near expected A vowel (F1≈730, F2≈1090)
    f1_candidates = [p for p in peaks if 500 < p[0] < 950]
    f2_candidates = [p for p in peaks if 900 < p[0] < 1300]
    has_f1 = len(f1_candidates) > 0
    has_f2 = len(f2_candidates) > 0
    h = audio_health_check(steady, sr, "M4-FormantContext")
    ok = has_f1 and has_f2 and h["healthy"]
    score = 10 if (ok and h["healthy"]) else 5 if (has_f1 or has_f2) else 3 if not h["healthy"] else 0
    detail = f"F1={has_f1} F2={has_f2}"
    if not h["healthy"]: detail += f" | HEALTH: {', '.join(h['issues'])}"
    print(f"    F1={'YES' if has_f1 else 'NO'} F2={'YES' if has_f2 else 'NO'} health={'OK' if h['healthy'] else 'FAIL'}")
    results.append({"name": "M4-FormantContext", "objective_score": score, "passed": ok,
                     "gate": "premium", "detail": detail})

    adapter.reset()
    for r in results:
        r.setdefault("suite", "mix_context")
        r.setdefault("class", "premium_check")
    passed = sum(1 for r in results if r["passed"])
    print(f"  ═══ MIX-CONTEXT: {passed}/{len(results)} passed ═══")
    return results
