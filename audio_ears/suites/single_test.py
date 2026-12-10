"""Single-test runner: Capture + Analyze one test on all 3 signal paths.

Usage:
    python3 -m audio_ears --test 17-Zipper
    python3 -m audio_ears --test P1-Smoothness
    python3 -m audio_ears --test S1-HighVoice

Always runs: Internal digital → UI rerun → UR22 verification.
"""
import json
import threading
import time

import numpy as np

from ..core.capture import (
    SAMPLE_RATE,
    WAV_DIR,
    load_ur22_segment,
    record_and_load,
    record_raw,
)
from ..core.transport import TransportAdapter
from ..core.levels import at_voice_level
from ..analyzers.objective import rms_db, detect_clicks, find_spectral_peaks, measure_slope, pitch_track, audio_health_check

FILTER_NAMES = ['SVF', 'Ladder', 'Comb', 'Formant', 'Phaser', 'Diode', 'K35', 'SallenKey']

# ══════════════════════════════════════════════════════════════════════
# CAPTURE RECIPES — one per test, returns list of recording names
# ══════════════════════════════════════════════════════════════════════

def _setup(adapter, osc=0, ftype=0, cutoff=1000, reso=0.0, drive=0.0,
           morph=0.0, keytrack=0.0, extra=None):
    adapter.silence()
    time.sleep(0.1)
    # Use raw param IDs to avoid fixture name mismatches
    adapter.set_param(10, osc)       # osc1_engine
    adapter.set_param(15, 0.0)       # osc2_engine
    adapter.set_param(20, 0.0)       # osc3_engine
    adapter.set_param(13, 1.0)       # osc1_level
    adapter.set_param(18, 0.0)       # osc2_level (was: wrong param 14!)
    adapter.set_param(23, 0.0)       # osc3_level (was: wrong param 15!)
    adapter.set_param(14, 0.0)       # osc1_pan
    adapter.set_param(19, 0.0)       # osc2_pan
    adapter.set_param(24, 0.0)       # osc3_pan
    adapter.set_param(7, 0.0)        # osc1_phase_mode
    adapter.set_param(8, 0.0)        # osc2_phase_mode
    adapter.set_param(9, 0.0)        # osc3_phase_mode
    adapter.set_param(34, 0.0)       # osc2_sync
    adapter.set_param(35, 0.0)       # osc3_sync
    adapter.set_param(36, 0.0)       # osc2_ring
    adapter.set_param(37, 0.0)       # osc3_ring
    adapter.set_param(146, 0.0)      # osc2_xmod_mode
    adapter.set_param(147, 0.0)      # osc2_xmod_amount
    adapter.set_param(148, 0.0)      # osc2_xmod_source
    adapter.set_param(149, 0.0)      # osc3_xmod_mode
    adapter.set_param(150, 0.0)      # osc3_xmod_amount
    adapter.set_param(151, 0.0)      # osc3_xmod_source
    adapter.set_param(140, 0.0)      # osc1_warp1_mode
    adapter.set_param(141, 0.0)      # osc1_warp1_amount
    adapter.set_param(142, 0.0)      # osc2_warp1_mode
    adapter.set_param(143, 0.0)      # osc2_warp1_amount
    adapter.set_param(144, 0.0)      # osc3_warp1_mode
    adapter.set_param(145, 0.0)      # osc3_warp1_amount
    adapter.set_param(173, 0.0)      # wt_frame_pos
    adapter.set_param(174, 0.0)      # wt_table_spread
    adapter.set_param(175, 1.0)      # fm_ratio_1
    adapter.set_param(176, 1.0)      # fm_ratio_2
    adapter.set_param(177, 1.0)      # fm_ratio_3
    adapter.set_param(178, 0.0)      # fm_level_1
    adapter.set_param(179, 0.0)      # fm_level_2
    adapter.set_param(180, 0.0)      # fm_level_3
    for pid in range(181, 190):
        adapter.set_param(pid, 0.0)  # fm_matrix_00..22
    adapter.set_param(190, 0.0)      # fm_feedback
    adapter.set_param(27, 0.0)       # sub_level
    adapter.set_param(26, 0.0)       # sub_shape
    adapter.set_param(194, 0.0)      # sub_octave
    adapter.set_param(191, 0.0)      # noise_color
    adapter.set_param(192, 0.0)      # noise_stereo
    adapter.set_param(193, 0.0)      # noise_keytrack
    adapter.set_param(152, 0.0)      # drift_amount
    adapter.set_param(100, 0.0)      # quality_tier
    adapter.set_param(28, 0.0)       # filter_bypass: the filters are in the signal
    adapter.set_param(30, ftype)     # filter_type
    adapter.set_param(31, cutoff)    # filter_cutoff
    adapter.set_param(32, reso)      # filter_resonance
    adapter.set_param(33, drive)     # filter_drive
    adapter.set_param(39, morph)     # filter_morph (was: wrong param 34!)
    adapter.set_param(48, keytrack)  # filter_keytrack (was: wrong param 35!)
    adapter.set_param(44, 0.0)       # filter2_type
    adapter.set_param(45, 1000.0)    # filter2_cutoff
    adapter.set_param(46, 0.0)       # filter2_resonance
    adapter.set_param(5, 0.8)        # master_volume
    adapter.set_param(6, 0.0)        # master_pan
    # FX bypass — essential for clean measurements!
    for fx_pid in [61, 65, 72, 88, 89, 90, 91, 92, 93, 94, 95]:
        adapter.set_param(fx_pid, 0.0)
    adapter.set_param(68, 0.0)       # fx_reverb_enabled
    adapter.set_param(69, 0.0)       # fx_delay_enabled
    adapter.set_param(70, 0.0)       # fx_distortion_enabled
    adapter.set_param(40, 0.005)     # env_attack
    adapter.set_param(41, 0.1)       # env_decay
    adapter.set_param(42, 1.0)       # env_sustain
    adapter.set_param(43, 0.05)      # env_release
    for pid in [155, 161, 167]:
        adapter.set_param(pid, 1.0)  # uni_count
    for pid in [156, 157, 159, 160, 162, 163, 165, 166, 168, 169, 171, 172]:
        adapter.set_param(pid, 0.0)
    for pid in [158, 164, 170]:
        adapter.set_param(pid, 1.0)  # uni_curve default
    adapter.set_param(51, 0.0)       # lfo_rate
    adapter.set_param(52, 0.0)       # lfo_depth
    if extra:
        for k, v in extra.items():
            adapter.set_param(k, v)
    time.sleep(0.2)


