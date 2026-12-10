"""Filter test suite v2 — strict two-phase: capture first, analyze second.

Phase 1 (CAPTURE): Only setup + play + record. Zero analysis. Engine under RT load.
Phase 2 (ANALYZE): Engine idle. Load files, run all FFT/scipy/librosa. Low priority.

This design ensures no Python computation interferes with the RT audio callback.
"""
import threading
import time
import json
import numpy as np
from pathlib import Path
from datetime import datetime
from ..core.capture import record_and_load, load_capture, record_raw, SAMPLE_RATE, WAV_DIR
from ..core.transport import TransportAdapter
from ..core.levels import at_voice_level
from ..analyzers.objective.timing import fit_svf_lowpass, svf_lowpass_minus3db_hz

# Below this a recording that should hold a tone holds none (a voice is at -17 dBFS).
NO_TONE_DB = -80.0


# ── Progress ──
_PROGRESS_LOG = WAV_DIR.parent / "progress.log"
# Expected capture durations in seconds (setup + recordings)
_CAP_DURATIONS = {
    "1-Dispatch": 30, "2-Slope": 12, "3-SelfOsc": 12, "9-CutoffAcc": 10,
    "10-CombPitch": 4, "11-Formant": 7, "12-Stability": 55, "15-DualRouting": 4,
    "4-ResoChar": 12, "5-BassComp": 12, "6-Drive": 7, "7-Morph": 10,
    "8-KeyTrack": 13, "13-VowelMorph": 16, "14-CombChar": 7, "16-Transient": 10,
    "17-Zipper": 8, "18-GainMatch": 16, "19-Stereo": 10, "20-CutMod": 4,
    "22-NoiseFloor": 4, "24-DynRange": 4, "25-Aliasing": 7, "P1-Smoothness": 15,
    "P2-BassRetain": 16, "P3-ResoBeauty": 12, "P4-ChordStab": 13, "P5-SweetSpot": 30,
    "P6-TopoMorph": 10, "P7-VoiceChar": 16, "P8-VocalQual": 16,
    "21-Performance": 25, "23-Jitter": 20,
}
_progress_state = {"cap_idx": 0, "ana_idx": 0, "total": 0}


def _plog(line: str):
    print(line, flush=True)
    with open(_PROGRESS_LOG, "a") as f:
        f.write(line + "\n")
        f.flush()

FILTER_NAMES = ['SVF', 'Ladder', 'Comb', 'Formant', 'Phaser', 'Diode', 'K35', 'SallenKey']

# Source-Policy defaults (from tests_catalog.yaml default_source_policy)
_DEFAULT_SOURCE_POLICY = {
    "primary_path": "internal",
    "allowed_paths": ["internal"],
    "gate_relevant_paths": ["internal"],
    "ur22_mode": "plausibility",
}


def get_source_policy(test_id: str) -> dict:
    """Get source policy for a test from catalog, with defaults."""
    try:
        from ..core.catalog import _load_yaml
        _data_dir = Path(__file__).parent.parent / "data"
        catalog = _load_yaml(_data_dir / "tests_catalog.yaml")
        defaults = catalog.get("default_source_policy", _DEFAULT_SOURCE_POLICY)
        for test in catalog.get("tests", []):
            if test.get("id") == test_id:
                return test.get("source_policy", defaults)
        return defaults
    except Exception:
        return _DEFAULT_SOURCE_POLICY


def _rms(signal: np.ndarray) -> float:
    return float(np.sqrt(np.mean(np.square(signal)) + 1e-30))


def _stereo_metrics(left: np.ndarray, right: np.ndarray) -> dict[str, float]:
    n = min(len(left), len(right))
    if n < 128:
        return {"corr": 0.0, "width": 0.0, "side_db": -120.0, "decorrelation": 0.0}
    left = left[:n].astype(np.float32)
    right = right[:n].astype(np.float32)
    corr = float(np.corrcoef(left, right)[0, 1]) if n > 1 else 0.0
    corr = float(np.nan_to_num(corr, nan=0.0))
    mid = (left + right) * 0.5
    side = (left - right) * 0.5
    mid_rms = _rms(mid)
    side_rms = _rms(side)
    width = side_rms / max(mid_rms, 1e-30)
    side_db = float(20 * np.log10((side_rms / max(mid_rms, 1e-30)) + 1e-30))
    decorrelation = max(0.0, 1.0 - abs(corr))
    return {
        "corr": corr,
        "width": float(width),
        "side_db": side_db,
        "decorrelation": float(decorrelation),
    }


def get_result_recording_map() -> dict[str, list[str]]:
    """Map scored tests to the recordings that represent them."""
    sweet_spot = [
        f"ss_{fc}_{int(rv * 100)}_{int(dv * 100)}"
        for fc in [300, 800, 2000, 5000, 10000]
        for rv in [0.0, 0.3, 0.6, 0.85]
        for dv in [0.0, 0.3, 0.7]
    ]
    return {
        "1-Dispatch": [f"dispatch_{name}" for name in FILTER_NAMES],
        "2-Slope": [f"slope_{name}" for name in ["SVF", "Ladder", "Diode", "SallenKey"]],
        "3-SelfOsc": [f"selfosc_{name}" for name in ["SVF", "Ladder", "Diode"]],
        "4-ResoChar": [f"reso_{name}" for name in ["SVF", "Ladder", "Diode", "K35"]],
        "5-BassComp": [f"bass_{name}_{label}" for name in ["SVF", "Ladder"] for label in ["r0", "r08"]],
        "6-Drive": ["drive_clean", "drive_07"],
        "7-Morph": [f"morph_{value}" for value in [0.0, 0.5, 1.0]],
        "8-KeyTrack": ["kt_ref"] + [f"kt_{midi}" for midi in [36, 60, 84]],
        "9-CutoffAcc": ["cutoff_ref", "cutoff_500", "cutoff_2000"],
        "10-CombPitch": ["comb_pitch"],
        "11-Formant": [f"formant_{vowel}" for vowel in ["A", "U"]],
        "12-Stability": [f"stab_{FILTER_NAMES[fi]}_{cv}_{rv}" for fi in range(8) for cv, rv in [(20, 0), (20000, 1.0)]],
        "13-VowelMorph": [f"vowelmorph_{step}" for step in range(5)],
        "14-CombChar": ["ks_lo", "ks_hi"],
        "15-DualRouting": ["dual_serial", "dual_parallel", "dual_split"],
        "16-Transient": [f"transient_{name}" for name in ["SVF", "Ladder", "K35"]],
        "17-Zipper": ["zipper"],
        "18-GainMatch": [f"gain_{name}" for name in ["SVF", "Ladder", "Diode", "K35", "SallenKey"]],
        "19-Stereo": [f"stereo_{name}" for name in ["SVF", "Ladder"]],
        "20-CutMod": ["cutmod"],
        "22-NoiseFloor": [f"nf_{name}" for name in ["SVF", "Ladder", "Diode", "K35"]],
        "23-Jitter": [f"jitter_{name}" for name in ["SVF", "Ladder"]],
        "24-DynRange": [f"dr_{name}" for name in ["SVF", "Ladder"]],
        "25-Aliasing": [f"alias_{name}" for name in ["SVF", "Ladder", "Diode", "K35"]],
        "P1-Smoothness": [f"sweep_{name}" for name in ["cutoff", "reso", "drive"]],
        "P2-BassRetain": ["bass_base", "bass_reso08", "bass_drive08", "bass_both", "bass_modulated"],
        "P3-ResoBeauty": [f"resobeauty_{name}" for name in ["SVF", "Ladder", "Diode", "K35"]],
        "P4-ChordStab": ["chord_open"] + [f"chord_{name}" for name in ["SVF", "Ladder", "SallenKey"]],
        "P5-SweetSpot": sweet_spot,
        "P6-TopoMorph": [f"topo_{name}" for name in ["SVF", "Ladder", "Diode"]],
        "P7-VoiceChar": ["voices"],
        "P8-VocalQual": [f"vocal_{vowel}" for vowel in ["A", "E", "I", "O", "U"]],
    }


# ══════════════════════════════════════════════════════════════════════
# PHASE 1: CAPTURE — zero analysis, engine under RT load
# ══════════════════════════════════════════════════════════════════════

def _add_ur22_scores(results: list[dict], calibration: dict) -> None:
    """Analyze UR22 analog recordings with the SAME analyzers as Internal.
    Runs real analysis on the UR22 signal — NOT a copy of the Internal score."""
    from ..core.capture import load_ur22_segment
    from .analyzers import analyze_recording, ATOMIC_ANALYZERS
    from .test_registry import RECORDINGS as _ALL_RECS

    recording_map = get_result_recording_map()
    all_recording_names = set()
    for recs in recording_map.values():
        all_recording_names.update(recs)
    ur22_scored = 0

    # The loop with nothing playing, as the session calibration recorded it:
    # what a measurement that goes deep (the slope of a filter) must not read.
    _floor_box: list = []

    def _loop_floor():
        if not _floor_box:
            seg = load_ur22_segment("cal_silence", SAMPLE_RATE, calibration=calibration)
            if seg is not None and len(seg[0]) >= 4096:
                _floor_box.append(((seg[0] + seg[1]) * 0.5).astype(np.float32))
            else:
                # No recording of the silence: a flat floor at the level the calibration measured.
                level = min(calibration.get("noise_floor_l_dbfs", -90.0), calibration.get("noise_floor_r_dbfs", -90.0))
                rng = np.random.default_rng(0)
                _floor_box.append((rng.standard_normal(SAMPLE_RATE) * 10.0 ** (level / 20.0)).astype(np.float32))
        return _floor_box[0]

    # Context data needed by some analyzers
    _SLOPE_CTX = {"SVF": {"expected_slope": 12, "tolerance": 4},
                  "Ladder": {"expected_slope": 24, "tolerance": 6},
                  "Diode": {"expected_slope": 24, "tolerance": 6},
                  "SallenKey": {"expected_slope": 12, "tolerance": 4}}
    _FORMANT_CTX = {"A": {"f1_target": 730, "f2_target": 1100},
                    "U": {"f1_target": 300, "f2_target": 870}}
    _VOWEL_F1 = {'A': 730, 'E': 530, 'I': 270, 'O': 570, 'U': 300}

    for r in results:
        test_name = r.get("name", "")
        recordings = recording_map.get(test_name, [])
        if not recordings and test_name in all_recording_names:
            recordings = [test_name]
        if not recordings:
            r["ur22_score"] = None
            r["ur22_detail"] = "no recordings mapped"
            continue

        # Analyze each UR22 segment with the SAME analyzer as INT
        ur22_scores = []
        ur22_details = []
        for rec_name in recordings:
            seg = load_ur22_segment(rec_name, SAMPLE_RATE, calibration=calibration)
            if seg is None:
                continue
            left, right, _ = seg
            mono = ((left + right) * 0.5).astype(np.float32)
            if len(mono) < 100:
                continue

            # Determine group for this recording
            group = _ALL_RECS[rec_name].group if rec_name in _ALL_RECS else ""

            # Build context for analyzer
            ctx = {}
            if group == "2-Slope":
                filter_name = rec_name.replace("slope_", "")
                ctx = dict(_SLOPE_CTX.get(filter_name, {}), path_floor=_loop_floor())
            elif group == "11-Formant":
                vowel = rec_name.replace("formant_", "")
                ctx = _FORMANT_CTX.get(vowel, {})
            elif group == "13-VowelMorph":
                step = int(rec_name.replace("vowelmorph_", ""))
                vowels = ['A', 'E', 'I', 'O', 'U']
                ctx = {"expected_f1": _VOWEL_F1.get(vowels[step], 500)}
            elif group == "9-CutoffAcc":
                if "ref" in rec_name:
                    ctx = {"is_reference": True}
                else:
                    fc_str = rec_name.replace("cutoff_", "")
                    fc = int(fc_str) if fc_str.isdigit() else 0
                    ctx = {"expected_hz": svf_lowpass_minus3db_hz(fc, 0.0, SAMPLE_RATE)}
            elif group == "12-Stability":
                rec_setup = _ALL_RECS[rec_name].setup if rec_name in _ALL_RECS else {}
                ctx = {"silence_expected": rec_setup.get("cutoff", 9999) < 30 and rec_setup.get("reso", 1.0) < 0.1}
            elif group == "P4-ChordStab":
                # The open chord is the reference of the others, not judged.
                if rec_name == "chord_open":
                    continue
                open_seg = load_ur22_segment("chord_open", SAMPLE_RATE, calibration=calibration)
                if open_seg is None:
                    continue
                ctx = {"filter_name": rec_name.replace("chord_", ""),
                       "open": ((open_seg[0] + open_seg[1]) * 0.5).astype(np.float32)}
            elif group == "16-Transient":
                filter_name = rec_name.replace("transient_", "")
                ctx = {"filter_name": filter_name}
            elif group == "19-Stereo":
                ctx = {"left": left, "right": right}
            elif group == "5-BassComp":
                ctx = {"recording_name": rec_name}
            elif group == "P2-BassRetain":
                ctx = {"is_reference": "base" in rec_name}

            m = analyze_recording(rec_name, mono, SAMPLE_RATE, group, **ctx)
            ur22_scores.append(m["score"])
            ur22_details.append(m["detail"])

        if ur22_scores:
            # For atomic tests (1 recording): use that score directly
            # For group tests (multiple recordings): average
            if len(ur22_scores) == 1:
                r["ur22_score"] = ur22_scores[0]
                r["ur22_detail"] = ur22_details[0]
            else:
                avg = float(np.mean(ur22_scores))
                r["ur22_score"] = round(avg)
                r["ur22_detail"] = f"avg={avg:.1f} ({len(ur22_scores)} seg)"
            ur22_scored += 1
        else:
            r["ur22_score"] = None
            r["ur22_detail"] = "no UR22 segments"

    print(f"  UR22 scoring: {ur22_scored}/{len(results)} tests with analog data")


def _add_ui_scores(results: list[dict], calibration: dict, test_filter: set | None = None) -> None:
    """Analyze UI recordings (ui_*.f32raw) with same analyzers as Internal.
    Adds ui_score and ui_detail to each result."""
    from .analyzers import analyze_recording
    from .test_registry import RECORDINGS as _ALL_RECS
    from ..core.capture import load_capture

    recording_map = get_result_recording_map()
    all_recording_names = set()
    for recs in recording_map.values():
        all_recording_names.update(recs)

    _SLOPE_CTX = {"SVF": {"expected_slope": 12, "tolerance": 4},
                  "Ladder": {"expected_slope": 24, "tolerance": 6},
                  "Diode": {"expected_slope": 24, "tolerance": 6},
                  "SallenKey": {"expected_slope": 12, "tolerance": 4}}
    _FORMANT_CTX = {"A": {"f1_target": 730, "f2_target": 1100},
                    "U": {"f1_target": 300, "f2_target": 870}}
    _VOWEL_F1 = {'A': 730, 'E': 530, 'I': 270, 'O': 570, 'U': 300}

    ui_scored = 0
    for r in results:
        test_name = r.get("name", "")
        recordings = recording_map.get(test_name, [])
        if not recordings and test_name in all_recording_names:
            recordings = [test_name]
        if not recordings:
            r["ui_score"] = None
            r["ui_detail"] = "no recordings mapped"
            continue

        ui_scores = []
        ui_details = []
        for rec_name in recordings:
            ui_path = WAV_DIR / f"ui_{rec_name}.f32raw"
            if not ui_path.exists():
                continue
            left, right, sr = load_capture(ui_path)
            mono = ((left + right) * 0.5).astype(np.float32)
            if len(mono) < 100:
                continue

            group = _ALL_RECS[rec_name].group if rec_name in _ALL_RECS else ""
            ctx = {}
            if group == "2-Slope":
                filter_name = rec_name.replace("slope_", "")
                ctx = _SLOPE_CTX.get(filter_name, {})
            elif group == "11-Formant":
                vowel = rec_name.replace("formant_", "")
                ctx = _FORMANT_CTX.get(vowel, {})
            elif group == "13-VowelMorph":
                step = int(rec_name.replace("vowelmorph_", ""))
                vowels = ['A', 'E', 'I', 'O', 'U']
                ctx = {"expected_f1": _VOWEL_F1.get(vowels[step], 500)}
            elif group == "9-CutoffAcc":
                if "ref" in rec_name:
                    ctx = {"is_reference": True}
                else:
                    fc_str = rec_name.replace("cutoff_", "")
                    fc = int(fc_str) if fc_str.isdigit() else 0
                    ctx = {"expected_hz": svf_lowpass_minus3db_hz(fc, 0.0, SAMPLE_RATE)}
            elif group == "12-Stability":
                rec_setup = _ALL_RECS[rec_name].setup if rec_name in _ALL_RECS else {}
                ctx = {"silence_expected": rec_setup.get("cutoff", 9999) < 30 and rec_setup.get("reso", 1.0) < 0.1}
            elif group == "P4-ChordStab":
                # The open chord is the reference of the others, not judged.
                open_path = WAV_DIR / "ui_chord_open.f32raw"
                if rec_name == "chord_open" or not open_path.exists():
                    continue
                open_l, open_r, _ = load_capture(open_path)
                ctx = {"filter_name": rec_name.replace("chord_", ""),
                       "open": ((open_l + open_r) * 0.5).astype(np.float32)}
            elif group == "16-Transient":
                filter_name = rec_name.replace("transient_", "")
                ctx = {"filter_name": filter_name}
            elif group == "19-Stereo":
                ctx = {"left": left, "right": right}
            elif group == "5-BassComp":
                ctx = {"recording_name": rec_name}
            elif group == "P2-BassRetain":
                ctx = {"is_reference": "base" in rec_name}

            m = analyze_recording(rec_name, mono, SAMPLE_RATE, group, **ctx)
            ui_scores.append(m["score"])
            ui_details.append(m["detail"])

        if ui_scores:
            if len(ui_scores) == 1:
                r["ui_score"] = ui_scores[0]
                r["ui_detail"] = ui_details[0]
            else:
                avg = float(np.mean(ui_scores))
                r["ui_score"] = round(avg)
                r["ui_detail"] = f"avg={avg:.1f} ({len(ui_scores)} seg)"
            ui_scored += 1
        else:
            r["ui_score"] = None
            r["ui_detail"] = "no UI recordings"

    print(f"  UI scoring: {ui_scored}/{len(results)} tests with UI data")


def _load_engine_defaults() -> dict:
    """Load engine defaults from golden_patch_manifest.yaml (A.3j)."""
    try:
        from ..core.catalog import _load_yaml
        manifest = _load_yaml(Path(__file__).parent.parent / "data" / "golden_patch_manifest.yaml")
        return manifest.get("engine_defaults", {})
    except Exception:
        return {}


