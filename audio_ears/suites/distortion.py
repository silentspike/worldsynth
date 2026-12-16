"""Distortion test suite — THD, IMD, aliasing, harshness, noise floor."""
import time
import numpy as np
from ..core.capture import record_and_load, SAMPLE_RATE
from ..core.transport import TransportAdapter
from ..core.levels import at_voice_gain
from ..core.loop_verdicts import judge_copies
from ..core.reading import TARGET
from ..analyzers.objective import (
    rms_db, measure_thd, measure_aliasing,
    measure_noise_floor, measure_dynamic_range,
)
from ..analyzers.perceptual import measure_harshness, measure_fatness


def off_period_peaks(signal: np.ndarray, sr: int, f0: float, max_periods: int = 60) -> np.ndarray:
    """For every period of a held tone: how far it is, at most, from the tone a few periods before.

    A wave driven hard has edges of its own in every period, and a detector
    of steep samples counts each of them. What a click is, is a sample that
    is not what it was a period ago. The comparison is made over the number
    of periods (up to `max_periods`) that comes nearest to a whole number of
    samples; what the remaining fraction of a sample leaves is the same in
    every period, and a click stands out of it.
    """
    period = sr / f0
    count = min(range(1, max_periods + 1), key=lambda k: abs(k * period - round(k * period)))
    lag = int(round(count * period))
    residual = np.abs(signal[lag:].astype(np.float64) - signal[:-lag].astype(np.float64))
    step = int(round(period))
    return residual[:len(residual) // step * step].reshape(-1, step).max(axis=1)


# Which gate reads each test, and the recordings that stand for it (the UR22
# copies of these are compared). Without both, no gate read this suite and
# its loopback was never compared (#538 A3).
GATES = {
    "1-THDvsDrive": "quality",
    "2-Aliasing": "hard",
    "3-DCShift": "hard",
    "4-Harshness": "quality",
    "5-NoiseFloor": "quality",
    "6-ClickFree": "hard",
}


def get_result_recording_map() -> dict[str, list[str]]:
    """Map the scored tests to the recordings that represent them."""
    return {
        "1-THDvsDrive": [f"dist_thd_d{d:.1f}" for d in (0.0, 0.3, 0.6, 1.0)],
        "2-Aliasing": ["dist_alias_clean", "dist_alias_driven"],
        "3-DCShift": ["dist_dc_shift"],
        "4-Harshness": ["dist_harshness_clean", "dist_harshness"],
        "5-NoiseFloor": ["dist_nf_clean", "dist_nf_driven"],
        "6-ClickFree": ["dist_clicks_extreme"],
    }


def harshness_score(clean: dict, driven: dict) -> tuple[int, float, int]:
    """Score, lift of 2-6 kHz in dB and narrow peaks added by the drive."""
    lift = float(driven["harsh_ratio_db"] - clean["harsh_ratio_db"])
    added = max(0, int(driven["narrow_peaks_2_6k"]) - int(clean["narrow_peaks_2_6k"]))
    if lift <= 3.0 and added == 0:
        return 10, lift, added
    if lift <= 6.0 and added <= 1:
        return 9, lift, added
    if lift <= 10.0 and added <= 3:
        return 7, lift, added
    return 4, lift, added


def judge_harshness(takes: list[tuple[np.ndarray, int]]) -> dict:
    """The saw without drive and with all of it, inside the engine or their copies over the loop."""
    (clean, sr), (driven, driven_sr) = takes
    without, with_drive = measure_harshness(clean[int(sr * 0.3):], sr), measure_harshness(driven[int(driven_sr * 0.3):], driven_sr)
    score, lift, added = harshness_score(without, with_drive)
    return {"objective_score": score, "detail": f"lift {lift:+.1f}dB over no drive, {added} narrow peaks added",
            "perceptual_raw": {"harshness": with_drive, "clean": without}}


def score_ur22_semantic(results: list[dict], calibration: dict) -> None:
    """The harshness on its copies by the rule of the capture; the lower score stands.

    A narrow peak counts from a level inside the engine on, so the gain of the loop is taken out first;
    where it was not measured there is nothing to count from.
    """
    from ..core.capture import calibration_offsets_db
    if calibration_offsets_db(calibration) is None:
        for result in results:
            if result.get("name") == "4-Harshness":
                result.update(ur22_semantic=True, ur22_score=0.0, ur22_detail="not judged: the level of the loop was not calibrated")
        return
    gain = 10.0 ** (float(calibration["gain_offset_db"]) / 20.0)
    through_ui = any(str(entry.get("name", "")).startswith("ui_") for result in results for entry in result.get("ur22_recordings") or [])
    takes = [("ui_" if through_ui else "") + name for name in get_result_recording_map()["4-Harshness"]]
    judge_copies(results, calibration, {"4-Harshness": (takes, lambda copies: judge_harshness([(take / gain, sr) for take, sr in copies]))})


def run_distortion_suite(adapter: TransportAdapter, calibration: dict) -> list[dict]:
    """Run distortion sub-tests."""
    fixture = adapter.fixture
    ws_send = adapter.ws_send
    results = []

    def sp(param_id, value):
        """Send param via raw WS."""
        adapter.set_param(param_id, value)
    osc_engine = fixture.get("osc_engine", 10)
    osc_level = fixture.get("osc_level", 13)
    dist_drive = fixture.get("fx_distortion_drive", 71)
    dist_mix = fixture.get("fx_distortion_mix", 72)
    dist_tone = fixture.get("fx_distortion_tone", 73)
    dist_mode = fixture.get("fx_distortion_mode", 82)

    def setup(wave=0, drive=0.0, mix=1.0):
        sp(osc_engine, wave)
        sp(osc_level, 1.0)
        sp(fixture.get("osc2_level", 18), 0.0)
        sp(fixture.get("filter_cutoff", 31), 20000)
        sp(fixture.get("filter_resonance", 32), 0.0)
        sp(dist_drive, drive)
        sp(dist_mix, mix)
        sp(fixture.get("fx_reverb_mix", 61), 0.0)
        sp(fixture.get("fx_delay_mix", 65), 0.0)
        time.sleep(0.02)

    def play_and_record(name, note=69, dur=1.5):
        adapter.note_on(note, 100)
        sig, s = record_and_load(ws_send, name, dur)
        adapter.note_off(note)
        time.sleep(0.1)
        return sig, s

    # ── 1: THD at different drive levels ─────────────────────────
    print("\n  [1/6] THD vs Drive...")
    thd_by_drive = {}
    for drive_val in [0.0, 0.3, 0.6, 1.0]:
        setup(wave=0, drive=drive_val, mix=1.0)  # sine
        sig, s = play_and_record(f"dist_thd_d{drive_val:.1f}", note=69)
        thd = measure_thd(sig[int(s*0.3):], s, 440.0)
        thd_by_drive[drive_val] = thd.get("thd_pct", 0)
        print(f"    drive={drive_val:.1f}: THD={thd.get('thd_pct',0):.3f}%")
    # Score: THD should increase monotonically with drive
    monotonic = all(thd_by_drive[d1] <= thd_by_drive[d2] + 0.001
                    for d1, d2 in zip([0.0, 0.3, 0.6], [0.3, 0.6, 1.0]))
    score = 10 if monotonic else 6
    results.append({"name": "1-THDvsDrive", "objective_score": score, "passed": monotonic,
                     "detail": str({f"d{k:.1f}": f"{v:.3f}%" for k, v in thd_by_drive.items()})})

    # ── 2: Aliasing clean vs driven ──────────────────────────────
    print("\n  [2/6] Aliasing clean vs driven...")
    setup(wave=0, drive=0.0, mix=0.0)  # bypass
    sig_clean, s = play_and_record("dist_alias_clean", note=84)  # C6
    alias_clean = measure_aliasing(sig_clean[int(s*0.3):], s)
    setup(wave=0, drive=1.0, mix=1.0)
    sig_driven, s = play_and_record("dist_alias_driven", note=84)
    alias_driven = measure_aliasing(sig_driven[int(s*0.3):], s)
    print(f"    Clean: {alias_clean['rejection_db']:.1f}dB, Driven: {alias_driven['rejection_db']:.1f}dB")
    # Driven will have worse aliasing (harmonics from saturation)
    score = 10 if alias_driven["rejection_db"] > 50 else 7 if alias_driven["rejection_db"] > 30 else 4
    results.append({"name": "2-Aliasing", "objective_score": score, "passed": alias_driven["rejection_db"] > 30,
                     "detail": f"clean={alias_clean['rejection_db']:.1f}dB driven={alias_driven['rejection_db']:.1f}dB"})

    # ── 3: DC Shift ──────────────────────────────────────────────
    print("\n  [3/6] DC Shift...")
    setup(wave=1, drive=1.0, mix=1.0)  # saw through heavy drive
    sig, s = play_and_record("dist_dc_shift", note=60)
    steady = sig[int(s*0.3):] if len(sig) > int(s*0.3) else sig
    dc = float(np.mean(steady))
    ok = abs(dc) < at_voice_gain(0.05)
    print(f"    DC offset with drive=1.0: {dc:.6f} {'PASS' if ok else 'FAIL'}")
    score = 10 if ok else 5
    results.append({"name": "3-DCShift", "objective_score": score, "passed": ok,
                     "detail": f"DC={dc:.6f}"})

    # ── 4: Harshness ─────────────────────────────────────────────
    # Against the same saw without drive: how much the drive lifts the band
    # of 2 to 6 kHz against the whole, and the narrow peaks it adds there (a
    # resonance that rings). It was a fixed 8 that measured nothing (#538,
    # A14). The bounds of 3, 6 and 10 dB are set, not calibrated by ear: a
    # few dB is a brighter tone, ten is fizz.
    print("\n  [4/6] Harshness at max drive, against no drive...")
    setup(wave=1, drive=0.0, mix=1.0)
    sig_clean, s = play_and_record("dist_harshness_clean", note=60)
    setup(wave=1, drive=1.0, mix=1.0)
    sig, s = play_and_record("dist_harshness", note=60)
    judged = judge_harshness([(sig_clean, s), (sig, s)])
    clean, harsh = judged["perceptual_raw"]["clean"], judged["perceptual_raw"]["harshness"]
    print(f"    clean ratio={clean['harsh_ratio_db']:.1f}dB peaks={clean['narrow_peaks_2_6k']}, "
          f"driven ratio={harsh['harsh_ratio_db']:.1f}dB peaks={harsh['narrow_peaks_2_6k']}: {judged['detail']}")
    results.append({"name": "4-Harshness", "passed": judged["objective_score"] >= TARGET, **judged})

    # ── 5: Noise Floor increase ──────────────────────────────────
    print("\n  [5/6] Noise Floor with drive...")
    setup(wave=0, drive=0.0, mix=0.0)
    sp(osc_level, 0.0)
    time.sleep(0.1)
    sig_clean, s = play_and_record("dist_nf_clean", dur=1.0)
    nf_clean = measure_noise_floor(sig_clean, s)
    setup(wave=0, drive=1.0, mix=1.0)
    sp(osc_level, 0.0)
    time.sleep(0.1)
    sig_driven, s = play_and_record("dist_nf_driven", dur=1.0)
    nf_driven = measure_noise_floor(sig_driven, s)
    increase = nf_driven["noise_floor_db"] - nf_clean["noise_floor_db"]
    print(f"    Clean NF={nf_clean['noise_floor_db']:.1f}dB, Driven NF={nf_driven['noise_floor_db']:.1f}dB, increase={increase:+.1f}dB")
    score = 10 if increase < 3 else 7 if increase < 10 else 4
    results.append({"name": "5-NoiseFloor", "objective_score": score, "passed": increase < 10,
                     "detail": f"increase={increase:+.1f}dB"})

    # ── 6: Click-free at extreme settings ────────────────────────
    print("\n  [6/6] Click-free extreme drive...")
    setup(wave=1, drive=1.0, mix=1.0)
    sig, s = play_and_record("dist_clicks_extreme", note=60)
    # A saw through the tube at full drive: every period has its edge, and
    # `detect_clicks` counted 300 of them in a second and a half. Compared
    # period against period, a period more than three times as far from
    # its like as the typical one holds a click (one of 0.02 is found, the
    # edges are not).
    peaks = off_period_peaks(sig[int(s * 0.3):], s, 440.0 * 2.0 ** ((60 - 69) / 12.0))
    typical = float(np.median(peaks))
    click_count = int(np.sum(peaks > 3.0 * typical))
    ok = click_count == 0
    print(f"    Periods off their like at max drive: {click_count} of {len(peaks)} "
          f"(largest {float(peaks.max()):.5f}, typical {typical:.5f}) {'PASS' if ok else 'FAIL'}")
    score = 10 if ok else 5
    results.append({"name": "6-ClickFree", "objective_score": score, "passed": ok,
                     "detail": f"periods off their like={click_count} of {len(peaks)}, "
                               f"largest {float(peaks.max()):.5f}, typical {typical:.5f}"})

    # Summary
    total = sum(r["objective_score"] for r in results)
    max_s = len(results) * 10
    print(f"\n  Distortion Suite: {total:.1f}/{max_s} ({total/max(1,max_s)*100:.0f}%)")
    for r in results:
        bar = "█" * int(r["objective_score"]) + "░" * (10 - int(r["objective_score"]))
        print(f"    {r['name']:20s} {bar} {r['objective_score']:.1f}/10")

    for result in results:
        result.setdefault("gate", GATES.get(result["name"], "quality"))
    return results