def _rec(adapter, name, note=60, dur=1.5):
    if isinstance(note, list):
        for n in note:
            adapter.note_on(n, 100)
            time.sleep(0.02)
    else:
        adapter.note_on(note, 100)
    time.sleep(0.8)
    record_and_load(adapter.ws_send, name, dur)
    if isinstance(note, list):
        for n in note:
            adapter.note_off(n)
    else:
        adapter.note_off(note)
    time.sleep(0.3)


def _capture_zipper(adapter):
    _setup(adapter, osc=0, ftype=0, cutoff=200, reso=0.3)
    adapter.note_on(60, 100)
    time.sleep(0.8)
    p = [None]
    def _zrec():
        p[0] = record_raw(adapter.ws_send, "zipper", 3.0)
    t = threading.Thread(target=_zrec); t.start()
    time.sleep(0.3)
    for fc in list(range(200, 8001, 200)) + list(range(8000, 199, -200)):
        adapter.set_param(31, fc)
        time.sleep(0.025)
    t.join(timeout=10)
    adapter.note_off(60)
    time.sleep(0.3)
    return ["zipper"]


def _capture_cutmod(adapter):
    _setup(adapter, osc=0, ftype=0, cutoff=1000, reso=0.5)
    adapter.set_param(50, 0)
    adapter.set_param(51, 5.0)
    adapter.set_param(52, 0.8)
    time.sleep(0.1)
    _rec(adapter, "cutmod", dur=2.0)
    adapter.set_param(52, 0.0)
    return ["cutmod"]


def _capture_smoothness(adapter):
    names = []
    for pid, sweep_name, start, end in [
        (31, "cutoff", 200, 8000),
        (32, "reso", 0.0, 0.95),
        (33, "drive", 0.0, 0.9),
    ]:
        _setup(adapter, osc=0, ftype=0, cutoff=1000, reso=0.3)
        if pid == 31:
            adapter.set_param(31, start)
        adapter.note_on(60, 100)
        time.sleep(0.8)
        sp = [None]
        rec_name = f"sweep_{sweep_name}"
        def _srec(n=rec_name):
            sp[0] = record_raw(adapter.ws_send, n, 3.0)
        st = threading.Thread(target=_srec); st.start()
        time.sleep(0.3)
        steps = 60
        for i in range(steps):
            val = start + (end - start) * (i / max(1, steps - 1))
            adapter.set_param(pid, val)
            time.sleep(0.03)
        for i in range(steps):
            val = end - (end - start) * (i / max(1, steps - 1))
            adapter.set_param(pid, val)
            time.sleep(0.03)
        st.join(timeout=10)
        adapter.note_off(60)
        time.sleep(0.3)
        names.append(rec_name)
    return names


def _capture_highvoice(adapter):
    _setup(adapter, osc=0, ftype=0, cutoff=2000, reso=0.3)
    adapter.set_param(5, 0.5)
    notes = [36, 39, 43, 48, 51, 55, 60, 63, 67, 72, 75, 79, 84, 87, 91, 96]
    for n in notes:
        adapter.note_on(n, 80)
        time.sleep(0.02)
    time.sleep(1.0)
    record_and_load(adapter.ws_send, "stress_16voice", 3.0)
    for n in notes:
        adapter.note_off(n)
    time.sleep(0.3)
    return ["stress_16voice"]