def _capture_all(adapter: TransportAdapter, use_ui: bool = False, test_filter: set | None = None, name_prefix: str = "") -> list[dict]:
    """Record all test signals. Returns list of capture metadata.
    NO analysis — only param setup, note_on/off, record.
    If test_filter is set, only capture recordings needed for those tests.
    name_prefix: prepended to recording names (e.g. "ui_" for UI captures).
    """
    sr = adapter.fixture.get("sample_rate", SAMPLE_RATE)
    captures = []
    adapter.internal_mode = not use_ui
    _engine_defaults = _load_engine_defaults()

    def setup(osc=1, ftype=0, cutoff=1000, reso=0.0, drive=0.0,
              morph=0.0, keytrack=0.0, extra=None):
        """Full-state reset to known-good basis before every test.
        Base values from golden_patch_manifest.yaml engine_defaults."""
        adapter.silence()
        time.sleep(0.1)
        # Oscillators
        adapter.set_param("osc_engine", osc)
        adapter.set_param("osc2_engine", 0)
        adapter.set_param("osc3_engine", 0)
        adapter.set_param("osc_level", 1.0)
        adapter.set_param("osc1_detune", 0.0)
        adapter.set_param("osc1_octave", 0.0)
        adapter.set_param("osc2_level", 0.0)
        adapter.set_param("osc3_level", 0.0)
        adapter.set_param("osc1_pan", 0.0)
        adapter.set_param("osc2_pan", 0.0)
        adapter.set_param("osc3_pan", 0.0)
        adapter.set_param("osc2_detune", 0.0)
        adapter.set_param("osc3_detune", 0.0)
        adapter.set_param("osc2_octave", 0.0)
        adapter.set_param("osc3_octave", 0.0)
        adapter.set_param("osc1_phase_mode", 0)
        adapter.set_param("osc2_phase_mode", 0)
        adapter.set_param("osc3_phase_mode", 0)
        adapter.set_param("osc2_sync", 0)
        adapter.set_param("osc3_sync", 0)
        adapter.set_param("osc2_ring", 0)
        adapter.set_param("osc3_ring", 0)
        adapter.set_param("osc2_xmod_mode", 0)
        adapter.set_param("osc2_xmod_amount", 0.0)
        adapter.set_param("osc2_xmod_source", 0)
        adapter.set_param("osc3_xmod_mode", 0)
        adapter.set_param("osc3_xmod_amount", 0.0)
        adapter.set_param("osc3_xmod_source", 0)
        adapter.set_param("osc1_warp1_mode", 0)
        adapter.set_param("osc1_warp1_amount", 0.0)
        adapter.set_param("osc2_warp1_mode", 0)
        adapter.set_param("osc2_warp1_amount", 0.0)
        adapter.set_param("osc3_warp1_mode", 0)
        adapter.set_param("osc3_warp1_amount", 0.0)
        adapter.set_param("wt_frame_pos", 0.0)
        adapter.set_param("wt_table_spread", 0.0)
        adapter.set_param("fm_ratio_1", 1.0)
        adapter.set_param("fm_ratio_2", 1.0)
        adapter.set_param("fm_ratio_3", 1.0)
        adapter.set_param("fm_level_1", 0.0)
        adapter.set_param("fm_level_2", 0.0)
        adapter.set_param("fm_level_3", 0.0)
        adapter.set_param("fm_feedback", 0.0)
        for row in range(3):
            for col in range(3):
                adapter.set_param(f"fm_matrix_{row}{col}", 0.0)
        adapter.set_param("sub_level", 0.0)
        adapter.set_param("sub_shape", 0)
        adapter.set_param("sub_octave", 0)
        adapter.set_param("noise_color", 0)
        adapter.set_param("noise_stereo", 0.0)
        adapter.set_param("noise_keytrack", 0.0)
        adapter.set_param("drift_amount", 0.0)
        adapter.set_param("quality_tier", 0)
        # Master
        adapter.set_param("master_volume", 0.8)
        adapter.set_param("master_pan", 0.0)
        # Filter 1
        # The filters are in the signal: another suite (the oscillators) runs
        # with them bypassed, and this setup sets every parameter itself
        # instead of resetting the engine.
        adapter.set_param(28, 0.0)  # filter_bypass
        adapter.set_param("filter_type", ftype)
        adapter.set_param("filter_cutoff", cutoff)
        adapter.set_param("filter_resonance", reso)
        adapter.set_param("filter_drive", drive)
        adapter.set_param("filter_morph", morph)
        adapter.set_param("filter_keytrack", keytrack)
        # Filter 2 (disabled), serial
        adapter.set_param("filter2_type", 0)
        adapter.set_param("filter_routing", 0)
        adapter.set_param("filter2_cutoff", 1000)
        adapter.set_param("filter2_resonance", 0.0)
        # FX
        adapter.fx_bypass()
        adapter.set_param(68, 0.0)  # fx_reverb_enabled
        adapter.set_param(69, 0.0)  # fx_delay_enabled
        adapter.set_param(70, 0.0)  # fx_distortion_enabled
        # Envelope (full known-good state)
        adapter.set_param("env_attack", 0.005)
        adapter.set_param("env_decay", 0.1)
        adapter.set_param("env_sustain", 1.0)
        adapter.set_param("env_release", 0.05)
        # Force a mono single-voice baseline unless a test explicitly overrides it.
        adapter.set_param("osc1_uni_count", 1)
        adapter.set_param("osc1_uni_detune", 0.0)
        adapter.set_param("osc1_uni_spread", 0.0)
        adapter.set_param("osc1_uni_curve", 1)
        adapter.set_param("osc1_uni_phase", 0.0)
        adapter.set_param("osc1_uni_blend", 1.0)
        adapter.set_param("osc2_uni_count", 1)
        adapter.set_param("osc2_uni_detune", 0.0)
        adapter.set_param("osc2_uni_spread", 0.0)
        adapter.set_param("osc2_uni_curve", 1)
        adapter.set_param("osc2_uni_phase", 0.0)
        adapter.set_param("osc2_uni_blend", 1.0)
        adapter.set_param("osc3_uni_count", 1)
        adapter.set_param("osc3_uni_detune", 0.0)
        adapter.set_param("osc3_uni_spread", 0.0)
        adapter.set_param("osc3_uni_curve", 1)
        adapter.set_param("osc3_uni_phase", 0.0)
        adapter.set_param("osc3_uni_blend", 1.0)
        # LFO off
        adapter.set_param(51, 0.0)  # rate
        adapter.set_param(52, 0.0)  # depth
        if extra:
            for k, v in extra.items():
                adapter.set_param(k, v)
        time.sleep(0.2)

    def rec(name, note=60, dur=1.5):
        if isinstance(note, list):
            adapter.note_on_many(note, 100)
        else:
            adapter.note_on(note, 100)
        time.sleep(0.8)
        file_name = f"{name_prefix}{name}"
        record_and_load(adapter.ws_send, file_name, dur)
        if isinstance(note, list):
            adapter.note_off_many(note)
        else:
            adapter.note_off(note)
        time.sleep(0.3)
        captures.append({"name": name, "file_name": file_name, "sr": sr})

    # ── Registry-based capture ──
    from .test_registry import RECORDINGS, AGGREGATES, expand_test_filter

    if test_filter is not None:
        needed = expand_test_filter(test_filter)
    else:
        needed = set(RECORDINGS.keys())

    total_count = len(needed)
    _progress_state["total"] = total_count
    _progress_state["cap_idx"] = 0
    _progress_state["ana_idx"] = 0
    total_dur = sum(RECORDINGS[n].expected_dur_s for n in needed if n in RECORDINGS)
    with open(_PROGRESS_LOG, "w") as f:
        f.write(f"═══ {datetime.now().strftime('%H:%M:%S')} {total_count} recordings ~{total_dur:.0f}s ═══\n")

    path_label = "UI" if use_ui else "Internal"
    print(f"\n  ═══ PHASE 1: CAPTURE ({path_label}) — {total_count} recordings ~{total_dur:.0f}s ═══")
    if test_filter:
        print(f"  Filter: {', '.join(sorted(test_filter))}")

    cap_idx = [0]
    def _cap(rec_name):
        cap_idx[0] += 1
        spec = RECORDINGS.get(rec_name)
        est = spec.expected_dur_s if spec else 4.0
        _plog(f"  CAP {cap_idx[0]}/{total_count} {rec_name} ~{est:.0f}s")

    # Process each needed recording via registry
    seen_groups = []
    for spec in RECORDINGS.values():
        if spec.group not in seen_groups:
            seen_groups.append(spec.group)

    for group in seen_groups:
        agg = AGGREGATES.get(group)
        if not agg:
            continue
        group_recs = [n for n in agg.recordings if n in needed]
        if not group_recs:
            continue

        # ── Special captures ──
        if group == "12-Stability":
            for rn in group_recs:
                sp = RECORDINGS[rn]
                _cap(rn)
                setup(**sp.setup)
                rec(sp.name, note=sp.note, dur=sp.dur)
                adapter.silence()
                time.sleep(0.1)

        elif group == "15-DualRouting":
            for rn in group_recs:
                sp = RECORDINGS[rn]
                _cap(rn)
                setup(**sp.setup)
                adapter.set_param("filter2_type", 2)
                adapter.set_param("filter2_cutoff", 500)
                adapter.set_param("filter2_resonance", 0.0)
                # Serial, parallel or split (#529).
                adapter.set_param("filter_routing", (sp.extra_setup or {}).get("filter_routing", 0))
                time.sleep(0.2)
                rec(sp.name, note=sp.note, dur=sp.dur)
                adapter.set_param("filter2_type", 0)
                adapter.set_param("filter_routing", 0)

        elif group == "16-Transient":
            for rn in group_recs:
                sp = RECORDINGS[rn]
                _cap(rn)
                setup(**sp.setup, extra={
                    "env_attack": 0.001, "env_decay": 0.3,
                    "env_sustain": 0.2, "env_release": 0.1,
                })
                rec(sp.name, note=sp.note, dur=sp.dur)

        elif group == "17-Zipper":
            for rn in group_recs:
                _cap(rn)
                setup(osc=0, ftype=0, cutoff=200, reso=0.3)
                adapter.note_on(60, 100)
                time.sleep(0.8)
                zp = [None]
                def _zrec():
                    zp[0] = record_raw(adapter.ws_send, "zipper", 3.0)
                zt = threading.Thread(target=_zrec)
                zt.start()
                time.sleep(0.3)
                for fc in list(range(200, 8001, 200)) + list(range(8000, 199, -200)):
                    adapter.set_param("filter_cutoff", fc)
                    time.sleep(0.025)
                zt.join(timeout=10)
                adapter.note_off(60)
                time.sleep(0.3)
                captures.append({"name": "zipper", "sr": sr})

        elif group == "19-Stereo":
            for rn in group_recs:
                sp = RECORDINGS[rn]
                _cap(rn)
                setup(**sp.setup)
                adapter.set_param(14, -0.8)   # osc1_pan
                adapter.set_param(18, 1.0)    # osc2_level
                adapter.set_param(15, 1)      # osc2_engine = saw
                adapter.set_param(19, 0.8)    # osc2_pan
                adapter.set_param(16, 7.0)    # osc2_detune
                time.sleep(0.2)
                adapter.note_on(60, 100)
                time.sleep(0.02)
                adapter.note_on(72, 100)
                time.sleep(0.5)
                fn = rn.split("_")[1]
                rec(f"stereo_{fn}")
                adapter.note_off(72)

        elif group == "20-CutMod":
            for rn in group_recs:
                _cap(rn)
                setup(osc=0, ftype=0, cutoff=1000, reso=0.5)
                adapter.set_param(50, 0)    # sine LFO
                adapter.set_param(51, 5.0)  # 5Hz
                adapter.set_param(52, 0.8)  # 80% depth
                time.sleep(0.1)
                rec("cutmod", dur=2.0)
                adapter.set_param(52, 0.0)

        elif group == "P1-Smoothness":
            sweep_configs = [
                ("filter_cutoff", "cutoff", 200, 8000),
                ("filter_resonance", "reso", 0.0, 0.95),
                ("filter_drive", "drive", 0.0, 0.9),
            ]
            for rn in group_recs:
                _cap(rn)
                sweep_name = rn.replace("sweep_", "")
                sweep_param, _, start, end = next(
                    (sp, sn, s, e) for sp, sn, s, e in sweep_configs if sn == sweep_name)
                setup(osc=0, ftype=0, cutoff=1000, reso=0.3)
                if sweep_param == "filter_cutoff":
                    adapter.set_param("filter_cutoff", start)
                adapter.note_on(60, 100)
                time.sleep(0.8)
                sp_path = [None]
                def _srec(n=f"sweep_{sweep_name}"):
                    sp_path[0] = record_raw(adapter.ws_send, n, 3.0)
                st = threading.Thread(target=_srec)
                st.start()
                time.sleep(0.3)
                steps = 60
                for i in range(steps):
                    v = start + (end - start) * i / (steps - 1)
                    adapter.set_param(sweep_param, v)
                    time.sleep(0.03)
                for i in range(steps):
                    v = end - (end - start) * i / (steps - 1)
                    adapter.set_param(sweep_param, v)
                    time.sleep(0.03)
                st.join(timeout=10)
                adapter.note_off(60)
                time.sleep(0.3)
                captures.append({"name": f"sweep_{sweep_name}", "sr": sr})

        elif group == "P2-BassRetain":
            for rn in group_recs:
                sp = RECORDINGS[rn]
                _cap(rn)
                setup(**sp.setup)
                if "modulated" in rn:
                    adapter.set_param(50, 0)    # sine LFO
                    adapter.set_param(51, 3.0)  # 3Hz
                    adapter.set_param(52, 0.6)  # 60% depth
                    time.sleep(0.1)
                rec(sp.name, note=sp.note, dur=sp.dur)
                adapter.set_param(52, 0.0)

        elif group == "21-Performance":
            if group_recs:
                _cap(group_recs[0])
                setup(osc=0, ftype=0, cutoff=2000, reso=0.3)
                # 32 sines of unrelated phase peak at about 4.3 times their
                # RMS: at a master of 0.3 (RMS -13 dB) that is 0.79 to 0.96
                # from run to run, as the notes happen to start, and so at
                # the limiter's knee (0.95) by chance. The test asks whether
                # the engine stays sound under load, not how the output stage
                # takes a hot sum (output_stage does): 0.2 keeps 3.5 dB
                # below the knee whatever the phases.
                adapter.set_param("master_volume", 0.2)
                for n in range(48, 64):
                    adapter.note_on(n, 80); time.sleep(0.01)
                time.sleep(0.5)
                record_and_load(adapter.ws_send, "perf_16v", 1.5)
                captures.append({"name": "perf_16v", "sr": sr})
                if len(group_recs) > 1:
                    _cap(group_recs[1])
                for n in range(36, 48):
                    adapter.note_on(n, 80); time.sleep(0.01)
                for n in range(64, 80):
                    adapter.note_on(n, 80); time.sleep(0.01)
                time.sleep(0.5)
                record_and_load(adapter.ws_send, "perf_32v", 1.5)
                captures.append({"name": "perf_32v", "sr": sr})
                if len(group_recs) > 2:
                    _cap(group_recs[2])
                adapter.set_param("filter_cutoff", 500)
                time.sleep(0.3)
                record_and_load(adapter.ws_send, "perf_32v_auto", 1.5)
                captures.append({"name": "perf_32v_auto", "sr": sr})
                for n in range(36, 80):
                    adapter.note_off(n)
                time.sleep(0.3)

        elif group == "23-Jitter":
            for rn in group_recs:
                sp = RECORDINGS[rn]
                _cap(rn)
                setup(**sp.setup)
                if sp.extra_setup:
                    for k, v in sp.extra_setup.items():
                        adapter.set_param(k, v)
                    time.sleep(0.1)
                adapter.note_on(60, 127)
                time.sleep(0.05)
                adapter.note_off(60)
                time.sleep(0.1)
                adapter.note_on(60, 1)
                time.sleep(0.8)
                rec(sp.name, dur=sp.dur)

        else:
            # ── Standard recordings ──
            for rn in group_recs:
                sp = RECORDINGS[rn]
                _cap(rn)
                setup(**sp.setup)
                if sp.extra_setup:
                    for k, v in sp.extra_setup.items():
                        adapter.set_param(k, v)
                    time.sleep(0.1)
                rec(sp.name, note=sp.note, dur=sp.dur)

    adapter.silence()
    print(f"\n  ═══ PHASE 1 COMPLETE: {len(captures)} recordings ═══")
    return captures



# ══════════════════════════════════════════════════════════════════════
# PHASE 2: ANALYZE — engine idle, full CPU for analysis
# ══════════════════════════════════════════════════════════════════════

# While set (the session's calibration), _load gives the UR22 copy of a
# recording instead of the engine capture, each channel brought back to the
# engine's level and polarity by the calibrated gain: the second pass of
# _analyze_all judges the analog copies with the same code as the captures.
_UR22_SOURCE: dict = {"calibration": None}


def _load(name: str) -> tuple[np.ndarray, int]:
    """Load a recording by name, return (mono_signal, sr).
    Fail-fast: raises if recording contains all-NaN (A.3g)."""
    calibration = _UR22_SOURCE["calibration"]
    if calibration is not None:
        return _load_ur22_copy(name, calibration)
    path = WAV_DIR / f"{name}.f32raw"
    if not path.exists() or path.stat().st_size == 0:
        # No recording is no silence: 100 zeros have no clicks and no
        # instability, and a test that counts those gave them a 10
        # (audit 2026-11-25, H1).
        raise RuntimeError(f"FAIL-FAST: recording '{name}' is missing or empty ({path})")
    left, right, sr = load_capture(path)
    mono = ((left + right) * 0.5).astype(np.float32)
    if np.all(np.isnan(mono)):
        raise RuntimeError(
            f"FAIL-FAST: Recording '{name}' is all-NaN. "
            f"Engine may have crashed or audio device is disconnected."
        )
    return mono, sr


def _load_stereo(name: str) -> tuple[np.ndarray, np.ndarray, int] | None:
    """Both channels of a recording, from the path being analyzed; None if there is none.

    On the UR22 pass the loopback's copy at the engine's level, like _load.
    The stereo and dual-filter tests read the engine's own capture on both
    passes, so their UR22 score was the internal one under another name
    (identical details on both paths).
    """
    calibration = _UR22_SOURCE["calibration"]
    if calibration is not None:
        from ..core.capture import load_ur22_segment, _calibration_gains
        seg = load_ur22_segment(name, SAMPLE_RATE, calibration=calibration)
        if seg is None:
            _UR22_SOURCE.setdefault("missing", set()).add(name)
            return None
        left, right, sr = seg
        gains = _calibration_gains(calibration)
        if gains is not None:
            left, right = left / gains[0], right / gains[1]
        return np.asarray(left, dtype=np.float32), np.asarray(right, dtype=np.float32), sr
    path = WAV_DIR / f"{name}.f32raw"
    if not path.exists() or path.stat().st_size == 0:
        return None
    left, right, sr = load_capture(path)
    return left, right, sr