def _capture_automation(adapter):
    _setup(adapter, osc=0, ftype=0, cutoff=1000, reso=0.5)
    adapter.note_on(60, 100)
    time.sleep(0.5)
    p = [None]
    def _arec():
        p[0] = record_raw(adapter.ws_send, "stress_automation", 3.0)
    t = threading.Thread(target=_arec); t.start()
    time.sleep(0.3)
    for i in range(100):
        adapter.set_param(31, 200 + (i / 99.0) * 15000)
        adapter.set_param(32, (i % 50) / 49.0 * 0.95)
        time.sleep(0.02)
    t.join(timeout=10)
    adapter.note_off(60)
    time.sleep(0.3)
    return ["stress_automation"]


def _capture_dispatch(adapter):
    from .test_registry import RECORDINGS

    for name in FILTER_NAMES:
        spec = RECORDINGS[f"dispatch_{name}"]
        _setup(adapter, **spec.setup)
        if spec.extra_setup:
            for key, value in spec.extra_setup.items():
                adapter.set_param(key, value)
            time.sleep(0.1)
        _rec(adapter, spec.name, note=spec.note, dur=spec.dur)
    return [f"dispatch_{name}" for name in FILTER_NAMES]


def _capture_slope(adapter):
    for name, ft in [("SVF", 0), ("Ladder", 1), ("Diode", 5), ("SallenKey", 7)]:
        _setup(adapter, osc=4, ftype=ft, cutoff=1000, reso=0.0)
        _rec(adapter, f"slope_{name}")
    return [f"slope_{name}" for name in ["SVF", "Ladder", "Diode", "SallenKey"]]


def _capture_selfosc(adapter):
    for name, ft in [("SVF", 0), ("Ladder", 1), ("Diode", 5)]:
        _setup(adapter, osc=0, ftype=ft, cutoff=1000, reso=1.0, extra={"osc_level": 0.01})
        _rec(adapter, f"selfosc_{name}", dur=2.0)
    return [f"selfosc_{name}" for name in ["SVF", "Ladder", "Diode"]]


def _capture_formant(adapter):
    for vowel, rv in [("A", 0.0), ("U", 1.0)]:
        _setup(adapter, osc=4, ftype=3, cutoff=1000, morph=rv)
        _rec(adapter, f"formant_{vowel}")
    return ["formant_A", "formant_U"]


def _capture_topomorph(adapter):
    for name, ft in [("SVF", 0), ("Ladder", 1), ("Diode", 5)]:
        _setup(adapter, osc=1, ftype=ft, cutoff=1500, reso=0.4)
        _rec(adapter, f"topo_{name}")
    return [f"topo_{name}" for name in ["SVF", "Ladder", "Diode"]]


def _capture_basscomp(adapter):
    names = []
    for name, ft in [("SVF", 0), ("Ladder", 1)]:
        for label, rv in [("r0", 0.0), ("r08", 0.8)]:
            _setup(adapter, osc=1, ftype=ft, cutoff=800, reso=rv)
            rec_name = f"bass_{name}_{label}"
            _rec(adapter, rec_name)
            names.append(rec_name)
    return names


def _capture_gainmatch(adapter):
    names = []
    for name, ft in [("SVF", 0), ("Ladder", 1), ("Diode", 5), ("K35", 6), ("SallenKey", 7)]:
        _setup(adapter, osc=1, ftype=ft, cutoff=2000, reso=0.3)
        rec_name = f"gain_{name}"
        _rec(adapter, rec_name)
        names.append(rec_name)
    return names


def _capture_drive(adapter):
    _setup(adapter, osc=0, ftype=0, cutoff=2000, reso=0.3, drive=0.0)
    _rec(adapter, "drive_clean", note=69)  # A4=440Hz for THD measurement
    _setup(adapter, osc=0, ftype=0, cutoff=2000, reso=0.3, drive=0.7)
    _rec(adapter, "drive_07", note=69)
    return ["drive_clean", "drive_07"]


def _capture_morph(adapter):
    names = []
    for mv in [0.0, 0.5, 1.0]:
        _setup(adapter, osc=1, ftype=0, cutoff=2000, reso=0.3)
        adapter.set_param(39, mv)  # morph
        time.sleep(0.1)
        rec_name = f"morph_{mv}"
        _rec(adapter, rec_name)
        names.append(rec_name)
    return names


def _capture_keytrack(adapter):
    names = []
    for note, label in [(36, "kt_36"), (60, "kt_60"), (84, "kt_84")]:
        _setup(adapter, osc=1, ftype=0, cutoff=2000, reso=0.3)
        adapter.set_param(48, 1.0)  # keytrack full
        adapter.note_on(note, 100)
        time.sleep(0.5)
        record_and_load(adapter.ws_send, label, 1.0)
        adapter.note_off(note)
        time.sleep(0.3)
        names.append(label)
    return names


def _capture_resochar(adapter):
    names = []
    for name, ft in [("SVF", 0), ("Ladder", 1), ("Diode", 5), ("K35", 6)]:
        _setup(adapter, osc=0, ftype=ft, cutoff=2000, reso=0.7)
        rec_name = f"reso_{name}"
        _rec(adapter, rec_name)
        names.append(rec_name)
    return names