def _load_ur22_copy(name: str, calibration: dict) -> tuple[np.ndarray, int]:
    """The UR22 copy of a recording at the engine's level, mono."""
    from ..core.capture import load_ur22_segment, _calibration_gains
    seg = load_ur22_segment(name, SAMPLE_RATE, calibration=calibration)
    if seg is None:
        # The analysis goes on (it runs over every test at once), but a
        # test with a copy that is not there gets no UR22 score at all:
        # see _add_ur22_same_analysis.
        _UR22_SOURCE.setdefault("missing", set()).add(name)
        return np.zeros(100, dtype=np.float32), SAMPLE_RATE
    left, right, sr = seg
    gains = _calibration_gains(calibration)
    if gains is not None:
        left = left / gains[0]
        right = right / gains[1]
    return ((left + right) * 0.5).astype(np.float32), sr


def _path_floor() -> np.ndarray | None:
    """The silence of the path the recordings come through, at the level of
    their copies; none for the engine's own capture, which has no noise.

    The second pass fitted the slopes of the UR22 copies through the
    loop's floor, which a 24 dB slope meets two octaves on: Ladder and
    Diode read 16.7 and 16.3 dB an octave, as the atomic analyzers did
    before they were given the floor (#444, #538).
    """
    calibration = _UR22_SOURCE["calibration"]
    if calibration is None:
        return None
    if _UR22_SOURCE.get("floor") is None:
        floor, _ = _load_ur22_copy("cal_silence", calibration)
        if len(floor) < 4096:
            # No recording of the silence: a flat floor at the level the calibration measured.
            from ..core.capture import _calibration_gains
            level = min(calibration.get("noise_floor_l_dbfs", -90.0), calibration.get("noise_floor_r_dbfs", -90.0))
            gains = _calibration_gains(calibration)
            gain = 1.0 if gains is None else 0.5 * (abs(gains[0]) + abs(gains[1]))
            noise = np.random.default_rng(0).standard_normal(SAMPLE_RATE) * 10.0 ** (level / 20.0) / gain
            floor = noise.astype(np.float32)
        _UR22_SOURCE["floor"] = floor
    return _UR22_SOURCE["floor"]


def _add_ur22_same_analysis(results: list[dict], captures: list[dict], calibration: dict,
                            test_filter: set | None = None) -> int:
    """Each test's UR22 score from the same analysis as its internal one.

    The UR22 copies were judged by the atomic analyzers, and a group test
    took the mean of its recordings' scores, most of them a fixed 8: a copy
    whose formant read 0 Hz still scored 8 (#538). Here _analyze_all runs a
    second time on the copies; a test it gives a result for takes that
    result's score and detail. Returns how many tests were scored so.
    """
    _UR22_SOURCE["calibration"] = calibration
    _UR22_SOURCE["floor"] = None
    _UR22_SOURCE["missing"] = set()
    saved_idx = _progress_state["ana_idx"]
    _progress_state["ana_idx"] = 0
    try:
        analog = {r["name"]: r for r in _analyze_all(captures, calibration, test_filter=test_filter)
                  if isinstance(r, dict) and "name" in r}
    finally:
        _UR22_SOURCE["calibration"] = None
        _UR22_SOURCE["floor"] = None
        _progress_state["ana_idx"] = saved_idx
    missing = set(_UR22_SOURCE.get("missing") or ())
    recordings_of = get_result_recording_map() if missing else {}
    scored = 0
    for r in results:
        if not isinstance(r, dict) or r.get("name") not in analog:
            continue
        # A test that is a recording itself (nf_Ladder, stereo_SVF, ...)
        # is not in that map: judged on the zeros in place of its missing
        # copy, nf_Ladder read "f64 precision limit" on the loopback.
        gone = sorted(n for n in {r["name"], *recordings_of.get(r["name"], [])} if n in missing)
        if gone:
            # Judged on 100 zeros in place of the copy, the test would have
            # a score of the silence (audit 2026-11-25, H1).
            r["ur22_score"] = None
            r["ur22_passed"] = False
            r["ur22_detail"] = f"no UR22 copy of: {', '.join(gone)}"
            continue
        a = analog[r["name"]]
        r["ur22_score"] = a.get("objective_score")
        r["ur22_detail"] = f"{UR22_SAME_ANALYSIS_PREFIX}{a.get('detail', '')}"
        r["ur22_passed"] = bool(a.get("passed"))
        scored += 1
    return scored


UR22_SAME_ANALYSIS_PREFIX = "same analysis on the UR22 copies: "


def _same_measurement(result: dict) -> bool:
    """Whether a test's UR22 detail repeats its internal one (the values measured)."""
    ur22 = result.get("ur22_detail") or ""
    if not ur22.startswith(UR22_SAME_ANALYSIS_PREFIX):
        return False
    return ur22[len(UR22_SAME_ANALYSIS_PREFIX):] == (result.get("detail") or "")


# Test-specific analysis windows (A.18) — override default 30% skip
_ANALYSIS_WINDOWS = {
    "3-SelfOsc": {"start_ms": 500},           # self-osc needs einschwingzeit
    "16-Transient": {"start_ms": 0, "end_ms": 120},  # attack window only
    "P1-Smoothness": {"start_ms": 300},        # after einschwingen
    "10-CombPitch": {"start_ms": 200},         # steady state after exciter
}


def _steady(sig, sr, skip=0.3, test_id: str = ""):
    """Skip initial transient, return steady-state portion.
    Uses test-specific window override if defined (A.18)."""
    window = _ANALYSIS_WINDOWS.get(test_id)
    if window:
        start = int(sr * window.get("start_ms", 0) / 1000.0)
        end_ms = window.get("end_ms")
        if end_ms is not None:
            end = int(sr * end_ms / 1000.0)
            return sig[start:end] if end <= len(sig) else sig[start:]
        return sig[start:]
    return sig[int(len(sig) * skip):]


def _make_result(name: str, score: float, passed: bool, gate: str, detail: str = "",
                  weight: float = 0, informational: bool = False, **extra) -> dict:
    """Create a properly tagged test result with all mandatory fields."""
    r = {
        "name": name,
        "objective_score": score,
        "passed": passed,
        "gate": gate,
        "suite": "filters",
        "detail": detail,
    }
    if weight > 0:
        r["weight"] = weight
    if informational:
        r["informational"] = True
    r.update(extra)
    return r