def _capture_stereo(adapter):
    names = []
    for name, ft in [("SVF", 0), ("Ladder", 1)]:
        _setup(adapter, osc=1, ftype=ft, cutoff=3000, reso=0.4)
        adapter.set_param(11, 0.15)  # detune
        rec_name = f"stereo_{name}"
        _rec(adapter, rec_name)
        names.append(rec_name)
    return names


def _capture_combpitch(adapter):
    _setup(adapter, osc=4, ftype=2, cutoff=440, reso=0.75)
    _rec(adapter, "comb_pitch")
    return ["comb_pitch"]


def _capture_transient(adapter):
    names = []
    for name, ft in [("SVF", 0), ("Ladder", 1), ("K35", 6)]:
        _setup(adapter, osc=1, ftype=ft, cutoff=3000, reso=0.3)
        rec_name = f"transient_{name}"
        _rec(adapter, rec_name)
        names.append(rec_name)
    return names


def _capture_dual(adapter):
    # Filter1=SVF LP 3kHz, Filter2=HP 500Hz → serial bandpass
    _setup(adapter, osc=1, ftype=0, cutoff=3000, reso=0.0)
    adapter.set_param(44, 2)      # filter2_type = HP (0=off, 1=lp, 2=hp)
    adapter.set_param(45, 500)    # filter2_cutoff
    adapter.set_param(46, 0.0)    # filter2_resonance
    time.sleep(0.1)               # let params settle
    _rec(adapter, "dual_serial", note=36)
    adapter.set_param(44, 0)      # filter2 off
    return ["dual_serial"]


def _capture_vocalqual(adapter):
    for vowel, rv in [("A", 0.0), ("E", 0.25), ("I", 0.5), ("O", 0.75), ("U", 1.0)]:
        _setup(adapter, osc=4, ftype=3, cutoff=1000, morph=rv)
        _rec(adapter, f"vocal_{vowel}")
    return [f"vocal_{v}" for v in ["A", "E", "I", "O", "U"]]


def _capture_stability(adapter):
    names = []
    for fi in range(8):
        for cv, rv in [(20, 0), (20000, 1.0)]:
            name = f"stab_{FILTER_NAMES[fi]}_{cv}_{rv}"
            _setup(adapter, osc=1, ftype=fi, cutoff=cv, reso=rv)
            _rec(adapter, name)
            adapter.silence()
            time.sleep(0.1)
            names.append(name)
    return names


CAPTURE_REGISTRY = {
    "17-Zipper": _capture_zipper,
    "20-CutMod": _capture_cutmod,
    "P1-Smoothness": _capture_smoothness,
    "S1-HighVoice": _capture_highvoice,
    "S2-Automation": _capture_automation,
    "1-Dispatch": _capture_dispatch,
    "2-Slope": _capture_slope,
    "3-SelfOsc": _capture_selfosc,
    "11-Formant": _capture_formant,
    "P6-TopoMorph": _capture_topomorph,
    "5-BassComp": _capture_basscomp,
    "18-GainMatch": _capture_gainmatch,
    "6-Drive": _capture_drive,
    "7-Morph": _capture_morph,
    "8-KeyTrack": _capture_keytrack,
    "4-ResoChar": _capture_resochar,
    "19-Stereo": _capture_stereo,
    "10-CombPitch": _capture_combpitch,
    "16-Transient": _capture_transient,
    "15-DualRouting": _capture_dual,
    "12-Stability": _capture_stability,
    "P8-VocalQual": _capture_vocalqual,
}


# ══════════════════════════════════════════════════════════════════════
# ANALYZE RECIPES — one per test, returns score dict
# ══════════════════════════════════════════════════════════════════════

def _load(name):
    path = WAV_DIR / f"{name}.f32raw"
    if path.exists() and path.stat().st_size > 0:
        raw = np.fromfile(str(path), dtype=np.float32)
        if raw.size >= 4:
            mono = (raw[0::2] + raw[1::2]) * 0.5
            return mono, SAMPLE_RATE
    return np.zeros(1, dtype=np.float32), SAMPLE_RATE


def _steady(sig, sr, skip=0.3):
    return sig[int(sr * skip):]


def _analyze_zipper(recordings):
    sig, s = _load("zipper")
    steady = _steady(sig, s)
    cc = detect_clicks(steady, s).get("click_count", 0)
    cps = cc / 80
    ok = cps <= 0.2
    score = 10 if cc == 0 else 9 if cps <= 0.05 else 8 if cps <= 0.1 else 7 if ok else 5 if cps <= 0.5 else 3
    return {"name": "17-Zipper", "objective_score": score, "passed": ok,
            "gate": "quality", "detail": f"clicks={cc} ({cps:.2f}/step)"}