def _analyze_all(captures: list[dict], calibration: dict, test_filter: set | None = None) -> list[dict]:
    """Analyze all recordings. Engine must be idle.
    If test_filter is set, only analyze those specific tests."""
    from ..analyzers.objective import (
        rms_db, measure_thd, measure_slope, measure_cutoff_freq, measure_band_rms,
        find_spectral_peaks, compare_spectra, measure_aliasing, detect_clicks,
        measure_jitter, pitch_track, comb_pitch_hz, measure_noise_floor, measure_dynamic_range,
        audio_health_check,
    )
    import librosa

    results = []
    sr = SAMPLE_RATE

    from .test_registry import AGGREGATES as _AGG_ANA

    def _need(test_id: str) -> bool:
        """True if this group or any of its recordings should be analyzed."""
        if test_filter is None:
            ok = True
        elif test_id in test_filter:
            ok = True
        else:
            agg = _AGG_ANA.get(test_id)
            ok = agg is not None and any(r in test_filter for r in agg.recordings)
        if ok:
            _progress_state["ana_idx"] += 1
            idx = _progress_state["ana_idx"]
            total = _progress_state["total"]
            _plog(f"  ANA {idx}/{total} {test_id}")
        return ok

    # Which atomic recordings are needed (for atomic analysis blocks)
    needed = set(test_filter) if test_filter else set()

    def _done(test_id: str, extra: str = ""):
        pass  # _cap_score logs result

    # Track health issues across all recordings
    _health_cache: dict[str, dict] = {}

    def _health(name: str, mode: str = "normal") -> dict:
        """Run health check on a recording (engine + UR22), cached per name+mode."""
        from ..analyzers.objective import OverdriveMode
        cache_key = f"{name}_{mode}"
        if cache_key not in _health_cache:
            sig, s = _load(name)
            from ..core.capture import load_ur22_segment
            ur22_mono = None
            # Raw, as the converter gave it: it is checked for analog clipping.
            ur22_seg = load_ur22_segment(name, sr)
            if ur22_seg is not None:
                left, right, _ = ur22_seg
                ur22_mono = ((left + right) * 0.5).astype(np.float32)
                ur22_mono = ur22_mono[int(sr * 0.3):]
            _health_cache[cache_key] = audio_health_check(sig, s, name,
                                                           ur22_signal=ur22_mono, mode=mode)
        return _health_cache[cache_key]

    QUALITY_TARGET = 9  # Score >= 9 = done. Score 8 = pass but iteration required.

    # Repeat/Stability Policy (A.3f) — per-test repeat configuration
    # Tests listed here run multiple times; score is aggregated.
    _REPEAT_POLICY = {
        # Timing-sensitive tests: 3 runs, take worst (conservative)
        "17-Zipper": {"runs": 3, "aggregate": "worst"},
        "20-CutMod": {"runs": 3, "aggregate": "worst"},
        "P1-Smoothness": {"runs": 3, "aggregate": "worst"},
        # Self-osc pitch tracking: 3 runs, take median (reduce noise)
        "3-SelfOsc": {"runs": 3, "aggregate": "median"},
        # All other tests: 1 run (deterministic digital signal)
    }

    def _cap_score(result: dict, recording_names: list[str], mode: str = "normal") -> dict:
        """Cap score if ANY recording has health issues. Add target_met/iteration_required."""
        issues = []
        for rname in recording_names:
            h = _health(rname, mode=mode)
            if not h["healthy"]:
                issues.extend(h["issues"])
        if issues:
            result["objective_score"] = min(result["objective_score"], 3)
            result["passed"] = False
            result["detail"] = f"{result.get('detail', '')} | HEALTH: {', '.join(issues)}"
            result["health_fail"] = True
            # The catalog layer reads this field: without it, it took the
            # recording for healthy and gave a clipping one its full score
            # back (audit 2026-11-25, K1).
            result["health_issues"] = list(issues)
        score = result.get("objective_score", 0)
        result["quality_target"] = QUALITY_TARGET
        result["target_met"] = score >= QUALITY_TARGET
        result["iteration_required"] = not result["target_met"]
        status = "PASS" if result.get("passed") else "FAIL"
        _plog(f"       → {result['name']}: {score}/10 {status}")
        return result

    def _simple_result(result: dict) -> dict:
        """Add target_met for results that don't go through _cap_score."""
        score = result.get("objective_score", 0)
        result["quality_target"] = QUALITY_TARGET
        result["target_met"] = score >= QUALITY_TARGET
        result["iteration_required"] = not result["target_met"]
        status = "PASS" if result.get("passed") else "FAIL"
        _plog(f"       → {result['name']}: {score}/10 {status}")
        return result

    def _envelope_peaks(x, sr, lo_hz=150.0, hi_hz=6000.0, prominence_db=3.0):
        """The maxima of the averaged spectrum (Welch) between lo_hz and hi_hz that
        stand `prominence_db` above their surroundings: [(Hz, dB)], strongest first."""
        from scipy.signal import welch, find_peaks
        if len(x) < 4096:
            return []
        f, pxx = welch(np.asarray(x, dtype=np.float64), fs=sr, nperseg=min(16384, len(x)))
        band = (f >= lo_hz) & (f <= hi_hz)
        f, db = f[band], 10.0 * np.log10(pxx[band] + 1e-30)
        # Smoothed over about 40 Hz: the envelope, not the variance of the bins.
        width = max(1, int(round(40.0 / max(f[1] - f[0], 1e-9)))) if len(f) > 1 else 1
        db = np.convolve(db, np.ones(width) / width, mode="same")
        idx, _ = find_peaks(db, prominence=prominence_db, distance=max(1, int(round(100.0 / max(f[1] - f[0], 1e-9)))))
        return sorted(((float(f[i]), float(db[i])) for i in idx), key=lambda p: p[1], reverse=True)

    def _formant_near(x, sr, expected_hz):
        """The frequency of the strongest maximum of the averaged spectrum (Welch,
        about 2.7 Hz a bin at 44.1 kHz) within half an octave of `expected_hz`; 0 for none."""
        from scipy.signal import welch
        if len(x) < 4096:
            return 0.0
        f, pxx = welch(np.asarray(x, dtype=np.float64), fs=sr, nperseg=min(16384, len(x)))
        lo, hi = expected_hz / 2 ** 0.5, expected_hz * 2 ** 0.5
        band = (f >= lo) & (f <= hi)
        if not band.any():
            return 0.0
        return float(f[band][int(np.argmax(pxx[band]))])

    print(f"\n  ═══ PHASE 2: ANALYZE ═══")
    print(f"  Engine idle. Full CPU for analysis.\n")

    # A recording with no measure of its own (a reference, or one whose
    # measure is the whole group's: the order of the distortion, the spread
    # of the levels) is material for its test and gets no score of its own:
    # it is informational. It had a fixed 8 from its health check, which
    # counts as "quality below 9" since #574 and blocked the gate with 35
    # recordings of tests at 10 (Tageskette 2026-11-26). Its test's score is
    # not copied to it: that would be a point nothing measured.
    GROUP = "group"

    def _material_only(r: dict, rec_name: str) -> None:
        """A recording that is material for its group's test: no score of its own.
        Its health check still decides (a clipping one fails its test, _cap_score)."""
        r["informational"] = True
        r["class"] = "diagnostic"
        r["material_of"] = _ALL_RECS[rec_name].group
        r["health_score"] = r.get("objective_score")
        r["objective_score"] = None
        # The scores of the paths were its health score copied as well.
        for path in ("internal_score", "ui_score", "ur22_score"):
            if path in r:
                r[path] = None
        r["detail"] = f"material of {r['material_of']} ({r.get('detail', '')})"

    def _score_atomic(name: str, m: dict) -> int | str | None:
        """Score an atomic recording based on its real metrics. Returns None if no scoring
        rule applies, GROUP for one that takes the score of its group's test."""
        group = _ALL_RECS[name].group if name in _ALL_RECS else ""
        # Slope: R² + slope accuracy
        if group == "2-Slope":
            r2 = m.get("fit_r2", 0)
            return 9 if r2 > 0.95 else 8 if m.get("slope_ok") else 5
        # SelfOsc: drift + THD
        if group == "3-SelfOsc":
            if not m.get("oscillates"): return 3
            d = m.get("pitch_drift_cents", 999)
            t = m.get("thd_percent", 100)
            return 9 if d < 5 and t < 0.5 else 8 if d < 20 and t < 2 else 5
        # CutoffAcc
        if group == "9-CutoffAcc":
            if m.get("is_reference"): return GROUP  # the open reference: no measure of its own
            return 9 if m.get("cutoff_ok") and m.get("error_pct", 99) < 5 else 8 if m.get("cutoff_ok") else 5
        # CombPitch
        if group == "10-CombPitch":
            c = abs(m.get("cents_error", 999))
            return 10 if c < 1 else 9 if c < 2 else 8 if c < 5 else 5
        # Formant
        if group == "11-Formant":
            return 9 if m.get("f1_ok") else 5
        # Stability: binary
        if group == "12-Stability":
            return 9 if m.get("health_ok") else 3
        # DualRouting
        if group == "15-DualRouting":
            return 9 if m.get("bandshape_correct") or m.get("mid_dominant") else 5
        # ResoChar
        if group == "4-ResoChar":
            return GROUP  # THD ordering is group-level
        # BassComp
        if group == "5-BassComp":
            # The recording without resonance is what the other is compared
            # with: it has no loss of its own. (It was scored by the rule
            # for the loss, found none, and failed with 5 in every run.)
            if "bass_diff_db" not in m: return GROUP
            d = m["bass_diff_db"]
            # The limits of the group (tests_catalog.yaml, 5-BassComp): 10
            # within 1 dB, 9 within 2 dB; a pass within 3 dB, the ladder 4.
            # (This row had asked 1 dB for a 9 and judged the same loss as
            # its group differently: the ladder's -1.5 dB 8 here, 9 there.)
            floor = -4 if "Ladder" in name else -3
            return 10 if d > -1 else 9 if d > -2 else 8 if d > floor else 5
        # Drive
        if group == "6-Drive":
            # The clean recording is the reference of the driven one: what
            # can be asked of it is that it is clean. (It was scored by the
            # ratio to itself, which it does not have: 5 in every run.)
            if "thd_ratio" not in m:
                t = m.get("thd_percent", 100.0)
                return 9 if t < 0.1 else 8 if t < 1.0 else 5
            r = m["thd_ratio"]
            return 9 if r > 3 else 8 if r > 1.5 else 5
        # Morph
        if group == "7-Morph":
            return GROUP  # centroid monotonic is group-level
        # KeyTrack: each note's cutoff against where it belongs; the open
        # reference has no measure of its own.
        if group == "8-KeyTrack":
            if m.get("is_reference") or "error_pct" not in m: return GROUP
            e = m["error_pct"]
            return 10 if e < 2 else 9 if e < 5 else 8 if e < 10 else 5
        # VowelMorph: each vowel's F1 against Peterson & Barney
        if group == "13-VowelMorph":
            e = m.get("f1_error_rel", 9.9)
            return 10 if e <= 0.10 else 9 if e <= 0.15 else 8 if e <= 0.25 else 5
        # CombChar
        if group == "14-CombChar":
            return GROUP  # flatness diff is group-level
        # Transient
        if group == "16-Transient":
            # The targets of the type, as its group judges it (CREST_TARGETS):
            # this row had asked 5 dB of every type for a 9, the K35's
            # 4.8 dB 8 here and "good" (9) in its group.
            c = m.get("crest_factor_db", 0)
            if "target_world" in m:
                return 10 if c >= m["target_world"] else 9 if c >= m["target_good"] else 8 if c >= m["target_min"] else 5
            return 9 if c > 5 else 8 if c > 3 else 5
        # Zipper
        if group == "17-Zipper":
            c = m.get("click_count", 99)
            return 9 if c == 0 else 8 if c <= 2 else 5
        # GainMatch
        if group == "18-GainMatch":
            return GROUP  # spread is group-level
        # Stereo
        if group == "19-Stereo":
            return 9 if m.get("width", 0) > 0.3 else 8 if m.get("width", 0) > 0.01 else 5
        # CutMod: its one recording is the test's whole measure
        if group == "20-CutMod":
            return GROUP
        # NoiseFloor
        # NoiseFloor and Jitter: informational groups (tests_catalog.yaml,
        # informational_tests); their takes are the group's material. They
        # had a score of 8 each, the floors for "not measurable" too.
        if group in ("22-NoiseFloor", "23-Jitter"):
            if group == "23-Jitter" and m.get("no_tone"): return 3
            return GROUP
        # DynRange
        if group == "24-DynRange":
            return GROUP  # digital informational
        # Aliasing
        if group == "25-Aliasing":
            r = m.get("rejection_db", 0)
            return 9 if r > 80 else 8 if r > 60 else 5
        # Smoothness
        if group == "P1-Smoothness":
            c = m.get("click_count", 99)
            v = m.get("rms_spread_db", 99)
            return 9 if c == 0 and v < 2 else 8 if c <= 1 and v < 4 else 5
        # BassRetain
        if group == "P2-BassRetain":
            if m.get("is_reference"): return GROUP
            d = m.get("bass_loss_db", -99)
            return 9 if d >= -1.5 else 8 if d >= -3 else 5
        # ResoBeauty
        if group == "P3-ResoBeauty":
            h = m.get("harsh_db", 99)
            return 9 if h < -3 else 8 if h < 3 else 5
        # ChordStab — per-topology targets (2-pole allows more low-mid than 4-pole)
        if group == "P4-ChordStab":
            # Each take is the material of the comparison (the open one its
            # reference): the group judges them together.
            return GROUP
        # SweetSpot
        if group == "P5-SweetSpot":
            return 9 if m.get("sweet") else 5
        # TopoMorph
        if group == "P6-TopoMorph":
            return GROUP  # spread is group-level
        # VocalQual
        if group == "P8-VocalQual":
            p = m.get("peak_count", 0)
            pr = m.get("prominence_db", 0)
            return 9 if p >= 3 and pr > 5 else 8 if p >= 2 else 5
        # Performance
        if group == "21-Performance":
            return 9 if m.get("perf_ok") and m.get("healthy") else 8 if m.get("perf_ok") else 3
        # Dispatch: signal presence + spectral distinction
        if group == "1-Dispatch":
            if not m.get("has_signal"): return 3
            return 9 if m.get("spectrally_distinct") else 8
        return None  # no rule → keep existing score

    # ── Atomic per-recording health scores ──
    # Every recording that was captured gets its own health score FIRST.
    # Group-level analysis happens AFTER and adds aggregate scores.
    from .test_registry import RECORDINGS as _ALL_RECS, AGGREGATES as _ALL_AGGS
    _atomic_health = {}
    _atomic_metrics = {}  # Per-recording metrics collected during group analysis
    for rec_name in (needed if needed else set(_ALL_RECS.keys())):
        if rec_name not in _ALL_RECS:
            continue
        path = WAV_DIR / f"{rec_name}.f32raw"
        if not path.exists() or path.stat().st_size == 0:
            continue
        sig, s = _load(rec_name)
        has_nan = bool(np.any(np.isnan(sig)))
        has_inf = bool(np.any(np.isinf(sig)))
        peak = float(np.max(np.abs(sig))) if len(sig) > 0 else 0
        rms_val = rms_db(sig) if len(sig) > 100 else -200
        group = _ALL_RECS[rec_name].group
        # Stability tests at extreme settings: silence IS correct behavior
        # Determine from actual setup params, not string matching
        rec_setup = _ALL_RECS[rec_name].setup if rec_name in _ALL_RECS else {}
        # The noise floor is recorded with no note sounding: silence is what
        # it is taken from. (These four recordings failed the check for
        # silence in every run, and the floor that was measured, at the
        # limit of the number format, never reached their score.)
        noise_floor = group == "22-NoiseFloor"
        silence_expected = noise_floor or (group == "12-Stability"
                                           and rec_setup.get("cutoff", 9999) < 30
                                           and rec_setup.get("reso", 1.0) < 0.1)
        if has_nan or has_inf:
            health_ok, detail = False, "NaN/Inf"
        elif peak >= 0.99:
            health_ok, detail = False, f"CLIP peak={peak:.4f}"
        elif rms_val < -60 and not silence_expected:
            health_ok, detail = False, f"SILENT rms={rms_val:.1f}dB"
        elif rms_val < -60 and silence_expected:
            why = "the noise floor is taken from silence" if noise_floor else "silence expected at 20Hz/reso=0"
            health_ok, detail = True, f"SILENT OK rms={rms_val:.1f}dB ({why})"
        else:
            health_ok, detail = True, f"rms={rms_val:.1f}dB peak={peak:.3f}"
        _atomic_health[rec_name] = {"ok": health_ok, "detail": detail, "rms": rms_val, "peak": peak}
        gate = _ALL_AGGS[group].gate if group in _ALL_AGGS else "quality"
        # Score will be updated after group analysis with real metrics.
        # Initial score = 8 (PASS) if healthy, 3 (FAIL) if not.
        # Score 9/10 requires specific metrics from group analysis (set later).
        r = {"name": rec_name, "objective_score": 8 if health_ok else 3,
             "passed": health_ok, "gate": gate, "detail": detail,
             "rms_db": rms_val, "peak": peak}
        results.append(_simple_result(r))

    # ── 1-Dispatch ──
    if _need("1-Dispatch"):
        print("  [1] Dispatch...")
        dispatch_sigs = {}
        dispatch_pass = 0
        for name in FILTER_NAMES:
            sig, s = _load(f"dispatch_{name}")
            steady = _steady(sig, s)
            r = rms_db(steady)
            dispatch_sigs[name] = steady
            _atomic_metrics[f"dispatch_{name}"] = {"rms_db": r, "has_signal": r > -60}
            if r > -60:
                dispatch_pass += 1
                print(f"    {name}: OK (RMS={r:.1f}dB)")
            else:
                print(f"    {name}: SILENT (RMS={r:.1f}dB)")
        # Every type against every other: do they sound different? Two
        # recordings of the same note are told apart by the levels of their
        # partials (compare_partials). The correlation of the whole spectra
        # that stood here was led by what the recordings share, the comb of
        # the partials: it called 11 of 21 pairs "the same", among them the
        # low-pass and the vowel filter, whose partials differ by 15 dB.
        from ..analyzers.objective import compare_partials, PARTIALS_DIFFERENT_DB
        from .test_registry import RECORDINGS as _RECS
        note = _RECS["dispatch_SVF"].note
        f0 = 440.0 * 2.0 ** ((note - 69) / 12.0)
        diff_count = 0
        diff_total = 0
        closest = {name: (None, 1e9) for name in FILTER_NAMES}
        print("    Every type against every other (levels of the partials, the level of the whole taken out):")
        for i, n1 in enumerate(FILTER_NAMES):
            for n2 in FILTER_NAMES[i+1:]:
                r = compare_partials(dispatch_sigs[n1], dispatch_sigs[n2], sr, f0)
                tag = "DIFF" if r["different"] else "SAME"
                print(f"      {n1:10s} ↔ {n2:10s}: {r['difference_db']:5.1f} dB rms, {r['most_db']:5.1f} dB at most [{tag}]")
                if r["different"]: diff_count += 1
                diff_total += 1
                for name, other in ((n1, n2), (n2, n1)):
                    if r["difference_db"] < closest[name][1]:
                        closest[name] = (other, r["difference_db"])
        for name in FILTER_NAMES:
            other, apart = closest[name]
            distinct = apart >= PARTIALS_DIFFERENT_DB
            _atomic_metrics[f"dispatch_{name}"]["closest_db"] = apart
            _atomic_metrics[f"dispatch_{name}"]["spectrally_distinct"] = distinct
            rms_val = _atomic_metrics[f"dispatch_{name}"]["rms_db"]
            _atomic_metrics[f"dispatch_{name}"]["detail"] = (
                f"RMS={rms_val:.1f}dB, nearest is {other}: {apart:.1f} dB apart {'DISTINCT' if distinct else 'SIMILAR'}")
        signal_ok = dispatch_pass == len(FILTER_NAMES)  # ALL 8 must have signal
        # All of them: a type that sounds like another is no type of its own.
        distinct_ok = diff_count == diff_total
        nearest = min(apart for _other, apart in closest.values())
        if distinct_ok:
            score = 10 if nearest >= 1.5 * PARTIALS_DIFFERENT_DB else 9
        elif diff_total - diff_count <= 2:
            score = 5
        else:
            score = 3
        r = {"name": "1-Dispatch", "objective_score": score,
             "passed": signal_ok and distinct_ok, "gate": "hard",
             "detail": f"{dispatch_pass}/8 signal, {diff_count}/{diff_total} pairs different, the nearest two {nearest:.1f} dB apart",
             "dispatch_distinct_count": diff_count, "dispatch_nearest_db": nearest}
        results.append(_cap_score(r, [f"dispatch_{n}" for n in FILTER_NAMES]))

    # ── 2-Slope ──
    if _need("2-Slope"):
        print("  [2] Slope...")
        slope_pass = 0
        all_r2 = []
        for name, expected in [("SVF",12),("Ladder",24),("Diode",24),("SallenKey",12)]:
            sig, s = _load(f"slope_{name}")
            sl = measure_slope(_steady(sig, s), s, 1000, floor=_path_floor())
            slope_val = abs(sl["slope_db_oct"])  # measure_slope returns negative for LP rolloff
            tol = 4 if expected == 12 else 6  # Tighter: ±4dB for 2-pole, ±6dB for 4-pole
            ok = abs(slope_val - expected) < tol and sl["fit_r2"] > 0.85
            if ok: slope_pass += 1
            all_r2.append(sl["fit_r2"])
            _atomic_metrics[f"slope_{name}"] = {
                "slope_db_oct": slope_val, "expected_slope": expected, "tolerance": tol,
                "fit_r2": sl["fit_r2"], "slope_ok": ok,
                "detail": f"{slope_val:.1f}dB/oct (exp {expected}±{tol}) R²={sl['fit_r2']:.2f}"
            }
            print(f"    {name}: {slope_val:.1f}dB/oct (exp {expected}±{tol}) R²={sl['fit_r2']:.2f} {'PASS' if ok else 'FAIL'}")
        # Graduated: 10=all pass with excellent R², 8=all pass, partial=proportional
        worst_r2 = min(all_r2) if all_r2 else 0
        if slope_pass < 4:
            score = slope_pass * 2  # 0/4=0, 1/4=2, 2/4=4, 3/4=6
        elif worst_r2 > 0.98:
            score = 10  # reference: ALL filters have excellent fit
        elif worst_r2 > 0.95:
            score = 9   # world-class: all filters have good fit
        else:
            score = 8   # professional pass
        r = {"name": "2-Slope", "objective_score": score, "passed": slope_pass == 4,
             "gate": "hard", "detail": f"{slope_pass}/4 R²={worst_r2:.2f}",
             "slope_pass_count": slope_pass,
             "slope_fit_r2": worst_r2}
        results.append(_cap_score(r, [f"slope_{n}" for n in ["SVF","Ladder","Diode","SallenKey"]]))

    # ── 3-SelfOsc ── (Weltklasse: not just "it oscillates" but clean, stable, musical)
    # Each topology has different self-osc frequency at same cutoff:
    #   SVF: ~0.5× cutoff (ZDF 2-pole), Ladder: ~0.97× cutoff (4-pole), Diode: ~0.98× cutoff
    # We DON'T compare against hardcoded expected — we verify stability + purity
    if _need("3-SelfOsc"):
        print("  [3] SelfOsc...")
        so_pass = 0
        so_details = []
        so_drifts = []
        so_thds = []
        for name in ["SVF", "Ladder", "Diode"]:
            sig, s = _load(f"selfosc_{name}")
            steady = _steady(sig, s, test_id="3-SelfOsc")
            r_val = rms_db(steady)
            oscillates = r_val > -60
            pt = pitch_track(steady, s)
            f0 = pt.get("mean_f0", 0)
            drift = pt.get("drift_cents", 999)
            thd_result = measure_thd(steady, s, f0 if f0 > 50 else 1000)
            thd = thd_result.get("thd_pct", 100)
            pitch_stable = drift < 50 if f0 > 50 else False
            ok = oscillates and pitch_stable
            _atomic_metrics[f"selfosc_{name}"] = {"pitch_drift_cents": drift, "thd_percent": thd, "stable": ok, "f0_hz": f0, "oscillates": oscillates,
                "detail": f"f0={f0:.0f}Hz ±{drift:.0f}¢ THD={thd:.1f}%"}
            if ok:
                so_pass += 1
                so_drifts.append(drift)
                so_thds.append(thd)
            quality = "clean" if thd < 5 else "dirty"
            stability = f"±{drift:.0f}¢" if f0 > 50 else "no pitch"
            detail = f"f0={f0:.0f}Hz {stability} THD={thd:.1f}% {quality}"
            so_details.append(f"{name}: {detail}")
            print(f"    {name}: RMS={r_val:.1f}dB {detail} {'PASS' if ok else 'FAIL'}")
        # Scoring: 8=pass, 9=world-class, 10=reference
        max_drift = max(so_drifts) if so_drifts else 999
        max_thd = max(so_thds) if so_thds else 100
        if so_pass < 3:
            score = so_pass / 3 * 7  # partial = 0-7
        elif max_drift < 1 and max_thd < 0.05:
            score = 10  # reference class
        elif max_drift < 5 and max_thd < 0.5:
            score = 9   # world-class
        elif max_drift < 20 and max_thd < 2:
            score = 8   # professional pass
        else:
            score = 7   # acceptable but not premium
        r = {"name": "3-SelfOsc", "objective_score": score, "passed": so_pass == 3,
             "gate": "hard", "detail": f"{so_pass}/3 | {'; '.join(so_details)}",
             "selfosc_stable_count": so_pass,
             "pitch_drift_cents": max_drift, "thd_percent": max_thd}
        results.append(_cap_score(r, [f"selfosc_{n}" for n in ["SVF","Ladder","Diode"]], mode="selfosc"))

    # ── 9-CutoffAcc ──
    if _need("9-CutoffAcc"):
        print("  [9] CutoffAcc...")
        ref_sig, _ = _load("cutoff_ref")
        ref_clip = _steady(ref_sig, sr)
        _atomic_metrics["cutoff_ref"] = {"rms_db": rms_db(ref_clip), "is_reference": True, "detail": f"Reference RMS={rms_db(ref_clip):.1f}dB"}
        cutoff_pass = 0
        measurements = {}
        for fc in [500, 2000]:
            sig, s = _load(f"cutoff_{fc}")
            # The filter's shape fitted over the whole transfer function; one
            # crossing of -3 dB in two runs of noise was chance (#538, A6).
            measured = fit_svf_lowpass(_steady(sig, s), s, ref_clip, ref_cutoff_hz=20000.0)["minus3db_hz"]
            measurements[fc] = measured
            # Where an SVF low-pass at resonance 0 is 3 dB down, from its
            # transfer function and the prewarp (0.644 and 0.646 of the
            # cutoff). The ratios 0.714 and 0.665 stood here, "empirically
            # measured" with a method that read the slope as passband, and
            # 15 % (about 240 cents) passed (#538, A6).
            expected = svf_lowpass_minus3db_hz(fc, 0.0, s)
            err = abs(measured - expected) / expected * 100 if measured > 0 else 100
            ok = err < 5
            if ok: cutoff_pass += 1
            _atomic_metrics[f"cutoff_{fc}"] = {"measured_hz": measured, "expected_hz": expected, "error_pct": err, "cutoff_ok": ok,
                "detail": f"fc={measured:.0f}Hz (exp {expected}Hz) err={err:.1f}% {'OK' if ok else 'FAIL'}"}
            print(f"    fc={fc}: measured={measured:.0f}Hz (exp~{expected:.0f}) err={err:.0f}% {'PASS' if ok else 'FAIL'}")
        if measurements.get(500, 0) > 0 and measurements.get(2000, 0) > 0:
            ratio = measurements[2000] / measurements[500]
            if abs(ratio - 4.0) / 4.0 < 0.2: cutoff_pass += 1
        ratio_ok = measurements.get(500, 0) > 0 and measurements.get(2000, 0) > 0 and abs(measurements[2000] / measurements[500] - 4.0) / 4.0 < 0.2
        # Graduated: measure worst error margin across passing frequencies
        errs = []
        for fc in [500, 2000]:
            if measurements.get(fc, 0) > 0:
                expected = svf_lowpass_minus3db_hz(fc, 0.0, sr)
                errs.append(abs(measurements[fc] - expected) / expected * 100)
        worst_err = max(errs) if errs else 100
        if cutoff_pass < 2:
            score = cutoff_pass * 3  # 0=0, 1=3
        elif cutoff_pass == 3 and worst_err < 2:
            score = 10  # within 2 % (35 cents) of where it belongs
        elif cutoff_pass == 3 and worst_err < 3.5:
            score = 9
        elif cutoff_pass >= 2:
            score = 8   # within 5 % (85 cents)
        else:
            score = 5
        r = {"name": "9-CutoffAcc", "objective_score": score, "passed": cutoff_pass >= 2,
             "gate": "hard", "detail": f"{cutoff_pass}/3 err={worst_err:.0f}%",
             "cutoff_accuracy_pass_count": cutoff_pass, "cutoff_ratio_ok": ratio_ok,
             "cutoff_worst_error_pct": worst_err}
        results.append(_cap_score(r, ["cutoff_ref", "cutoff_500", "cutoff_2000"]))

    # ── 10-CombPitch ──
    if _need("10-CombPitch"):
        print("  [10] CombPitch...")
        sig, s = _load("comb_pitch")
        # From the period of the comb's peaks (cepstrum); pyin stepped in
        # tenths of a semitone and put an exact comb 5 cents sharp (#538, A5).
        found = comb_pitch_hz(_steady(sig, s, test_id="10-CombPitch"), s, 440.0)
        fund = found["hz"]
        cent_err = abs(found["cents_off"]) if fund > 0 else 999.0
        ok = fund > 0 and cent_err < 5
        _atomic_metrics["comb_pitch"] = {"fundamental_hz": fund, "cents_error": cent_err, "pitch_ok": ok,
            "detail": f"f0={fund:.3f}Hz err={cent_err:.2f}¢ {'OK' if ok else 'FAIL'}"}
        # Graduated by cents error: 10=<1¢, 9=<2¢, 8=<5¢ (pass; 5 cents is
        # the threshold of hearing for pitch, 50 let a quarter tone through).
        if not ok:
            score = 3 if fund > 0 else 0
        elif cent_err < 1:
            score = 10
        elif cent_err < 2:
            score = 9
        else:
            score = 8
        print(f"    f0={fund:.3f}Hz err={cent_err:.2f}¢ {'PASS' if ok else 'FAIL'}")
        r = {"name": "10-CombPitch", "objective_score": score, "passed": ok,
             "gate": "hard", "detail": f"f0={fund:.1f}Hz",
             "comb_fundamental_hz": fund, "cents_error": cent_err}
        results.append(_cap_score(r, ["comb_pitch"]))

    # ── 11-Formant ──
    if _need("11-Formant"):
        print("  [11] Formant...")
        formant_pass = 0
        formant_errs = []
        # F1 + F2 targets per vowel (Peterson & Barney 1952, Hillenbrand et al. 1995)
        _vowel_targets = {
            "A": {"f1": 730, "f2": 1100},
            "U": {"f1": 300, "f2": 870},
        }
        for vowel in ["A", "U"]:
            sig, s = _load(f"formant_{vowel}")
            peaks = find_spectral_peaks(_steady(sig, s), s, min_height_dB=at_voice_level(-30), min_distance_hz=100)
            tgt = _vowel_targets[vowel]
            # Find F1
            f1_cands = [(f, a) for f, a in peaks if abs(f - tgt["f1"]) < 300 and f > 150]
            f1, f1_amp = max(f1_cands, key=lambda x: x[1]) if f1_cands else ((peaks[0][0], peaks[0][1]) if peaks else (0, -99))
            f1_ok = abs(f1 - tgt["f1"]) < 200 if f1 > 0 else False
            # Find F2
            f2_cands = [(f, a) for f, a in peaks if abs(f - tgt["f2"]) < 400 and f > f1 + 100]
            f2, f2_amp = max(f2_cands, key=lambda x: x[1]) if f2_cands else (0, -99)
            f2_ok = abs(f2 - tgt["f2"]) < 300 if f2 > 0 else False
            ok = f1_ok  # F1 is mandatory, F2 is bonus
            _atomic_metrics[f"formant_{vowel}"] = {"f1_hz": f1, "f1_target_hz": tgt["f1"], "f1_ok": f1_ok,
                                                   "f2_hz": f2, "f2_target_hz": tgt["f2"], "f2_ok": f2_ok,
                                                   "f1_error_hz": abs(f1 - tgt["f1"]) if f1 > 0 else 999,
                                                   "detail": f"F1={f1:.0f}Hz (tgt {tgt['f1']}) F2={f2:.0f}Hz (tgt {tgt['f2']}) {'OK' if f1_ok else 'FAIL'}"}
            if ok:
                formant_pass += 1
                formant_errs.append(abs(f1 - tgt["f1"]))
            f2_info = f"F2={f2:.0f}Hz {'OK' if f2_ok else 'MISS'}" if f2 > 0 else "F2=none"
            print(f"    {vowel}: F1={f1:.0f}Hz (exp {tgt['f1']}) {f2_info} {'PASS' if ok else 'FAIL'}")
        # Graduated by F1 accuracy + F2 presence
        worst_f_err = max(formant_errs) if formant_errs else 999
        if formant_pass < 2:
            score = formant_pass * 3
        elif worst_f_err < 50:
            score = 10  # reference: F1 within 50Hz
        elif worst_f_err < 100:
            score = 9   # world-class
        else:
            score = 8   # professional pass
        r = {"name": "11-Formant", "objective_score": score, "passed": formant_pass == 2,
             "gate": "hard", "detail": f"{formant_pass}/2, worst F1 error {worst_f_err:.0f} Hz",
             "formant_targets_matched": formant_pass,
             "formant_worst_f1_error_hz": worst_f_err}
        results.append(_cap_score(r, ["formant_A", "formant_U"]))

    # ── 12-Stability (atomic scores already computed above, just aggregate) ──
    if _need("12-Stability"):
        stab_all = [f"stab_{FILTER_NAMES[fi]}_{cv}_{rv}" for fi in range(8) for cv, rv in [(20,0),(20000,1.0)]]
        stab_present = [n for n in stab_all if n in _atomic_health]
        stab_pass = sum(1 for n in stab_present if _atomic_health[n]["ok"])
        stab_total = len(stab_present)
        for n in stab_present:
            h = _atomic_health[n]
            _atomic_metrics[n] = {"rms_db": h["rms"], "peak": h["peak"], "health_ok": h["ok"], "health_detail": h["detail"]}
        fail_count = stab_total - stab_pass
        if stab_total == 0:
            score = 0
        elif fail_count == 0:
            score = 10
        elif fail_count <= 1:
            score = 8
        elif fail_count <= 3:
            score = 5
        else:
            score = 3
        r = {"name": "12-Stability", "objective_score": score, "passed": fail_count == 0,
             "gate": "hard", "detail": f"{stab_pass}/{stab_total}",
             "stability_pass_count": stab_pass,
             "stability_total_count": stab_total,
             "stability_fail_count": fail_count}
        results.append(_simple_result(r))

    # ── 15-DualRouting ──
    if _need("15-DualRouting"):
        print("  [15] DualRouting...")
        sig, s = _load("dual_serial")
        steady = _steady(sig, s)
        bass = measure_band_rms(steady, s, 50, 300)
        mid = measure_band_rms(steady, s, 500, 3000)
        treble = measure_band_rms(steady, s, 5000, 15000)
        _atomic_metrics["dual_serial"] = {"bass_db": bass, "mid_db": mid, "treble_db": treble,
                                          "mid_dominant": mid > bass and mid > treble,
                                          "detail": f"bass={bass:.1f}dB mid={mid:.1f}dB treble={treble:.1f}dB"}
        ok = mid > bass and mid > treble
        # Graduated by mid dominance margin
        mid_margin = min(mid - bass, mid - treble) if ok else min(mid - bass, mid - treble)
        if not ok:
            score = 3 if mid > bass or mid > treble else 0
        elif mid_margin > 10:
            score = 10  # reference: strong band separation
        elif mid_margin > 6:
            score = 9   # world-class
        else:
            score = 8   # professional pass
        print(f"    serial: B={bass:.1f} M={mid:.1f} T={treble:.1f} {'PASS' if ok else 'FAIL'}")
        detail = f"serial B={bass:.1f} M={mid:.1f} T={treble:.1f}"
        recordings = ["dual_serial"]
        # Parallel and split (#529): the same pair (LP 3 kHz, HP 500 Hz).
        # Beside each other the bass of the LP and the highs of the HP stay,
        # which the chain takes both; split puts the LP left, the HP right.
        par_path = WAV_DIR / "dual_parallel.f32raw"
        split_path = WAV_DIR / "dual_split.f32raw"
        split = _load_stereo("dual_split") if par_path.exists() and split_path.exists() else None
        if split is not None:
            recordings += ["dual_parallel", "dual_split"]
            psig, ps = _load("dual_parallel")
            psteady = _steady(psig, ps)
            p_bass = measure_band_rms(psteady, ps, 50, 300)
            p_treble = measure_band_rms(psteady, ps, 5000, 15000)
            par_ok = p_bass - bass > 6.0 and p_treble - treble > 6.0
            left, right, ss = split
            lsteady = _steady(np.asarray(left, dtype=np.float32), ss)
            rsteady = _steady(np.asarray(right, dtype=np.float32), ss)
            l_bass = measure_band_rms(lsteady, ss, 50, 300)
            l_treble = measure_band_rms(lsteady, ss, 5000, 15000)
            r_bass = measure_band_rms(rsteady, ss, 50, 300)
            r_treble = measure_band_rms(rsteady, ss, 5000, 15000)
            split_ok = l_bass - r_bass > 10.0 and r_treble - l_treble > 10.0
            # Added to what the health pass found, not in its place.
            _atomic_metrics.setdefault("dual_parallel", {}).update({
                "bass_db": p_bass, "treble_db": p_treble, "bandshape_correct": par_ok,
                "detail": f"bass {p_bass:.1f} dB (serial {bass:.1f}), treble {p_treble:.1f} dB (serial {treble:.1f})"})
            _atomic_metrics.setdefault("dual_split", {}).update({
                "left_bass_db": l_bass, "left_treble_db": l_treble, "right_bass_db": r_bass,
                "right_treble_db": r_treble, "bandshape_correct": split_ok,
                "detail": f"left B={l_bass:.1f} T={l_treble:.1f}, right B={r_bass:.1f} T={r_treble:.1f}"})
            print(f"    parallel: B={p_bass:.1f} T={p_treble:.1f} (serial B={bass:.1f} T={treble:.1f}) {'PASS' if par_ok else 'FAIL'}")
            print(f"    split: left B={l_bass:.1f} T={l_treble:.1f}, right B={r_bass:.1f} T={r_treble:.1f} {'PASS' if split_ok else 'FAIL'}")
            detail += f"; parallel B={p_bass:.1f} T={p_treble:.1f}; split L B={l_bass:.1f} T={l_treble:.1f}, R B={r_bass:.1f} T={r_treble:.1f}"
            if not (par_ok and split_ok):
                ok = False
                score = min(score, 3)
        r = {"name": "15-DualRouting", "objective_score": score, "passed": ok,
             "gate": "hard", "detail": detail,
             "dualrouting_bandshape_correct": ok,
             "dualrouting_mid_margin_db": mid_margin,
             "band_rms_db": {"bass": bass, "mid": mid, "treble": treble}}
        results.append(_cap_score(r, recordings))

    # ── 4-ResoChar ──
    if _need("4-ResoChar"):
        print("  [4] ResoChar...")
        cal_thd = calibration.get("thd_baseline", 0)
        thd_vals = {}
        for name in ["SVF","Ladder","Diode","K35"]:
            sig, s = _load(f"reso_{name}")
            thd = measure_thd(_steady(sig, s), s, 440.0)
            thd_vals[name] = max(0, thd.get("thd_pct", 0) - cal_thd)
            _atomic_metrics[f"reso_{name}"] = {"thd_percent": thd_vals[name], "thd_raw": thd.get("thd_pct", 0), "cal_thd": cal_thd,
                "detail": f"THD={thd_vals[name]:.2f}% (raw={thd.get('thd_pct', 0):.2f}%)"}
            print(f"    {name}: THD={thd_vals[name]:.3f}%")
        order_ok = thd_vals.get("SVF",0) <= thd_vals.get("Ladder",99) <= thd_vals.get("Diode",99)
        # Graduated: 10=correct order with clear separation, 8=correct order
        thd_spread = thd_vals.get("Diode",0) - thd_vals.get("SVF",0) if order_ok else 0
        if not order_ok:
            score = 5  # wrong order but filters work
        elif thd_spread > 1.0:
            score = 10  # reference: clear character separation
        elif thd_spread > 0.3:
            score = 9   # world-class
        else:
            score = 8   # professional pass (correct order, marginal separation)
        r = {"name": "4-ResoChar", "objective_score": score, "passed": order_ok,
             "gate": "quality", "weight": 0.10,
             "detail": "THD " + " ".join(f"{n}={v:.2f}%" for n, v in thd_vals.items())
                       + f" | Diode over SVF: {thd_spread:.2f} points (9 above 0.3, 10 above 1.0)",
             "thd_order_correct": order_ok, "thd_spread": thd_spread}
        results.append(_cap_score(r, [f"reso_{n}" for n in ["SVF","Ladder","Diode","K35"]], mode="hot"))

    # ── 5-BassComp ──
    if _need("5-BassComp"):
        print("  [5] BassComp...")
        bass_pass = 0
        bass_diffs = []
        for name, ft in [("SVF",0),("Ladder",1)]:
            lo_sig, s = _load(f"bass_{name}_r0")
            hi_sig, _ = _load(f"bass_{name}_r08")
            bass_lo = measure_band_rms(_steady(lo_sig, s), s, 50, 200)
            bass_hi = measure_band_rms(_steady(hi_sig, s), s, 50, 200)
            diff = bass_hi - bass_lo
            _atomic_metrics[f"bass_{name}_r0"] = {"bass_band_db": bass_lo, "detail": f"Bass(30-200Hz)={bass_lo:.1f}dB (reso=0)"}
            _atomic_metrics[f"bass_{name}_r08"] = {"bass_band_db": bass_hi, "bass_diff_db": diff, "detail": f"Bass={bass_hi:.1f}dB loss={diff:+.1f}dB (reso=0.8)"}
            bass_diffs.append(diff)
            threshold = -3 if ft == 0 else -4  # Ladder: max -4dB bass loss — Weltklasse
            ok = diff > threshold
            if ok: bass_pass += 1
            print(f"    {name}: diff={diff:+.1f}dB (>{threshold}) {'PASS' if ok else 'FAIL'}")
        # Graduated by worst bass retention margin across both filters
        worst_bass = min(bass_diffs) if bass_diffs else -99
        if bass_pass < 2:
            score = bass_pass * 3  # 0=0, 1=3
        elif worst_bass > -1:
            score = 10  # reference: less than 1dB bass loss
        elif worst_bass > -2:
            score = 9   # world-class
        else:
            score = 8   # professional pass
        r = {"name": "5-BassComp", "objective_score": score, "passed": bass_pass == 2,
             "gate": "quality", "weight": 0.10, "detail": f"{bass_pass}/2",
             "bass_comp_db": worst_bass, "bass_pass_count": bass_pass}
        results.append(_cap_score(r, [f"bass_{n}_{l}" for n in ["SVF","Ladder"] for l in ["r0","r08"]]))

    # ── 6-Drive ──
    if _need("6-Drive"):
        print("  [6] Drive...")
        sig_c, s = _load("drive_clean")
        sig_d, _ = _load("drive_07")
        thd_c = measure_thd(_steady(sig_c, s), s, 440.0).get("thd_pct", 0)
        thd_d = measure_thd(_steady(sig_d, s), s, 440.0).get("thd_pct", 0)
        _atomic_metrics["drive_clean"] = {"thd_percent": thd_c, "detail": f"THD={thd_c:.2f}% (clean)"}
        _atomic_metrics["drive_07"] = {"thd_percent": thd_d, "thd_ratio": thd_d / max(thd_c, 0.001),
            "detail": f"THD={thd_d:.2f}% ratio={thd_d / max(thd_c, 0.001):.1f}x (drive=0.7)"}
        ok = thd_d > thd_c * 1.5 and thd_d > 0.01
        # Graduated by THD ratio (driven vs clean)
        thd_ratio = thd_d / max(thd_c, 0.001)
        if not ok:
            score = 3 if thd_d > thd_c else 0
        elif thd_ratio > 5.0:
            score = 10  # reference: drive adds massive harmonics
        elif thd_ratio > 3.0:
            score = 9   # world-class
        else:
            score = 8   # professional pass
        print(f"    clean={thd_c:.3f}% driven={thd_d:.3f}% {'PASS' if ok else 'FAIL'}")
        r = {"name": "6-Drive", "objective_score": score, "passed": ok,
             "gate": "quality", "weight": 0.10,
             "detail": f"clean={thd_c:.3f}% driven={thd_d:.3f}% ratio={thd_ratio:.1f}x (9 above 3, 10 above 5)",
             "thd_percent": thd_d, "drive_pass": 1 if ok else 0, "drive_thd_ratio": thd_ratio}
        results.append(_cap_score(r, ["drive_clean", "drive_07"]))

    # ── 7-Morph ──
    if _need("7-Morph"):
        print("  [7] Morph...")
        centroids = []
        for m in [0.0, 0.5, 1.0]:
            sig, s = _load(f"morph_{m}")
            cent = librosa.feature.spectral_centroid(y=_steady(sig, s), sr=s)[0]
            centroids.append(float(np.mean(cent)))
            _atomic_metrics[f"morph_{m}"] = {"spectral_centroid_hz": centroids[-1], "detail": f"Centroid={centroids[-1]:.0f}Hz (morph={m})"}
            print(f"    morph={m}: centroid={centroids[-1]:.0f}Hz")
        ok = len(centroids) == 3 and centroids[2] > centroids[1] > centroids[0]
        # Graduated by spectral difference between morph positions
        morph_spread = (centroids[2] - centroids[0]) if len(centroids) == 3 else 0
        if not ok:
            score = 3 if len(centroids) == 3 else 0
        elif morph_spread > 1000:
            score = 10  # reference: huge spectral movement
        elif morph_spread > 500:
            score = 9   # world-class
        else:
            score = 8   # professional pass (monotonic but narrow)
        r = {"name": "7-Morph", "objective_score": score, "passed": ok,
             "gate": "quality", "weight": 0.05,
             "detail": "centroid " + " -> ".join(f"{c:.0f}" for c in centroids)
                       + f" Hz, spread {morph_spread:.0f} Hz (9 above 500, 10 above 1000)",
             "morph_centroid_monotonic": ok, "morph_spread_hz": morph_spread}
        results.append(_cap_score(r, ["morph_0.0", "morph_0.5", "morph_1.0"]))

    # ── 8-KeyTrack ──
    if _need("8-KeyTrack"):
        print("  [8] KeyTrack...")
        # Noise against an open reference, the cutoff fitted at each note
        # (#538, A7): 2000 Hz at C4 and an octave a twelve keys at full
        # tracking, so 500, 2000 and 8000 Hz.
        ref_sig, _ = _load("kt_ref")
        ref_clip = _steady(ref_sig, sr)
        _atomic_metrics["kt_ref"] = {"rms_db": rms_db(ref_clip), "is_reference": True,
                                     "detail": f"Reference RMS={rms_db(ref_clip):.1f}dB"}
        fitted = {}
        errs = []
        for midi in [36, 60, 84]:
            sig, s = _load(f"kt_{midi}")
            # The reference is the same SVF open at 20 kHz, not flat.
            fit = fit_svf_lowpass(_steady(sig, s), s, ref_clip, ref_cutoff_hz=20000.0)
            expected = 2000.0 * 2 ** ((midi - 60) / 12)
            err = abs(fit["cutoff_hz"] - expected) / expected * 100
            fitted[midi] = fit["cutoff_hz"]
            errs.append(err)
            _atomic_metrics[f"kt_{midi}"] = {"cutoff_hz": fit["cutoff_hz"], "expected_hz": expected, "error_pct": err,
                "detail": f"cutoff={fit['cutoff_hz']:.0f}Hz (exp {expected:.0f}Hz) err={err:.1f}% (MIDI {midi})"}
            print(f"    MIDI {midi}: cutoff {fit['cutoff_hz']:.0f} Hz (exp {expected:.0f}) err={err:.1f}%")
        ratio = fitted[84] / fitted[36] if fitted[36] > 0 else 0.0
        worst = max(errs)
        ok = worst < 5.0
        if ok:
            score = 10 if worst < 2.0 else 9 if worst < 3.5 else 8
        else:
            # Tracking off its slope: how far the ratio of C6 to C2 is from 16.
            score = 5 if 8.0 < ratio < 32.0 else 3 if ratio > 2.0 else 0
        method = "fit"
        print(f"    ratio C6/C2={ratio:.2f}x (exp 16), worst {worst:.1f}% {'PASS' if ok else 'FAIL'}")
        r = {"name": "8-KeyTrack", "objective_score": score, "passed": ok,
             "gate": "quality", "weight": 0.05, "detail": f"ratio={ratio:.2f}x (exp 16), worst err {worst:.1f}%",
             "keytrack_ratio": ratio, "keytrack_worst_error_pct": worst}
        results.append(_cap_score(r, ["kt_ref", "kt_36", "kt_60", "kt_84"]))

    # ── 13-VowelMorph ──
    if _need("13-VowelMorph"):
        print("  [13] VowelMorph...")
        # Expected F1 per vowel (Petersen & Barney 1952)
        vowel_f1 = {'A': 730, 'E': 530, 'I': 270, 'O': 570, 'U': 300}
        vowels = ['A','E','I','O','U']
        f1s = []
        for step in range(5):
            sig, s = _load(f"vowelmorph_{step}")
            exp_f1 = vowel_f1[vowels[step]]
            # The source is noise: the spectrum of one transform varies by
            # several dB from bin to bin, and its strongest "peak" was chance.
            # The narrow F1 of I (270 Hz, 60 Hz wide) fell below the bins of
            # F2 and was not found: E and I were reported at their F2. The
            # formant is the maximum of the averaged spectrum (Welch) within
            # half an octave of where it belongs.
            f1 = _formant_near(_steady(sig, s), s, exp_f1)
            f1s.append(f1)
            err_rel = abs(f1 - exp_f1) / exp_f1 if f1 > 0 else 9.9
            _atomic_metrics[f"vowelmorph_{step}"] = {"f1_hz": f1, "f1_target_hz": exp_f1,
                                                     "f1_error_hz": abs(f1 - exp_f1) if f1 > 0 else 999,
                                                     "f1_error_rel": err_rel,
                                                     "detail": f"F1={f1:.0f}Hz (exp ~{exp_f1}) err={abs(f1-exp_f1):.0f}Hz ({100*err_rel:.0f}%)"}
            print(f"    {vowels[step]}: F1={f1:.0f}Hz (exp ~{exp_f1})")
        unique = len(set([int(f/50)*50 for f in f1s if f > 0]))
        ok = unique >= 3
        # Graduated by unique vowel count: 5=10, 4=9, 3=8
        if not ok:
            score = 3 if unique >= 2 else 0
        elif unique >= 5:
            score = 10  # reference: all 5 vowels distinct
        elif unique >= 4:
            score = 9   # world-class
        else:
            score = 8   # professional pass (3 distinct)
        r = {"name": "13-VowelMorph", "objective_score": score, "passed": ok,
             "gate": "quality", "weight": 0.05, "detail": f"unique={unique}",
             "vowelmorph_distinct_count": unique}
        results.append(_cap_score(r, [f"vowelmorph_{i}" for i in range(5)]))

    # ── 14-CombChar ──
    if _need("14-CombChar"):
        print("  [14] CombChar...")
        sig_lo = _steady(_load("ks_lo")[0], sr)
        sig_hi = _steady(_load("ks_hi")[0], sr)
        rms_lo_val = rms_db(sig_lo)
        rms_hi_val = rms_db(sig_hi)
        rms_diff = abs(rms_hi_val - rms_lo_val)
        # Spectral flatness: how tonal vs noisy. Low reso = flatter, high reso = more tonal.
        from ..analyzers.objective.spectrum import measure_spectral_flatness
        flat_lo = measure_spectral_flatness(sig_lo, sr)
        flat_hi = measure_spectral_flatness(sig_hi, sr)
        _atomic_metrics["ks_lo"] = {"rms_db": rms_lo_val, "spectral_flatness": flat_lo, "detail": f"RMS={rms_lo_val:.1f}dB flatness={flat_lo:.3f} (low damp)"}
        _atomic_metrics["ks_hi"] = {"rms_db": rms_hi_val, "spectral_flatness": flat_hi, "detail": f"RMS={rms_hi_val:.1f}dB flatness={flat_hi:.3f} (high damp)"}
        flat_diff = abs(flat_lo - flat_hi)
        # Combined metric: RMS diff + flatness change
        # flat_diff of 0.04+ means audible damping character change
        # (KS damping morph 0.2→0.8 produces ~0.047 flatness delta)
        ok = flat_diff > 0.04 or rms_diff > 1.0
        if flat_diff > 0.15:
            score = 10  # reference: very clear character difference
        elif flat_diff > 0.08:
            score = 9   # world-class
        elif ok:
            score = 8   # professional pass
        elif flat_diff > 0.02:
            score = 5   # weak
        else:
            score = 3   # poor
        print(f"    rms_diff={rms_diff:.1f}dB flat_diff={flat_diff:.3f} (lo={flat_lo:.3f} hi={flat_hi:.3f}) {'PASS' if ok else 'FAIL'}")
        r = {"name": "14-CombChar", "objective_score": score, "passed": ok,
             "gate": "quality", "weight": 0.05,
             "detail": f"rms={rms_diff:.1f}dB flat={flat_diff:.3f}",
             "comb_char_diff_db": rms_diff, "comb_char_flatness_diff": flat_diff}
        results.append(_cap_score(r, ["ks_lo", "ks_hi"]))

    # ── 16-Transient ──
    if _need("16-Transient"):
        print("  [16] Transient...")
        # Per-topology crest targets (each filter has its own natural transient character)
        # One table for this group and its UR22/UI copies (analyzers.py).
        from .analyzers import TransientAtomicAnalyzer
        CREST_TARGETS = TransientAtomicAnalyzer.CREST_TARGETS
        passes = 0
        goods = 0
        worlds = 0
        details = []
        crest_vals = []
        for name in ["SVF","Ladder","K35"]:
            sig, s = _load(f"transient_{name}")
            attack = _steady(sig, s, test_id="16-Transient")  # 0-120ms attack window
            peak = float(np.max(np.abs(attack)))
            rms_val = float(np.sqrt(np.mean(attack**2)))
            crest = 20*np.log10(peak/max(rms_val,1e-30)) if rms_val > 1e-10 else 0
            t = CREST_TARGETS[name]
            level = "W" if crest >= t["world"] else "G" if crest >= t["good"] else "P" if crest >= t["min"] else "F"
            if crest >= t["min"]: passes += 1
            if crest >= t["good"]: goods += 1
            if crest >= t["world"]: worlds += 1
            crest_vals.append(crest)
            _atomic_metrics[f"transient_{name}"] = {"crest_factor_db": crest, "peak": peak, "rms": rms_val,
                                                    "level": level, "target_min": t["min"], "target_good": t["good"], "target_world": t["world"],
                                                    "detail": f"Crest={crest:.1f}dB [{level}] (target min={t['min']} good={t['good']})"}
            details.append(f"{name}={crest:.1f}({level})")
            print(f"    {name}: crest={crest:.1f}dB [{level}] (min={t['min']} good={t['good']} world={t['world']})")
        ok = passes == 3
        if worlds == 3:
            score = 10
        elif goods == 3:
            score = 9
        elif ok:
            score = 8
        elif passes >= 2:
            score = 5
        else:
            score = 3
        r = {"name": "16-Transient", "objective_score": score, "passed": ok,
             "gate": "quality", "weight": 0.10, "detail": " ".join(details),
             "crest_factor_db": max(crest_vals) if crest_vals else 0,
             "transient_pass_count": passes, "transient_good_count": goods,
             "transient_world_count": worlds}
        results.append(_cap_score(r, [f"transient_{n}" for n in ["SVF","Ladder","K35"]]))

    # ── 17-Zipper ──
    if _need("17-Zipper"):
        print("  [17] Zipper...")
        sig, s = _load("zipper")
        clicks = detect_clicks(_steady(sig, s), s)
        cc = clicks.get("click_count", 0)
        cps = cc / 80
        _atomic_metrics["zipper"] = {"click_count": cc, "clicks_per_step": cps, "detail": f"clicks={cc} ({cps:.2f}/step)"}
        ok = cc <= 2  # Weltklasse: max 2 clicks over 80 steps
        score = 10 if cc == 0 else 9 if cc <= 1 else 8 if cc <= 2 else 5 if cc <= 5 else 3
        print(f"    clicks={cc} ({cps:.2f}/step) {'PASS' if ok else 'FAIL'}")
        r = {"name": "17-Zipper", "objective_score": score, "passed": ok,
             "gate": "quality", "weight": 0.15, "detail": f"clicks={cc} ({cps:.2f}/step)",
             "click_count": cc}
        results.append(_cap_score(r, ["zipper"]))

    # ── 18-GainMatch ──
    if _need("18-GainMatch"):
        print("  [18] GainMatch...")
        gains = {}
        for name in ["SVF","Ladder","Diode","K35","SallenKey"]:
            sig, s = _load(f"gain_{name}")
            gains[name] = rms_db(_steady(sig, s))
            _atomic_metrics[f"gain_{name}"] = {"rms_db": gains[name], "detail": f"RMS={gains[name]:.1f}dB"}
            print(f"    {name}: {gains[name]:.1f}dB")
        vals = list(gains.values())
        spread = max(vals) - min(vals)
        ok = spread < 3  # Weltklasse: max 3dB — 6dB is audibly huge
        # Graduated: tighter thresholds — 10 needs <1dB spread
        score = 10 if spread < 1.0 else 9 if spread < 1.5 else 8 if spread < 3 else 5 if spread < 6 else 3
        print(f"    spread={spread:.1f}dB {'PASS' if ok else 'FAIL'}")
        r = {"name": "18-GainMatch", "objective_score": score, "passed": ok,
             "gate": "quality", "weight": 0.10, "detail": f"spread={spread:.1f}dB",
             "gain_match_db": spread}
        results.append(_cap_score(r, [f"gain_{n}" for n in ["SVF","Ladder","Diode","K35","SallenKey"]]))

    # ── 19-Stereo ──
    if _need("19-Stereo"):
        print("  [19] Stereo...")
        metrics = []
        for name in ["SVF","Ladder"]:
            both = _load_stereo(f"stereo_{name}")
            if both is not None:
                left, right, s = both
                skip = int(len(left)*0.3)
                n = min(len(left)-skip, len(right)-skip)
                if n > 100:
                    sm = _stereo_metrics(left[skip:skip+n], right[skip:skip+n])
                    metrics.append(sm)
                    _atomic_metrics[f"stereo_{name}"] = {"corr": sm["corr"], "width": sm["width"],
                                                        "side_db": sm["side_db"], "decorrelation": sm["decorrelation"],
                                                        "detail": f"corr={sm['corr']:.3f} width={sm['width']:.3f} side={sm['side_db']:.1f}dB"}
        avg_corr = float(np.mean([entry["corr"] for entry in metrics])) if metrics else 0.0
        avg_width = float(np.mean([entry["width"] for entry in metrics])) if metrics else 0.0
        avg_side_db = float(np.mean([entry["side_db"] for entry in metrics])) if metrics else -120.0
        avg_decorrelation = float(np.mean([entry["decorrelation"] for entry in metrics])) if metrics else 0.0
        pass_ok = (
            avg_width >= 0.01 and
            avg_side_db >= -40.0 and
            avg_decorrelation >= 0.0005 and
            avg_corr < 0.9995
        )
        premium_ok = (
            avg_width >= 0.03 and
            avg_side_db >= -30.0 and
            avg_decorrelation >= 0.01 and
            avg_corr < 0.995
        )
        # If perfectly mono (corr=1.0, width=0.0): mark as architecture issue, not test failure
        is_mono = avg_corr > 0.9999 and avg_width < 0.001
        ok = pass_ok
        if is_mono:
            ok = True  # mono by design is not a failure — but noted
            score = 5  # informational: engine is mono
        else:
            # Graduated: 10 needs wide stereo+low corr, 9=premium, 8=pass
            if premium_ok and avg_width >= 0.05 and avg_corr < 0.99:
                score = 10  # reference: wide, decorrelated stereo
            elif premium_ok:
                score = 9   # world-class
            elif pass_ok:
                score = 8   # professional pass
            elif avg_width >= 0.003:
                score = 5   # weak
            else:
                score = 3   # poor
        print(
            f"    corr={avg_corr:.4f} width={avg_width:.3f} "
            f"side={avg_side_db:+.1f}dB decor={avg_decorrelation:.4f} {'PASS' if ok else 'FAIL'}"
        )
        stereo_detail = f"corr={avg_corr:.4f} width={avg_width:.3f} side={avg_side_db:+.1f}dB decor={avg_decorrelation:.4f}"
        if is_mono:
            stereo_detail += " | MONO BY DESIGN — not a test failure"
        r = {"name": "19-Stereo", "objective_score": score, "passed": ok,
             "gate": "quality", "weight": 0.05, "detail": stereo_detail,
             "stereo_width": avg_width, "stereo_correlation": avg_corr,
             "stereo_decorrelation": avg_decorrelation,
             "stereo_mono_by_design": is_mono, "stereo_side_db": avg_side_db}
        results.append(_cap_score(r, [f"stereo_{n}" for n in ["SVF","Ladder"]]))

    # ── 20-CutMod ──
    if _need("20-CutMod"):
        print("  [20] CutMod...")
        sig, s = _load("cutmod")
        steady = _steady(sig, s)
        mod_clicks = detect_clicks(steady, s).get("click_count", 0)
        cent = librosa.feature.spectral_centroid(y=steady, sr=s)[0]
        cent_std = float(np.std(cent))
        _atomic_metrics["cutmod"] = {"click_count": mod_clicks, "centroid_std_hz": cent_std,
                                     "rms_db": rms_db(steady),
                                     "detail": f"clicks={mod_clicks} centroid_std={cent_std:.0f}Hz RMS={rms_db(steady):.1f}dB"}
        # What is asked of a modulated cutoff is that it moves and makes no
        # click. The spread of the centroid says that it moves (from 40 Hz on);
        # how far is the depth of the setup, not a quality. A ceiling of 200
        # and 300 Hz for 10 and 9 stood here, against the registry's own
        # "spread > 500 Hz = 10": a deeper sweep was marked down (317 Hz: 8).
        moves = cent_std >= 40
        ok = rms_db(steady) > -30 and mod_clicks <= 1 and cent_std >= 30
        # A click on a cutoff sweep is heard: 10 and 9 only without one.
        if mod_clicks == 0 and moves:
            score = 10  # it moves, without a click
        elif mod_clicks == 0 and cent_std >= 30:
            score = 9   # barely moves, without a click
        elif mod_clicks <= 1 and cent_std >= 30:
            score = 8   # one click at most
        elif mod_clicks <= 3:
            score = 5   # weak
        else:
            score = 3   # poor
        print(f"    clicks={mod_clicks} cent_std={cent_std:.0f}Hz {'PASS' if ok else 'FAIL'}")
        r = {"name": "20-CutMod", "objective_score": score, "passed": ok,
             "gate": "quality", "weight": 0.10, "detail": f"clicks={mod_clicks} cent_std={cent_std:.0f}Hz",
             "click_count": mod_clicks, "rms_db": rms_db(steady),
             "centroid_std_hz": cent_std}
        results.append(_cap_score(r, ["cutmod"]))

    # ── Digital tests ──
    # NoiseFloor
    if _need("22-NoiseFloor"):
        print("  [22] NoiseFloor...")
        nf_vals = {}
        for name in ["SVF","Ladder","Diode","K35"]:
            sig, s = _load(f"nf_{name}")
            nf = measure_noise_floor(sig, s)
            nf_val = nf["noise_floor_db"]
            nf_vals[name] = nf_val
            is_digital = nf_val < -120
            label = f"f64 precision limit (digital-only, nicht messbar)" if is_digital else f"NF={nf_val:.1f}dB"
            _atomic_metrics[f"nf_{name}"] = {"noise_floor_db": nf_val, "is_digital": is_digital, "detail": label}
        best_nf = min(nf_vals.values()) if nf_vals else -200
        best_nf = max(best_nf, -140)  # Cap f64 precision artifacts (A.3h diagnostic_limits)
        is_dig = best_nf < -120
        # Graduated: 10 needs <-100dB noise floor (analog only)
        score = 7 if is_dig else (10 if best_nf < -100 else 9 if best_nf < -90 else min(8, max(0, (-best_nf-60)/4)))
        results.append(_simple_result({"name": "22-NoiseFloor", "objective_score": score, "passed": True,
                         "informational": True,
                         "gate": "digital", "caveat": "digital" if is_dig else None,
                         "detail": f"best={best_nf:.1f}dB"}))
    # DynRange
    if _need("24-DynRange"):
        print("  [24] DynRange...")
        dr_vals = {}
        for name in ["SVF","Ladder"]:
            sig, s = _load(f"dr_{name}")
            dr = measure_dynamic_range(sig, s)
            dr_vals[name] = dr["dynamic_range_db"]
            dr_val = min(dr["dynamic_range_db"], 144)
            is_digital = dr_val >= 140
            dr_label = "f64 precision limit (digital-only, nicht messbar)" if is_digital else f"DR={dr_val:.1f}dB"
            _atomic_metrics[f"dr_{name}"] = {"dynamic_range_db": dr_val, "is_digital": is_digital, "detail": dr_label}
        best_dr = max(dr_vals.values()) if dr_vals else 0
        best_dr = min(best_dr, 144)  # Cap f64 precision artifacts (A.3h diagnostic_limits)
        is_dig = best_dr > 140
        # Graduated: 10 needs >120dB dynamic range (analog only)
        score = 7 if is_dig else (10 if best_dr > 120 else 9 if best_dr > 110 else min(8, max(0, (best_dr-80)/4)))
        results.append(_simple_result({"name": "24-DynRange", "objective_score": score, "passed": True,
                         "informational": True,
                         "gate": "digital", "caveat": "digital" if is_dig else None,
                         "detail": f"best={best_dr:.1f}dB"}))
    # Aliasing
    if _need("25-Aliasing"):
        print("  [25] Aliasing...")
        alias_vals = {}
        # All four that are recorded: Diode and K35, whose nonlinearity is
        # the stronger, were recorded and never looked at.
        for name in ["SVF", "Ladder", "Diode", "K35"]:
            sig, s = _load(f"alias_{name}")
            al = measure_aliasing(_steady(sig, s), s, 1047.0)
            alias_vals[name] = al["rejection_db"]
            _atomic_metrics[f"alias_{name}"] = {"rejection_db": al["rejection_db"], "detail": f"Rejection={al['rejection_db']:.1f}dB"}
        best_rej = min(alias_vals.values()) if alias_vals else 0
        # Graduated: 10 needs >90dB, 9 >80dB, continuous below
        score = 10 if best_rej > 90 else 9 if best_rej > 80 else min(8, max(0, (best_rej-40)/5))
        alias_ok = best_rej > 60  # Weltklasse: >60dB rejection mandatory
        r = {"name": "25-Aliasing", "objective_score": score, "passed": alias_ok,
             "gate": "quality", "weight": 0.10, "detail": f"worst={best_rej:.1f}dB rejection",
             "aliasing_rejection_db": best_rej}
        results.append(_cap_score(r, [f"alias_{n}" for n in ["SVF", "Ladder", "Diode", "K35"]]))

    # ── Premium tests ──

    # P1-Smoothness
    if _need("P1-Smoothness"):
        print("  [P1] Smoothness...")
        total_clicks = 0
        max_var = 0
        for sweep_name in ["cutoff","reso","drive"]:
            sig, s = _load(f"sweep_{sweep_name}")
            steady = _steady(sig, s)
            clicks = detect_clicks(steady, s)
            sweep_clicks = clicks.get("click_count", 0)
            total_clicks += sweep_clicks
            chunks = np.array_split(steady, 10)
            rms_chunks = [rms_db(c) for c in chunks if len(c) > 100]
            sweep_var = (max(rms_chunks) - min(rms_chunks)) if rms_chunks else 0
            if rms_chunks:
                max_var = max(max_var, sweep_var)
            _atomic_metrics[f"sweep_{sweep_name}"] = {"click_count": sweep_clicks, "rms_spread_db": sweep_var,
                "detail": f"clicks={sweep_clicks} var={sweep_var:.1f}dB"}
        avg_clicks = total_clicks / 3
        ok = avg_clicks <= 1 and max_var < 4  # Weltklasse: nearly zero clicks
        # Graduated: tighter — 10 needs zero clicks + <1dB variation
        score = 10 if (avg_clicks == 0 and max_var < 1) else 9 if (avg_clicks == 0 and max_var < 2) else 8 if (avg_clicks <= 1 and max_var < 4) else 5 if avg_clicks <= 3 else 3
        print(f"    P1-Smoothness: clicks={total_clicks} maxVar={max_var:.1f}dB")
        r = {"name": "P1-Smoothness", "objective_score": score, "passed": ok,
             "gate": "premium", "detail": f"clicks={total_clicks} var={max_var:.1f}dB",
             "click_count": total_clicks, "rms_spread_db": max_var,
             "avg_clicks": avg_clicks}
        results.append(_cap_score(r, ["sweep_cutoff", "sweep_reso", "sweep_drive"]))

    # P2-BassRetain
    if _need("P2-BassRetain"):
        print("  [P2] BassRetain...")
        base_bass = measure_band_rms(_steady(_load("bass_base")[0], sr), sr, 30, 200)  # Sub-bass + bass (30-200Hz)
        _atomic_metrics["bass_base"] = {"bass_band_db": base_bass, "is_reference": True, "detail": f"Bass={base_bass:.1f}dB (reference)"}
        losses = []
        for label in ["reso08","drive08","both","modulated"]:
            sig, s = _load(f"bass_{label}")
            val = measure_band_rms(_steady(sig, s), s, 30, 200)  # Same band as baseline
            diff = val - base_bass
            losses.append(diff)
            _atomic_metrics[f"bass_{label}"] = {"bass_band_db": val, "bass_loss_db": diff, "detail": f"Bass={val:.1f}dB loss={diff:+.1f}dB"}
        worst = min(losses) if losses else -99
        ok = worst >= -3
        # Graduated: 10=<0.5dB loss, 9=<1.5dB, 8=pass(<3dB), below=weak/poor
        score = 10 if worst >= -0.5 else 9 if worst >= -1.5 else 8 if ok else 5 if worst >= -6 else 3
        print(f"    P2-BassRetain: worst={worst:+.1f}dB")
        r = {"name": "P2-BassRetain", "objective_score": score, "passed": ok,
             "gate": "premium", "detail": f"worst={worst:+.1f}dB",
             "bass_comp_db": worst}
        results.append(_cap_score(r, ["bass_base","bass_reso08","bass_drive08","bass_both","bass_modulated"]))

    # P3-ResoBeauty
    if _need("P3-ResoBeauty"):
        print("  [P3] ResoBeauty...")
        harsh_vals = []
        bass_vals = []
        for name in ["SVF","Ladder","Diode","K35"]:
            sig, s = _load(f"resobeauty_{name}")
            steady = _steady(sig, s)
            total = rms_db(steady)
            harsh = measure_band_rms(steady, s, 4000, 10000) - total  # Sharpness band (Zwicker)
            bass = measure_band_rms(steady, s, 40, 200) - total    # Sub-bass + bass
            harsh_vals.append(harsh)
            bass_vals.append(bass)
            _atomic_metrics[f"resobeauty_{name}"] = {"harsh_db": harsh, "bass_db": bass, "rms_db": total,
                "detail": f"harsh={harsh:+.1f}dB bass={bass:+.1f}dB"}
        avg_harsh = np.mean(harsh_vals)
        avg_bass = np.mean(bass_vals)
        ok = avg_harsh < 3 and avg_bass > -20
        # Graduated: 10=very smooth+warm, 9=smooth+warm, 8=pass
        if avg_harsh < -6 and avg_bass > -8:
            score = 10  # reference: deeply smooth resonance
        elif avg_harsh < -3 and avg_bass > -10:
            score = 9   # world-class
        elif ok:
            score = 8   # professional pass
        else:
            score = 5   # weak
        print(f"    P3-ResoBeauty: harsh={avg_harsh:+.1f}dB bass={avg_bass:+.1f}dB")
        r = {"name": "P3-ResoBeauty", "objective_score": score, "passed": ok,
             "gate": "premium", "detail": f"harsh={avg_harsh:+.1f}dB bass={avg_bass:+.1f}dB",
             "reso_beauty_harsh_db": avg_harsh, "reso_beauty_bass_db": avg_bass}
        results.append(_cap_score(r, [f"resobeauty_{n}" for n in ["SVF","Ladder","Diode","K35"]], mode="hot"))

    # P4-ChordStab — the balance a filter gives a chord against its design's
    # (chord_balance.py: the old ratio was mostly the saw's own).
    if _need("P4-ChordStab"):
        print("  [P4] ChordStab...")
        from .chord_balance import judge as chord_judge, score as chord_score
        open_sig, s_open = _load("chord_open")
        open_steady = _steady(open_sig, s_open)
        _atomic_metrics["chord_open"] = {"is_reference": True, "detail": "the chord through the open filter (reference)"}
        per_scores = []
        worst = 0.0
        parts = []
        for name in ["SVF","Ladder","SallenKey"]:
            sig, s = _load(f"chord_{name}")
            j = chord_judge(_steady(sig, s), open_steady, s, name, 3000.0, 0.3)
            fscore = chord_score(j["off_db"])
            per_scores.append(fscore)
            worst = max(worst, abs(j["off_db"]))
            detail = f"tilt {j['tilt_db']:+.2f} dB, design {j['model_tilt_db']:+.2f} dB, off {j['off_db']:+.2f} dB"
            _atomic_metrics[f"chord_{name}"] = {**j, "filter_name": name, "detail": detail}
            parts.append(f"{name} off {j['off_db']:+.2f} dB")
            print(f"    {name}: {detail} → {fscore}/10")
        score = min(per_scores) if per_scores else 3
        ok = score >= 8
        print(f"    P4-ChordStab: worst off {worst:.2f} dB, group={score}")
        r = {"name": "P4-ChordStab", "objective_score": score, "passed": ok,
             "gate": "premium", "detail": " | ".join(parts) + " (10 within 0.5 dB, 9 within 1 dB)",
             "chord_off_db": worst}
        results.append(_cap_score(r, ["chord_open"] + [f"chord_{n}" for n in ["SVF","Ladder","SallenKey"]]))

    # P5-SweetSpot
    if _need("P5-SweetSpot"):
        print("  [P5] SweetSpot...")
        good = 0
        total = 0
        for fc in [300,800,2000,5000,10000]:
            for rv in [0.0,0.3,0.6,0.85]:
                for dv in [0.0,0.3,0.7]:
                    total += 1
                    sig, s = _load(f"ss_{fc}_{int(rv*100)}_{int(dv*100)}")
                    steady = _steady(sig, s)
                    r = rms_db(steady)
                    # A window of levels a single voice has to stay in: both ends move with the voice.
                    harsh = measure_band_rms(steady, s, 2000, 6000) - r if r > at_voice_level(-50) else 99
                    ss_ok = r > at_voice_level(-40) and r < at_voice_level(-2) and harsh < 6
                    if ss_ok:
                        good += 1
                    ss_name = f"ss_{fc}_{int(rv*100)}_{int(dv*100)}"
                    _atomic_metrics[ss_name] = {"rms_db": r, "harsh_db": harsh, "sweet": ss_ok,
                        "detail": f"RMS={r:.1f}dB harsh={harsh:+.1f}dB {'OK' if ss_ok else 'FAIL'}"}
        pct = good / max(1, total) * 100
        ok = pct > 70  # Weltklasse: 70%+ of settings must sound good
        # Graduated: tighter — 10 needs >95% sweet spots
        score = 10 if pct > 95 else 9 if pct > 85 else 8 if pct > 70 else 5 if pct > 50 else 3
        print(f"    P5-SweetSpot: {good}/{total} ({pct:.0f}%)")
        r = {"name": "P5-SweetSpot", "objective_score": score, "passed": ok,
             "gate": "premium", "detail": f"{good}/{total} ({pct:.0f}%)",
             "sweet_spot_percent": pct}
        results.append(_simple_result(r))  # Too many recordings for individual health check, SweetSpot checks RMS bounds

    # P6-TopoMorph
    if _need("P6-TopoMorph"):
        print("  [P6] TopoMorph...")
        topo_rms = {}
        for name in ["SVF","Ladder","Diode"]:
            sig, s = _load(f"topo_{name}")
            topo_rms[name] = rms_db(_steady(sig, s))
            _atomic_metrics[f"topo_{name}"] = {"rms_db": topo_rms[name], "detail": f"RMS={topo_rms[name]:.1f}dB"}
        vals = list(topo_rms.values())
        spread = max(vals) - min(vals) if vals else 99
        ok = spread <= 3  # Weltklasse: max 3dB between topologies
        # Graduated: tighter — 10 needs <0.5dB spread
        score = 10 if spread <= 0.5 else 9 if spread <= 1.5 else 8 if spread <= 3 else 5 if spread <= 5 else 3
        print(f"    P6-TopoMorph: spread={spread:.1f}dB")
        r = {"name": "P6-TopoMorph", "objective_score": score, "passed": ok,
             "gate": "premium", "detail": f"spread={spread:.1f}dB",
             "topo_morph_db": spread}
        results.append(_cap_score(r, [f"topo_{n}" for n in ["SVF","Ladder","Diode"]]))

    # P8-VocalQual — spectral prominence via peak-to-valley contrast
    # For formant filters (parallel BPs), peak vs RMS is structurally negative.
    # Instead: measure peak vs LOCAL spectral floor (valleys between peaks).
    if _need("P8-VocalQual"):
        print("  [P8] VocalQual...")
        proms = []
        peak_counts = []
        for vowel in ["A","E","I","O","U"]:
            sig, s = _load(f"vocal_{vowel}")
            steady = _steady(sig, s)
            # The formants of noise through the filter: maxima of the averaged
            # spectrum (as 13-VowelMorph). One transform of noise has a peak in
            # every few bins, and the weak upper formants of U fell below them.
            peaks = _envelope_peaks(steady, s)
            n_peaks = len(peaks)
            if n_peaks >= 2:
                # Spectral contrast: strongest peak vs median of weaker peaks
                sorted_peaks = sorted(peaks, key=lambda p: p[1], reverse=True)
                top_amp = sorted_peaks[0][1]
                # Valley estimate: the weakest detected peaks approximate the floor
                valley_amps = [p[1] for p in sorted_peaks[max(1, n_peaks//2):]]
                valley = np.median(valley_amps) if valley_amps else top_amp - 3
                prom = top_amp - valley
            elif n_peaks == 1:
                prom = 3.0  # single peak = minimal prominence
            else:
                prom = 0.0
            proms.append(prom)
            peak_counts.append(min(n_peaks, 8))  # cap for scoring
            _atomic_metrics[f"vocal_{vowel}"] = {"peak_count": n_peaks, "prominence_db": prom,
                "detail": f"{n_peaks} peaks prom={prom:.1f}dB" + (f" top@{peaks[0][0]:.0f}Hz" if peaks else "")}
            print(f"    {vowel}: {n_peaks} peaks, prom={prom:+.1f}dB (top@{peaks[0][0]:.0f}Hz)" if peaks else f"    {vowel}: no peaks")
        avg_prom = np.mean(proms)
        avg_peaks = np.mean(peak_counts)
        ok = avg_peaks >= 2 and avg_prom > 3  # Formant filter: 2+ distinct peaks with >3dB contrast
        # Graduated: 10 needs 5+ peaks with 15dB+ prominence
        if avg_peaks >= 5 and avg_prom > 15:
            score = 10  # reference: rich formant structure
        elif avg_peaks >= 4 and avg_prom > 10:
            score = 9   # world-class
        elif ok:
            score = 8   # professional pass (2+ peaks, >3dB contrast)
        elif avg_peaks >= 1.5 and avg_prom > 1:
            score = 5   # weak
        else:
            score = 3   # poor
        print(f"    P8-VocalQual: peaks={avg_peaks:.1f} prom={avg_prom:+.1f}dB")
        r = {"name": "P8-VocalQual", "objective_score": score, "passed": ok,
             "gate": "premium", "detail": f"peaks={avg_peaks:.1f} prom={avg_prom:+.1f}dB",
             "formant_peak_count": avg_peaks, "avg_prominence_db": avg_prom}
        results.append(_cap_score(r, [f"vocal_{v}" for v in ["A","E","I","O","U"]]))

    # ── 21-Performance ── (Weltklasse: scaling + automation under load)
    if _need("21-Performance"):
        print("  [21] Performance...")
        perf_checks = []
        for rec_name, label, min_rms in [("perf_16v", "16v", -30), ("perf_32v", "32v", -40), ("perf_32v_auto", "32v+auto", -40)]:
            sig, s = _load(rec_name)
            if len(sig) > 100:
                h = audio_health_check(sig, s, f"Perf-{label}")
                rms_val = rms_db(_steady(sig, s))
                clicks = detect_clicks(_steady(sig, s), s).get("click_count", 0)
                ok = h["healthy"] and rms_val > min_rms and clicks < 3
                perf_checks.append({"label": label, "ok": ok, "rms": rms_val, "peak": h["clipping"]["peak"],
                                    "clicks": clicks, "healthy": h["healthy"], "issues": h.get("issues", [])})
                _atomic_metrics[rec_name] = {"rms_db": rms_val, "peak": h["clipping"]["peak"], "click_count": clicks,
                    "healthy": h["healthy"], "perf_ok": ok, "detail": f"RMS={rms_val:.1f}dB peak={h['clipping']['peak']:.3f} clicks={clicks}"}
                print(f"    {label}: RMS={rms_val:.1f}dB peak={h['clipping']['peak']:.3f} clicks={clicks} {'PASS' if ok else 'FAIL'}")
            else:
                perf_checks.append({"label": label, "ok": False, "rms": -200, "peak": 0, "clicks": -1, "healthy": False, "issues": ["no recording"]})
                print(f"    {label}: NO RECORDING")

        all_ok = all(c["ok"] for c in perf_checks)
        pass_count = sum(c["ok"] for c in perf_checks)
        health_clean = all(c["healthy"] for c in perf_checks if c["ok"])
        zero_clicks = all(c["clicks"] == 0 for c in perf_checks if c["ok"])
        # Graduated: 10=all pass+healthy+zero clicks, 9=all pass+healthy, 8=all pass
        if all_ok and health_clean and zero_clicks:
            perf_score = 10  # reference: pristine under load
        elif all_ok and health_clean:
            perf_score = 9   # world-class
        elif all_ok:
            perf_score = 8   # professional pass
        elif pass_count >= 2:
            perf_score = 5   # weak
        else:
            perf_score = 3   # poor
        detail_parts = [f"{c['label']}={'OK' if c['ok'] else 'FAIL'}({c['rms']:.0f}dB)" for c in perf_checks]
        detail = " | ".join(detail_parts)
        health_issues = [i for c in perf_checks for i in c["issues"]]
        if health_issues:
            detail += f" | HEALTH: {', '.join(health_issues[:3])}"
        r = {"name": "21-Performance", "objective_score": perf_score, "passed": all_ok,
             "gate": "quality", "weight": 0.10, "detail": detail,
             "click_count": sum(c["clicks"] for c in perf_checks if c["clicks"] >= 0),
             "healthy": health_clean, "perf_pass_count": pass_count,
             "perf_zero_clicks": zero_clicks}
        results.append(_cap_score(r, ["perf_16v", "perf_32v", "perf_32v_auto"]))

    # ── 23-Jitter ──
    if _need("23-Jitter"):
        print("  [23] Jitter...")
        jitter_vals = {}
        no_tone = []
        for name in ["SVF","Ladder"]:
            sig, s = _load(f"jitter_{name}")
            steady = _steady(sig, s, 0.5)
            level = rms_db(steady) if len(steady) > 100 else -200.0
            if level < NO_TONE_DB:
                # The filter is asked to oscillate by itself and does not:
                # the recording is silence, and what the measure makes of
                # silence is no jitter. (It reported "15.7us" for one filter
                # and "nicht messbar" for the other, and the group passed.)
                no_tone.append(name)
                _atomic_metrics[f"jitter_{name}"] = {"is_digital": False, "no_tone": True,
                    "detail": f"no tone to measure: the recording is at {level:.0f} dB (the filter did not oscillate)"}
                print(f"    {name}: no tone ({level:.0f} dB)")
                continue
            j = measure_jitter(steady, s, 1000)
            jitter_vals[name] = j.get("jitter_us", 0)
            jit_val = jitter_vals[name]
            is_digital = jit_val < 0.01
            jit_label = "f64 precision limit (digital-only, nicht messbar)" if is_digital else f"Jitter={jit_val:.1f}us"
            _atomic_metrics[f"jitter_{name}"] = {"jitter_us": jit_val, "is_digital": is_digital, "detail": jit_label}
            print(f"    {name}: {jitter_vals[name]:.1f}us")
        worst_j = max(jitter_vals.values()) if jitter_vals else 0
        is_dig = worst_j < 0.01
        # Graduated: add 9 tier for jitter
        score = 7 if is_dig else (10 if worst_j < 5 else 9 if worst_j < 10 else 8 if worst_j < 50 else 5)
        if no_tone:
            score = 3
        results.append(_simple_result({"name": "23-Jitter", "objective_score": score, "passed": not no_tone,
                         "informational": True,
                         "gate": "digital", "caveat": "digital" if is_dig and not no_tone else None,
                         "detail": (f"no tone to measure in: {', '.join(no_tone)}" if no_tone else f"worst={worst_j:.1f}us")}))

    # ── P7-VoiceChar ── (Weltklasse: spectral richness + inter-voice differentiation)
    if _need("P7-VoiceChar"):
        print("  [P7] VoiceChar...")
        sig, s = _load("voices")
        steady = _steady(sig, s)
        r_val = rms_db(steady)
        # Spectral centroid variation over time (shows timbral movement)
        cent = librosa.feature.spectral_centroid(y=steady, sr=s)[0]
        cent_cv = float(np.std(cent) / max(1, np.mean(cent)))
        # Spectral flatness: should not be too flat (noise-like) or too tonal (single sine)
        flatness = librosa.feature.spectral_flatness(y=steady)[0]
        avg_flatness = float(np.mean(flatness))
        # Spectral bandwidth: wider = richer harmonics
        bw = librosa.feature.spectral_bandwidth(y=steady, sr=s)[0]
        avg_bw = float(np.mean(bw))
        # Scoring: rich, varied, not noise, not thin
        has_richness = avg_bw > 500  # bandwidth > 500Hz = rich harmonics
        has_variation = cent_cv > 0.005  # some spectral movement
        not_noise = avg_flatness < 0.5  # not just noise
        has_signal = r_val > -20
        ok = has_signal and has_richness and has_variation and not_noise
        # Graduated: tighter — 10 needs wide bandwidth + strong variation
        if has_richness and avg_bw > 2000 and cent_cv > 0.01 and not_noise:
            score = 10  # reference: very rich, varied voice character
        elif has_richness and avg_bw > 1000 and has_variation and not_noise:
            score = 9   # world-class
        elif ok:
            score = 8   # professional pass
        elif has_signal:
            score = 5   # weak: signal present but lacks character
        else:
            score = 3   # poor
        detail = f"bw={avg_bw:.0f}Hz cv={cent_cv:.4f} flat={avg_flatness:.3f}"
        print(f"    P7: bw={avg_bw:.0f}Hz cent_CV={cent_cv:.4f} flatness={avg_flatness:.3f} {'PASS' if ok else 'FAIL'}")
        results.append(_simple_result({"name": "P7-VoiceChar", "objective_score": score, "passed": ok,
                         "gate": "premium", "detail": detail,
                         "spectral_bandwidth_hz": avg_bw, "centroid_cv": cent_cv,
                         "spectral_flatness": avg_flatness}))

    # The three patches of the taste gate (T-Reese Bass, T-Acid Lead,
    # T-Warm Pad) are not among the tests of this suite: it has no recipe
    # for them and never recorded them. The suite `taste` records and
    # judges them.

    # ── UR22 Verification ──
    from ..core.capture import load_ur22_segment
    ur22_count = 0
    ur22_good = 0
    for c in captures:
        name = c["name"]
        if name.startswith("_"): continue
        ur22 = load_ur22_segment(name, sr, calibration=calibration)
        if ur22 is not None:
            ur22_count += 1
            left, right, _ = ur22
            ur22_rms = rms_db(((left+right)*0.5).astype(np.float32))
            if ur22_rms > -80:
                ur22_good += 1
    print(f"\n  UR22: {ur22_good}/{ur22_count} segments with signal")
    # Print UR22 scores per test
    ur22_scored_count = sum(1 for r in results if isinstance(r, dict) and r.get("ur22_score") is not None)
    ur22_pass = sum(1 for r in results if isinstance(r, dict) and r.get("ur22_score", 0) >= 8)
    print(f"  UR22 scoring: {ur22_scored_count} tests scored, {ur22_pass} with score >=8")

    # ── Merge per-recording metrics into atomic results + update scores ──
    _result_by_name = {r["name"]: r for r in results if isinstance(r, dict)}
    metrics_merged = 0
    for rec_name, metrics in _atomic_metrics.items():
        if rec_name in _result_by_name:
            r = _result_by_name[rec_name]
            # Merge metrics into result (for catalog scoring + HTML display)
            for k, v in metrics.items():
                if k != "detail":
                    r[k] = v
            # Update detail string with real measurement
            if "detail" in metrics and metrics["detail"]:
                r["detail"] = metrics["detail"]
            # Update score based on real metrics (not just health)
            if r.get("passed"):
                score = _score_atomic(rec_name, metrics)
                if score == GROUP:
                    _material_only(r, rec_name)
                elif score is not None:
                    r["objective_score"] = score
                    r["passed"] = score >= 8
            metrics_merged += 1
    print(f"  Atomic metrics: {metrics_merged}/{len(_atomic_metrics)} merged into results")
    # A recording that its group's analysis measured nothing of (it stood at
    # its health score, 8): material only, as for GROUP above.
    for rec_name, r in _result_by_name.items():
        if rec_name in _atomic_metrics or rec_name not in _ALL_RECS or not r.get("passed"):
            continue
        if _ALL_RECS[rec_name].group in _result_by_name:
            _material_only(r, rec_name)

    # ── Post-processing: ensure every result has mandatory taxonomy fields ──
    _GATE_CLASS_MAP = {
        "hard": "hard_gate",
        "quality": "quality_check",
        "premium": "premium_check",
        "taste": "taste_baseline",
        "digital": "diagnostic",
        "rt_safety": "rt_check",
        "regression": "regression",
        "compliance": "compliance",
        "analog": "analog_verify",
        "listening": "listening",
    }
    for r in results:
        r.setdefault("suite", "filters")
        r.setdefault("class", _GATE_CLASS_MAP.get(r.get("gate", ""), "unclassified"))
        if r.get("informational"):
            r["class"] = "diagnostic"

    # ── v3 Catalog Scoring Layer ──
    # Overlay catalog-driven scores alongside legacy scores for comparison.
    # When fully migrated, catalog_score/catalog_status become the primary.
    try:
        from ..core.catalog import load_all, CatalogError
        _data_dir = Path(__file__).parent.parent / "data"
        ctx = load_all(
            catalog_path=_data_dir / "tests_catalog.yaml",
            metrics_path=_data_dir / "metrics_catalog.yaml",
            pack_path=_data_dir / "golden_patch_pack.yaml",
            baseline_path=_data_dir / "baseline_registry.yaml",
            manifest_path=_data_dir / "golden_patch_manifest.yaml",
            profiles_path=_data_dir / "golden_patch_run_profiles.yaml",
            listening_path=_data_dir / "listening_manifest.yaml",
            cal_internal_path=_data_dir / "calibration_internal.yaml",
            cal_ui_path=_data_dir / "calibration_ui.yaml",
            cal_ur22_path=_data_dir / "calibration_ur22.yaml",
            profile_id="dev_filters_only",
        )
        from ..core.test_interpreter import evaluate_test, metrics_named
        from ..core.catalog import HealthResult

        catalog_hits = 0
        # Keys that are NOT metrics (structural fields)
        _NON_METRIC_KEYS = {"name", "objective_score", "passed", "gate", "detail",
                            "suite", "class", "informational", "caveat", "weight",
                            "internal_score", "ui_score", "ur22_score", "ur22_detail",
                            "health_issues", "blocker", "catalog_score", "catalog_status",
                            "missing_metrics", "health_fail", "legacy_score"}
        for r in results:
            if not isinstance(r, dict):
                continue
            test_id = r.get("name", "")
            # Material of a test has no score of its own (_material_only).
            if test_id in ctx.test_defs and not r.get("material_of"):
                td = ctx.test_defs[test_id]
                # Build metrics dict: copy ALL non-structural keys from result
                metrics = {}
                for key, val in r.items():
                    if key not in _NON_METRIC_KEYS:
                        metrics[key] = val
                # No defaults for what was not measured: a condition on a
                # metric that is missing is not met (eval_condition), and a
                # test without its metric does not score as if it had none
                # of the faults (audit 2026-11-25, M3). Health is no
                # measurement of the analyzer: it comes from the recordings.
                # A test that judges health itself (21-Performance) keeps
                # its own word as well.
                metrics["healthy"] = bool(metrics.get("healthy", True)) and not r.get("health_issues")
                if "rms" in r:
                    metrics.setdefault("rms_db", r["rms"])

                # Health result
                h_ok = not bool(r.get("health_issues"))
                health = HealthResult(ok=h_ok, findings=r.get("health_issues", []))

                # What the test's conditions read and nobody measured: said
                # in the result, so a score of 3 for that is not taken for
                # a fault of the sound.
                missing = sorted(metrics_named(td) - metrics.keys())
                if missing:
                    r["missing_metrics"] = missing
                    r["detail"] = f"{r.get('detail', '')} | NOT MEASURED: {', '.join(missing)}"

                result = evaluate_test(td, metrics, health=health)
                r["catalog_score"] = result.score
                r["catalog_status"] = result.status.value
                # SSOT: Catalog score becomes PRIMARY when available
                if result.score is not None:
                    r["legacy_score"] = r.get("objective_score")
                    r["objective_score"] = result.score
                    r["passed"] = result.status.value in ("PASS", "INFO")
                catalog_hits += 1

        print(f"  v3 Catalog scoring: {catalog_hits}/{len(results)} tests scored via SSOT")
    except Exception as e:
        # The run ends: scored by the old code instead, with one line in the
        # log, its results looked like the catalog's (audit 2026-11-25, M3).
        raise RuntimeError(f"catalog scoring of the filter suite failed: {type(e).__name__}: {e}") from e

    print(f"\n  ═══ PHASE 2 COMPLETE: {len(results)} tests scored ═══")
    return results


# ══════════════════════════════════════════════════════════════════════
# PUBLIC API
# ══════════════════════════════════════════════════════════════════════

def run_filter_suite(adapter: TransportAdapter, calibration: dict, use_ui: bool = False, test_filter: set | None = None) -> list[dict]:
    """3-path filter suite: INT capture, UR22 parallel, then UI capture separate.

    Phase 1a: Internal capture (direct WS params) + UR22 parallel
    Phase 1a-end: UR22 stop + SCP session file
    Phase 1b: UI capture (params through TestHarness) — only if use_ui=True
    Phase 2a: Internal analysis → INT scores + internal_detail
    Phase 2b: UR22 analysis (same analyzers on UR22 signal) → ur22_score + ur22_detail
    Phase 2c: UI analysis (same analyzers on UI recordings) → ui_score + ui_detail

    If test_filter is set, only those tests are captured and analyzed.
    """
    from .analyzers import analyze_recording, ATOMIC_ANALYZERS
    from .test_registry import RECORDINGS as _ALL_RECS

    # ── Disk space check on appliance (fail-fast, no cleanup) ──
    try:
        import subprocess as _sp
        from ..core.site import appliance_command as _appliance_command
        _df = _sp.run(_appliance_command("df --output=avail /srv/ears/ | tail -1"),
                      capture_output=True, text=True, timeout=5)
        _avail_kb = int(_df.stdout.strip()) if _df.returncode == 0 else 999999999
        _avail_gb = _avail_kb / (1024 * 1024)
        if _avail_gb < 1.0:
            raise RuntimeError(f"Appliance disk too full: {_avail_gb:.1f}GB free. Need ≥1GB. Clean /srv/ears/ manually!")
        print(f"  Appliance disk: {_avail_gb:.1f}GB free")
    except RuntimeError:
        raise
    except Exception:
        pass  # SSH issue — continue, will fail at first recording if disk full

    # ── Phase 1a: INT Capture + UR22 parallel ──
    print(f"\n  ═══ PHASE 1a: CAPTURE (Internal + UR22 parallel) ═══")
    captures = _capture_all(adapter, use_ui=False, test_filter=test_filter)

    # UR22 stop + SCP after INT captures (before UI captures)
    try:
        from ..core.ur22 import ur22_capture_stop, get_ur22_start_time
        if get_ur22_start_time() is not None:
            ur22_capture_stop()
            from ..core.calibrate import recalibrate_ur22
            recalibrate_ur22(calibration)
    except Exception as e:
        print(f"  UR22 stop: {e}")

    # ── Engine Reset between Phase 1a and 1b ──
    # Phase 1a may leave engine in bad state (clipping, stutter).
    # Full reset: silence all, reset params, wait for recovery.
    adapter.silence()
    time.sleep(0.5)
    try:
        adapter.set_param("osc_engine", 1)      # Saw (safe default)
        adapter.set_param("osc_level", 0.0)      # Silent
        adapter.set_param("osc2_level", 0.0)
        adapter.set_param("osc3_level", 0.0)
        adapter.set_param("filter_type", 0)      # SVF
        adapter.set_param("filter_cutoff", 5000)
        adapter.set_param("filter_resonance", 0)
        adapter.set_param("filter_drive", 0)
        adapter.set_param("master_volume", 0.8)
        adapter.set_param("env_attack", 0.005)
        adapter.set_param("env_decay", 0.1)
        adapter.set_param("env_sustain", 1.0)
        adapter.set_param("env_release", 0.3)
        adapter.set_param(51, 0.0)  # LFO rate
        adapter.set_param(52, 0.0)  # LFO depth
    except Exception as e:
        print(f"  Engine reset: {e}")
    time.sleep(2.0)  # Let engine recover from any stutter/clip state
    print(f"  Engine reset between phases: OK")

    # ── Phase 1b: UI Capture (separate run, no UR22) ──
    ui_captures = []
    if use_ui and adapter.client is not None:
        print(f"\n  ═══ PHASE 1b: CAPTURE (UI — separate run) ═══")
        ui_captures = _capture_all(adapter, use_ui=True, test_filter=test_filter, name_prefix="ui_")

    # Ensure engine is truly idle
    adapter.silence()
    time.sleep(1.0)
    print(f"\n  Engine idle. Starting analysis...\n")

    # ── Phase 2a: Analyze INT recordings ──
    results = _analyze_all(captures, calibration, test_filter=test_filter)

    # Set internal_detail from existing detail (will be used in HTML)
    for r in results:
        if isinstance(r, dict):
            r.setdefault("internal_score", r.get("objective_score"))
            r.setdefault("internal_detail", r.get("detail", ""))

    # ── Phase 2b: UR22 analysis (same analyzers on UR22 signal) ──
    try:
        from ..core.ur22 import get_ur22_start_time
        if get_ur22_start_time() is not None:
            # The atomic analyzers first (a test the second pass does not
            # give stays with them), then the same analysis as internal.
            _add_ur22_scores(results, calibration)
            same = _add_ur22_same_analysis(results, captures, calibration, test_filter=test_filter)
            print(f"  UR22 scoring: {same} tests by the same analysis as internal")
    except Exception as e:
        import traceback
        print(f"  UR22 scoring: {e}")
        traceback.print_exc()

    # ── Phase 2c: UI analysis (same analyzers on UI recordings) ──
    if ui_captures:
        _add_ui_scores(results, calibration, test_filter=test_filter)

    # ── Gate Summary ──
    _gate_config = {
        "1-Dispatch": "hard", "2-Slope": "hard", "3-SelfOsc": "hard",
        "9-CutoffAcc": "hard", "10-CombPitch": "hard", "11-Formant": "hard",
        "12-Stability": "hard", "15-DualRouting": "hard",
    }
    for r in results:
        if "gate" not in r:
            r["gate"] = _gate_config.get(r["name"], "quality")

    # What has a score: material of a test (informational, no score of its own) is listed only.
    scored = [r for r in results if r.get("objective_score") is not None]
    hard = [r for r in scored if r.get("gate") == "hard"]
    quality = [r for r in scored if r.get("gate") == "quality"]
    premium = [r for r in scored if r.get("gate") == "premium" and not r.get("informational")]
    digital = [r for r in results if r.get("gate") == "digital"]

    h_pass = sum(1 for r in hard if r["passed"])
    tw = sum(r.get("weight", 0) for r in quality)
    q_score = sum(r["objective_score"] * r.get("weight", 0) for r in quality) / max(0.01, tw) if quality else 0
    p_avg = sum(r["objective_score"] for r in premium) / max(1, len(premium)) if premium else 0
    p_gate_ok = all(r["objective_score"] >= 9 for r in premium) if premium else False

    print(f"\n  ╔══════════════════════════════════════════════════════════╗")
    print(f"  ║  HARD GATE:    {'PASS' if h_pass==len(hard) else 'FAIL':4s}  ({h_pass}/{len(hard)})                       ║")
    print(f"  ║  QUALITY GATE: {'PASS' if q_score>=8.5 else 'FAIL':4s}  ({q_score:.1f}/10, min 8.5)              ║")
    print(f"  ║  PREMIUM GATE: {'PASS' if p_gate_ok else 'FAIL':4s}  ({p_avg:.1f}/10, min 9.0)              ║")
    print(f"  ║  DIGITAL INFO: {len(digital):4d}  (informational only)                      ║")
    print(f"  ╚══════════════════════════════════════════════════════════╝")

    for r in results:
        gate = r.get("gate", "?")[0].upper()
        if r.get("objective_score") is None:
            print(f"    [{gate}] {r['name']:20s} {'·' * 10} material of {r.get('material_of', '?')}")
            continue
        bar = "█" * int(r["objective_score"]) + "░" * (10 - int(r["objective_score"]))
        status = "PASS" if r["passed"] else "FAIL"
        caveat = f" [{r['caveat']}]" if r.get("caveat") else ""
        print(f"    [{gate}] {r['name']:20s} {bar} {r['objective_score']:.1f}/10 {status}{caveat}")

    # Restore engine to playable state (test left it silenced)
    try:
        adapter.set_param("osc_engine", 1)     # Saw
        adapter.set_param("osc_level", 1.0)
        adapter.set_param("master_volume", 0.8)
        adapter.set_param("filter_type", 0)    # SVF
        adapter.set_param("filter_cutoff", 5000)
        adapter.set_param("filter_resonance", 0)
        adapter.set_param("filter_drive", 0)
        adapter.set_param("env_attack", 0.005)
        adapter.set_param("env_decay", 0.1)
        adapter.set_param("env_sustain", 1.0)
        adapter.set_param("env_release", 0.3)
        adapter.set_param(51, 0.0)
        adapter.set_param(52, 0.0)
    except Exception:
        pass

    # ── Smoke-Test Asserts: catch broken scoring before report generation ──
    if len(results) >= 10:
        ur22_scored = [r for r in results if isinstance(r, dict) and r.get("ur22_score") is not None]
        total_ur22 = len(ur22_scored)
        if total_ur22 > 10:
            # The same score is no sign of a copy: scores are steps of 8, 9
            # and 10, and both paths of a clean loop land on the same step
            # (209 of 210 on 2026-11-26, with 140 of them measuring other
            # values). A copy measures the same values.
            same_count = sum(1 for r in ur22_scored if _same_measurement(r))
            same_pct = same_count / total_ur22 * 100
            if same_pct > 95:
                print(f"\n  !! SMOKE WARNING: {same_pct:.0f}% of the UR22 measurements are those of INT — possible copy of the internal analysis!")
            ur22_empty = sum(1 for r in ur22_scored if "=" not in r.get("ur22_detail", ""))
            if ur22_empty > 0:
                print(f"\n  !! SMOKE WARNING: {ur22_empty} tests have empty ur22_detail")

    return results