def _analyze_cutmod(recordings):
    import librosa
    sig, s = _load("cutmod")
    steady = _steady(sig, s)
    mod_clicks = detect_clicks(steady, s).get("click_count", 0)
    cent = librosa.feature.spectral_centroid(y=steady, sr=s)[0]
    cent_std = float(np.std(cent))
    cent_in_range = 30 <= cent_std <= 400
    ok = rms_db(steady) > -30 and mod_clicks <= 3 and cent_in_range
    score = 10 if (mod_clicks <= 1 and 40 <= cent_std <= 300) else 8 if ok else 5 if (mod_clicks <= 8 and 20 <= cent_std <= 500) else 3
    return {"name": "20-CutMod", "objective_score": score, "passed": ok,
            "gate": "quality", "detail": f"clicks={mod_clicks} cent_std={cent_std:.0f}Hz"}


def _analyze_smoothness(recordings):
    total_clicks = 0
    max_var = 0
    sr = SAMPLE_RATE
    for sweep_name in ["cutoff", "reso", "drive"]:
        sig, s = _load(f"sweep_{sweep_name}")
        steady = _steady(sig, s, 0.5)
        cc = detect_clicks(steady, s).get("click_count", 0)
        total_clicks += cc
        seg_len = len(steady) // 4
        var = 0
        if seg_len > 100:
            rms_segs = [rms_db(steady[i * seg_len:(i + 1) * seg_len]) for i in range(4)]
            var = max(rms_segs) - min(rms_segs)
            max_var = max(max_var, var)
    avg_clicks = total_clicks / 3
    ok = avg_clicks <= 5 and max_var < 6
    score = 10 if (avg_clicks == 0 and max_var < 2) else 9 if (avg_clicks <= 1 and max_var < 3) else 8 if (avg_clicks <= 3 and max_var < 4) else 7 if ok else 5
    return {"name": "P1-Smoothness", "objective_score": score, "passed": ok,
            "gate": "premium", "detail": f"avg_clicks={avg_clicks:.1f} max_var={max_var:.1f}dB"}


def _analyze_highvoice(recordings):
    sig, s = _load("stress_16voice")
    steady = _steady(sig, s)
    rms = rms_db(steady)
    cc = detect_clicks(steady, s).get("click_count", 0)
    ok = rms > -40 and cc < 10
    score = 10 if (rms > -30 and cc < 3) else 8 if ok else 5
    return {"name": "S1-HighVoice", "objective_score": score, "passed": ok,
            "gate": "rt_safety", "detail": f"16 voices, RMS={rms:.1f}dB, {cc} clicks"}


def _analyze_automation(recordings):
    sig, s = _load("stress_automation")
    steady = _steady(sig, s)
    rms = rms_db(steady)
    cc = detect_clicks(steady, s).get("click_count", 0)
    ok = rms > -40 and cc < 20
    score = 10 if cc < 5 else 8 if ok else 5
    return {"name": "S2-Automation", "objective_score": score, "passed": ok,
            "gate": "rt_safety", "detail": f"100 param changes, {cc} clicks"}


def _analyze_topomorph(recordings):
    topo_rms = {}
    for name in ["SVF", "Ladder", "Diode"]:
        sig, s = _load(f"topo_{name}")
        topo_rms[name] = rms_db(_steady(sig, s))
    vals = list(topo_rms.values())
    spread = max(vals) - min(vals) if vals else 99
    ok = spread <= 4
    score = 10 if spread <= 2 else 8 if ok else 5 if spread <= 6 else 3
    return {"name": "P6-TopoMorph", "objective_score": score, "passed": ok,
            "gate": "premium", "detail": f"spread={spread:.1f}dB"}


def _analyze_basscomp(recordings):
    from ..analyzers.objective import measure_band_rms
    results = {}
    for name, ft in [("SVF", 0), ("Ladder", 1)]:
        for label, rv in [("r0", 0.0), ("r08", 0.8)]:
            sig, s = _load(f"bass_{name}_{label}")
            results[f"{name}_{label}"] = measure_band_rms(_steady(sig, s), s, 40, 300)
    bass_pass = 0
    for name, threshold in [("SVF", -3), ("Ladder", -4)]:
        lo = results.get(f"{name}_r0", -99)
        hi = results.get(f"{name}_r08", -99)
        diff = hi - lo
        ok = diff > threshold
        if ok: bass_pass += 1
    score = bass_pass * 5
    return {"name": "5-BassComp", "objective_score": score, "passed": bass_pass == 2,
            "gate": "quality", "detail": f"{bass_pass}/2", "bass_comp_db": diff}


def _analyze_gainmatch(recordings):
    rms_vals = {}
    for name in ["SVF", "Ladder", "Diode", "K35", "SallenKey"]:
        sig, s = _load(f"gain_{name}")
        rms_vals[name] = rms_db(_steady(sig, s))
    vals = list(rms_vals.values())
    spread = max(vals) - min(vals) if vals else 99
    ok = spread < 3
    score = 10 if spread < 1.5 else 9 if spread < 2 else 8 if ok else 5 if spread < 6 else 3
    return {"name": "18-GainMatch", "objective_score": score, "passed": ok,
            "gate": "quality", "detail": f"spread={spread:.1f}dB", "gain_match_db": spread}


def _analyze_combpitch(recordings):
    from ..analyzers.objective import pitch_track
    sig, s = _load("comb_pitch")
    steady = _steady(sig, s)
    pt = pitch_track(steady, s, 440.0)
    f0 = pt.get("mean_f0", 0)
    cents = pt.get("cents_error", 999)
    ok = f0 > 0 and abs(cents) < 50
    score = 10 if ok and abs(cents) < 10 else 8 if ok else 5 if f0 > 0 else 0
    health = audio_health_check(steady, s, "comb_pitch")
    h_issues = health.get("issues", [])
    detail = f"f0={f0:.1f}Hz err={cents:.0f}¢"
    if h_issues:
        detail += f" | HEALTH: {', '.join(h_issues)}"
        score = min(score, 3)
    return {"name": "10-CombPitch", "objective_score": score, "passed": ok,
            "gate": "hard", "detail": detail,
            "comb_fundamental_hz": f0, "cents_error": cents}


def _analyze_drive(recordings):
    from ..analyzers.objective import measure_thd
    sig_c, s = _load("drive_clean")
    sig_d, _ = _load("drive_07")
    thd_c = measure_thd(_steady(sig_c, s), s, 440).get("thd_pct", 0)
    thd_d = measure_thd(_steady(sig_d, s), s, 440).get("thd_pct", 0)
    ok = thd_d > thd_c * 1.5 and thd_d > 0.01
    score = 10 if ok else 5
    return {"name": "6-Drive", "objective_score": score, "passed": ok,
            "gate": "quality", "detail": f"clean={thd_c:.3f}% driven={thd_d:.3f}%"}


def _analyze_selfosc(recordings):
    from ..analyzers.objective import measure_thd
    so_pass = 0
    details = []
    for name in ["SVF", "Ladder", "Diode"]:
        sig, s = _load(f"selfosc_{name}")
        steady = _steady(sig, s)
        r_val = rms_db(steady)
        oscillates = r_val > -60
        pt = pitch_track(steady, s)  # no expected freq — measure actual f0
        f0 = pt.get("mean_f0", 0)
        drift = pt.get("drift_cents", 999)
        thd_result = measure_thd(steady, s, f0 if f0 > 50 else 1000)
        thd = thd_result.get("thd_pct", 100)
        pitch_stable = drift < 50 if f0 > 50 else False
        ok = oscillates and pitch_stable
        if ok:
            so_pass += 1
        quality = "clean" if thd < 5 else "dirty"
        stability = f"±{drift:.0f}¢" if f0 > 50 else "no pitch"
        details.append(f"{name}: f0={f0:.0f}Hz {stability} THD={thd:.1f}% {quality}")
    score = 10 if so_pass == 3 else (so_pass / 3 * 10)
    return {"name": "3-SelfOsc", "objective_score": score, "passed": so_pass == 3,
            "gate": "hard", "detail": f"{so_pass}/3 | {'; '.join(details)}",
            "selfosc_stable_count": so_pass}


def _analyze_dual(recordings):
    from ..analyzers.objective.spectrum import measure_band_rms
    sig, s = _load("dual_serial")
    steady = _steady(sig, s)
    bass = measure_band_rms(steady, s, 50, 300)
    mid = measure_band_rms(steady, s, 500, 3000)
    treble = measure_band_rms(steady, s, 5000, 15000)
    ok = mid > bass and mid > treble
    score = 10 if ok else 5
    return {"name": "15-DualRouting", "objective_score": score, "passed": ok,
            "gate": "hard", "detail": f"B={bass:.1f} M={mid:.1f} T={treble:.1f}",
            "dualrouting_bandshape_correct": ok}


def _analyze_stability(recordings):
    stab_pass = 0
    stab_total = 0
    issues = []
    for fi in range(8):
        for cv, rv in [(20, 0), (20000, 1.0)]:
            name = f"stab_{FILTER_NAMES[fi]}_{cv}_{rv}"
            sig, s = _load(name)
            stab_total += 1
            h = audio_health_check(sig, s, name)
            if h.get("healthy", False):
                stab_pass += 1
            else:
                issues.extend(h.get("issues", [f"{name}: unhealthy"]))
    score = stab_pass / max(1, stab_total) * 10
    return {"name": "12-Stability", "objective_score": round(score, 1), "passed": stab_pass == stab_total,
            "gate": "hard", "detail": f"{stab_pass}/{stab_total}" + (f" issues: {len(issues)}" if issues else ""),
            "stability_pass_count": stab_pass, "stability_total_count": stab_total}


def _analyze_vocalqual(recordings):
    proms = []
    peak_counts = []
    for vowel in ["A", "E", "I", "O", "U"]:
        sig, s = _load(f"vocal_{vowel}")
        steady = _steady(sig, s)
        peaks = find_spectral_peaks(steady, s, min_height_dB=at_voice_level(-40), min_distance_hz=150)
        n_peaks = len(peaks)
        if n_peaks >= 2:
            sorted_peaks = sorted(peaks, key=lambda p: p[1], reverse=True)
            top_amp = sorted_peaks[0][1]
            valley_amps = [p[1] for p in sorted_peaks[max(1, n_peaks // 2):]]
            valley = np.median(valley_amps) if valley_amps else top_amp - 3
            prom = top_amp - valley
        elif n_peaks == 1:
            prom = 3.0
        else:
            prom = 0.0
        proms.append(prom)
        peak_counts.append(min(n_peaks, 8))
    avg_prom = np.mean(proms)
    avg_peaks = np.mean(peak_counts)
    ok = avg_peaks >= 2 and avg_prom > 3
    score = 10 if (avg_peaks >= 3 and avg_prom > 8) else 9 if ok else 7 if (avg_peaks >= 1.5 and avg_prom > 1) else 3
    return {"name": "P8-VocalQual", "objective_score": score, "passed": ok,
            "gate": "premium", "detail": f"peaks={avg_peaks:.1f} prom={avg_prom:+.1f}dB",
            "formant_peak_count": avg_peaks, "avg_prominence_db": avg_prom}


def _analyze_formant(recordings):
    formant_pass = 0
    for vowel, exp_f1 in [("A", 730), ("U", 300)]:
        sig, s = _load(f"formant_{vowel}")
        steady = _steady(sig, s)
        peaks = find_spectral_peaks(steady, s, min_height_dB=at_voice_level(-30), min_distance_hz=100)
        candidates = [(f, a) for f, a in peaks if abs(f - exp_f1) < 300 and f > 150]
        if candidates:
            f1, f1_amp = max(candidates, key=lambda x: x[1])
        else:
            f1, f1_amp = (peaks[0][0], peaks[0][1]) if peaks else (0, -99)
        ok = abs(f1 - exp_f1) < 200 if f1 > 0 else False
        if ok:
            formant_pass += 1
    score = formant_pass * 5
    return {"name": "11-Formant", "objective_score": score, "passed": formant_pass == 2,
            "gate": "hard", "detail": f"{formant_pass}/2",
            "formant_targets_matched": formant_pass}


ANALYZE_REGISTRY = {
    "17-Zipper": _analyze_zipper,
    "20-CutMod": _analyze_cutmod,
    "P1-Smoothness": _analyze_smoothness,
    "S1-HighVoice": _analyze_highvoice,
    "S2-Automation": _analyze_automation,
    "P6-TopoMorph": _analyze_topomorph,
    "5-BassComp": _analyze_basscomp,
    "18-GainMatch": _analyze_gainmatch,
    "6-Drive": _analyze_drive,
    "10-CombPitch": _analyze_combpitch,
    "3-SelfOsc": _analyze_selfosc,
    "15-DualRouting": _analyze_dual,
    "12-Stability": _analyze_stability,
    "11-Formant": _analyze_formant,
    "P8-VocalQual": _analyze_vocalqual,
}


# ══════════════════════════════════════════════════════════════════════
# PUBLIC API
# ══════════════════════════════════════════════════════════════════════

def list_available_tests() -> list[str]:
    """List all tests available for --test flag (from filters_v2 recording map)."""
    from .filters_v2 import get_result_recording_map
    return sorted(get_result_recording_map().keys())


def run_single_test(test_name: str, adapter: TransportAdapter, cal: dict) -> dict:
    """Run a single test on all 3 signal paths. Returns combined result dict."""
    if test_name not in CAPTURE_REGISTRY:
        avail = ", ".join(list_available_tests())
        raise ValueError(f"Unknown test: {test_name}. Available: {avail}")

    capture_fn = CAPTURE_REGISTRY[test_name]
    analyze_fn = ANALYZE_REGISTRY.get(test_name)

    sr = SAMPLE_RATE
    path_results = {}

    for path_label, use_ui in [("Internal", False), ("UI", True)]:
        print(f"\n  ── {test_name} [{path_label}] ──")
        adapter.internal_mode = not use_ui

        # Capture
        recordings = capture_fn(adapter)
        adapter.silence()
        time.sleep(0.5)

        # Health check on all recordings for this path (engine + UR22)
        health_issues = []
        for rec_name in recordings:
            rec_sig, rec_sr = _load(rec_name)
            # Load UR22 segment for this recording
            ur22_mono = None
            seg = load_ur22_segment(rec_name, sr)
            if seg is not None:
                left, right, _ = seg
                ur22_mono = ((left + right) * 0.5).astype(np.float32)
                ur22_mono = ur22_mono[int(sr * 0.3):]  # skip transient
            if len(rec_sig) > 100:
                h = audio_health_check(rec_sig, rec_sr, f"{rec_name} [{path_label}]",
                                       ur22_signal=ur22_mono)
                if not h["healthy"]:
                    health_issues.extend(h["issues"])
        is_healthy = len(health_issues) == 0

        # Analyze
        if analyze_fn:
            result = analyze_fn(recordings)
        else:
            result = {"name": test_name, "objective_score": 0, "passed": False,
                      "detail": "no analyzer registered"}

        # Cap score if unhealthy
        if not is_healthy:
            result["objective_score"] = min(result["objective_score"], 3)
            result["passed"] = False
            result["detail"] = f"{result.get('detail', '')} | HEALTH: {', '.join(health_issues)}"

        # UR22 verification for each recording
        ur22_rms_values = []
        for rec_name in recordings:
            seg = load_ur22_segment(rec_name, sr)
            if seg is not None:
                left, right, _ = seg
                mono = ((left + right) * 0.5).astype(np.float32)
                ur22_rms_values.append(rms_db(mono[int(sr * 0.3):]))

        ur22_avg = np.mean(ur22_rms_values) if ur22_rms_values else -200.0
        ur22_has_signal = ur22_avg > -60

        path_results[path_label] = {
            "score": result["objective_score"],
            "passed": result["passed"],
            "detail": result.get("detail", ""),
            "healthy": is_healthy,
            "health_issues": health_issues,
            "ur22_rms": float(ur22_avg),
            "ur22_signal": ur22_has_signal,
            "ur22_segments": len(ur22_rms_values),
        }

        status = "PASS" if result["passed"] else "FAIL"
        ur22_str = f"{ur22_avg:.1f}dB ({len(ur22_rms_values)} seg)" if ur22_rms_values else "N/A"
        health_str = "OK" if is_healthy else f"FAIL ({', '.join(health_issues)})"
        print(f"    Score: {result['objective_score']:.1f}/10 {status}")
        print(f"    Health: {health_str}")
        print(f"    Detail: {result.get('detail', '')}")
        print(f"    UR22: {ur22_str}")

    # Summary
    print(f"\n  ═══ {test_name} SUMMARY ═══")
    print(f"  {'Path':<10} {'Score':>6} {'Status':>7} {'Health':>7} {'UR22 RMS':>9} {'UR22 Sig':>9}")
    print(f"  {'-'*58}")
    for path_label in ["Internal", "UI"]:
        r = path_results[path_label]
        status = "PASS" if r["passed"] else "FAIL"
        health = "OK" if r.get("healthy", True) else "FAIL"
        ur22 = f"{r['ur22_rms']:.1f}dB" if r["ur22_rms"] > -199 else "N/A"
        sig = "YES" if r["ur22_signal"] else "NO"
        print(f"  {path_label:<10} {r['score']:>5.1f} {status:>7} {health:>7} {ur22:>9} {sig:>9}")

    # Combined result
    int_r = path_results["Internal"]
    ui_r = path_results["UI"]
    combined = {
        "name": test_name,
        "objective_score": int_r["score"],
        "internal_score": int_r["score"],
        "ui_score": ui_r["score"],
        "ur22_rms_internal": int_r["ur22_rms"],
        "ur22_rms_ui": ui_r["ur22_rms"],
        "passed": int_r["passed"],
        "detail": int_r["detail"],
    }

    # Generate HTML report via report_html_v2
    _write_single_test_report(test_name, path_results, cal, combined)
    return combined


def _write_single_test_report(test_name: str, path_results: dict, cal: dict, combined: dict):
    """Generate HTML report for a single test using the standard report_html_v2 system."""
    from ..core.gates import GateID, GateResult, ReleaseDecision
    from ..core.report_html_v2 import save_html_report_v2

    # Build test result dict in the format report_html_v2 expects
    int_r = path_results["Internal"]
    ui_r = path_results["UI"]
    test_dict = {
        "name": test_name,
        "passed": combined["passed"],
        "objective_score": combined["objective_score"],
        "detail": combined.get("detail", ""),
        "gate": combined.get("gate", ""),
        "engine_rms_db": None,
        "ur22_rms_db": int_r.get("ur22_rms"),
        "ur22_score": 10 if int_r.get("ur22_signal") else 0,
        "ur22_detail": f"{int_r.get('ur22_segments',0)} seg",
        "internal_score": int_r["score"],
        "ui_score": ui_r["score"],
        "health_ok": int_r.get("healthy", True),
        "health_issues": int_r.get("health_issues", []),
    }
    # Copy any extra keys from combined (e.g. selfosc_stable_count, etc.)
    for k, v in combined.items():
        if k not in test_dict:
            test_dict[k] = v

    # Wrap in a single Gate C (most single tests are Gate C)
    gate = GateResult(
        gate=GateID.C,
        passed=combined["passed"],
        tests=[test_dict],
        summary=f"{test_name}: {combined['objective_score']:.1f}/10",
        blocker="" if combined["passed"] else f"{test_name} FAIL",
    )
    decision = ReleaseDecision(gates={GateID.C: gate})

    report_path = save_html_report_v2(
        output_dir=WAV_DIR.parent,
        suite_name=f"single-{test_name}",
        decision=decision,
        calibration=cal,
        metadata={"executed_suites": ["single"], "tier": "dev"},
        test_results=[test_dict],
        tier="dev",
    )
    print(f"\n  RESULT: {test_name} = {combined['objective_score']:.1f}/10 {'PASS' if combined['passed'] else 'FAIL'}")
    print(f"  Report: {report_path}")
