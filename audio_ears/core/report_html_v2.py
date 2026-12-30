"""HTML Report v2 — 6-Gate Release Architecture with signal-path overview.

v3: TEST_INFO loaded from tests_catalog.yaml when available (catalog SSOT).
Hardcoded dict kept as fallback for backward compatibility.
"""
import json
from datetime import datetime
from html import escape
from pathlib import Path

from .gates import GATE_NAMES, GateID, GateResult, ReleaseDecision


def _format_condition(cond: dict) -> str:
    """Format a single condition expression as human-readable string."""
    m = cond.get("metric", "?")
    op = cond.get("op", "?")
    if op in ("between_inclusive", "between_exclusive"):
        lo = cond.get("min", "?")
        hi = cond.get("max", "?")
        bracket = "[]" if op == "between_inclusive" else "()"
        return f"{lo} {bracket[0]}≤ {m} ≤{bracket[1]} {hi}"
    v = cond.get("value", cond.get("value_from_metric", "?"))
    op_symbols = {"eq": "=", "ne": "≠", "gt": ">", "gte": "≥", "lt": "<", "lte": "≤"}
    return f"{m} {op_symbols.get(op, op)} {v}"


def _format_pass_if(pass_if: dict) -> str:
    """Format full pass_if block as human-readable rule."""
    if not pass_if:
        return ""
    parts = []
    for cond in pass_if.get("all", []):
        if isinstance(cond, dict):
            parts.append(_format_condition(cond))
    if parts:
        return " AND ".join(parts)
    parts = []
    for cond in pass_if.get("any", []):
        if isinstance(cond, dict):
            parts.append(_format_condition(cond))
    if parts:
        return " OR ".join(parts)
    return ""


def _format_score_if(score_if: dict) -> str:
    """Format score_if branches as compact summary."""
    branch_names = ["perfect_pass", "strong_pass", "pass", "soft_fail", "hard_fail", "total_fail"]
    score_map = {"perfect_pass": 10, "strong_pass": 9, "pass": 8, "soft_fail": 5, "hard_fail": 3, "total_fail": 0}
    parts = []
    for branch in branch_names:
        block = score_if.get(branch)
        if not block:
            continue
        conds = block.get("all", block.get("any", []))
        if conds:
            rule = " AND ".join(_format_condition(c) for c in conds if isinstance(c, dict))
            parts.append(f"{score_map.get(branch, '?')}pt: {rule}")
    return " | ".join(parts[:3])  # show top 3 branches


def _load_catalog_test_info() -> dict[str, tuple[str, str, str]]:
    """Load test descriptions from tests_catalog.yaml (SSOT).

    Returns dict of test_id → (description, pass_rule, score_branches).
    Falls back to empty dict if catalog unavailable.
    """
    try:
        import yaml
        catalog_path = Path(__file__).parent.parent / "data" / "tests_catalog.yaml"
        if not catalog_path.exists():
            return {}
        with open(catalog_path) as f:
            catalog = yaml.safe_load(f)
        info = {}
        for test in catalog.get("tests", []):
            tid = test.get("id", "")
            desc = test.get("description", test.get("title", ""))
            pass_rule = _format_pass_if(test.get("pass_if", {}))
            score_branches = _format_score_if(test.get("score_if", {}))
            info[tid] = (desc, pass_rule, score_branches)
        return info
    except Exception:
        return {}


def _load_baseline_count() -> int:
    """Count registered baselines from baseline_registry.yaml."""
    try:
        import yaml
        bl_path = Path(__file__).parent.parent / "data" / "baseline_registry.yaml"
        if not bl_path.exists():
            return 0
        with open(bl_path) as f:
            data = yaml.safe_load(f)
        return len(data.get("baselines") or [])
    except Exception:
        return 0


# Load catalog-based test info at module load time
_CATALOG_TEST_INFO = _load_catalog_test_info()


GATE_COLORS = {
    GateID.A: "#8af",
    GateID.B: "#f8a",
    GateID.C: "#8fa",
    GateID.D: "#fa8",
    GateID.E: "#a8f",
    GateID.F: "#ff8",
}

GATE_ICONS = {
    GateID.A: "&#9874;",
    GateID.B: "&#9889;",
    GateID.C: "&#9881;",
    GateID.D: "&#9835;",
    GateID.E: "&#9733;",
    GateID.F: "&#9834;",
}


# DEPRECATED: Legacy test descriptions — used as FALLBACK when catalog unavailable.
# SSOT is now tests_catalog.yaml (loaded via _CATALOG_TEST_INFO above).
TEST_INFO = {
    "1-Dispatch": ("All 8 filter types produce distinct signal", "8/8 signal + >=14/28 spectrally different"),
    "2-Slope": ("LP roll-off matches topology (12/24dB/oct)", "4/4 within +-6dB of expected, R2>0.8"),
    "3-SelfOsc": ("Filter self-oscillates cleanly at reso=1.0", "3/3 oscillating + pitch stable (±50¢) + THD<5%"),
    "9-CutoffAcc": ("Measured -3dB point matches set cutoff (freq-dependent ratio)", "2/3 within 15% + proportionality"),
    "10-CombPitch": ("Comb filter pitch tracks cutoff", "f0 within +-50 cents of target"),
    "11-Formant": ("Formant F1 frequency matches vowel", "2/2 F1 within +-200Hz of expected"),
    "12-Stability": ("No NaN/Inf/explosion at extreme settings", "16/16 stable, peak<0.95 (0.99 for reso=1.0)"),
    "15-DualRouting": ("Serial LP+HP = bandpass shape", "mid > bass AND mid > treble"),
    "4-ResoChar": ("THD ordering: SVF < Ladder < Diode", "correct monotonic THD order"),
    "5-BassComp": ("Bass preserved at high resonance", "SVF >-3dB, Ladder >-4dB loss"),
    "6-Drive": ("Drive adds harmonics", "driven THD > 1.5x clean THD"),
    "7-Morph": ("Morph LP->BP->HP shifts centroid up", "centroid monotonically increasing"),
    "8-KeyTrack": ("The cutoff follows the key", "cutoff at C2, C4 and C6 within 5% of 500, 2000 and 8000 Hz"),
    "13-VowelMorph": ("5 vowels have distinct F1 frequencies", ">=3 unique F1 values (50Hz bins)"),
    "14-CombChar": ("KS damping affects timbre (spectral flatness)", "flatness diff > 0.05 between reso=0.2 and 0.9"),
    "16-Transient": ("Filter attack crest per topology", "SVF/Ladder/K35 each in topology-specific target range"),
    "17-Zipper": ("Cutoff sweep leaves no steps", "bends at most 2.5x the sine's own"),
    "18-GainMatch": ("Filter types have similar output level", "spread < 3dB across 5 types"),
    "19-Stereo": ("Stereo width via per-OSC pan", "width>=0.01 with OSC1 L / OSC2 R panning, one OSC in the middle equal on both sides"),
    "20-CutMod": ("LFO modulation audible, no steps", "level swings by 1dB or more, bends at most 2.5x the sine's own"),
    "21-Performance": ("32 voices play without clipping", "RMS>-40dB, peak<0.9, healthy"),
    "P1-Smoothness": ("Param sweeps leave no steps", "bends at most 2.5x the sine's own, max var <4dB"),
    "P2-BassRetain": ("Bass preserved under reso/drive/mod", "worst loss >=-3dB"),
    "P3-ResoBeauty": ("Resonance sounds musical, not harsh", "harsh <+3dB, bass >-20dB relative"),
    "P4-ChordStab": ("A chord keeps the balance the filter's design gives it", "within 1 dB of the model"),
    "P5-SweetSpot": ("Broad usable param space", ">70% of 60 settings sound good"),
    "P6-TopoMorph": ("Filter types have similar loudness", "RMS spread <=3dB across topologies"),
    "P7-VoiceChar": ("Multi-octave voicing is spectrally rich", "filter of each voice within 2 dB of its envelope, seven notes, bandwidth>500Hz, flatness<0.5, RMS>-20dB"),
    "P8-VocalQual": ("Formant peaks are clearly prominent", "avg peaks >=3, prominence >5dB"),
    "S1-HighVoice": ("16 voices play without artifacts", "RMS>-40dB, clicks<10, healthy"),
    "S2-Automation": ("Rapid param changes cause no glitches", "max 2 clicks, healthy"),
    "S3-FilterSwitch": ("Filter type switching is stable", "RMS>-40dB, finite, healthy, no click at 40 switches"),
    "S4-LongRun": ("60s sustained play is stable", "RMS spread <1dB, all >-40dB, healthy, no step, level moved by 6dB or more in each segment"),
    "M1-BassIntegrity": ("Bass fundamental preserved in mix", "RMS>-20dB + fundamental present"),
    "M2-LeadClarity": ("Lead stays clear under cutoff sweep", "clicks<10, RMS>-20dB, healthy"),
    "M3-ChordStability": ("Chord stable through filter over time", "RMS spread <3dB"),
    "M4-FormantContext": ("Vowel F1+F2 recognizable in context", "both F1 and F2 peaks present"),
}

EXPECTED_GATE_E = {
    "filters": [
        "P1-Smoothness",
        "P2-BassRetain",
        "P3-ResoBeauty",
        "P4-ChordStab",
        "P5-SweetSpot",
        "P6-TopoMorph",
        "P7-VoiceChar",
        "P8-VocalQual",
    ],
    "mix_context": [
        "M1-BassIntegrity",
        "M2-LeadClarity",
        "M3-ChordStability",
        "M4-FormantContext",
    ],
    "stress": [
        "S1-HighVoice",
        "S2-Automation",
        "S3-FilterSwitch",
        "S4-LongRun",
    ],
    "regression": [
        "R-Reese Bass",
        "R-Acid Lead",
        "R-Warm Pad",
        "R-Comb String",
        "R-Formant Vowel",
        "R-Phaser Sweep",
        "R-Diode Screech",
        "R-K35 Acid",
    ],
}


def _gate_ampel(gate: GateResult) -> str:
    # 0/0 tests = NOT RUN (grey), not PASS
    if gate.total_count == 0:
        color = "#666"
        bg = "#1a1a1a"
        status = "N/A"
    elif gate.undecided:
        # Measured, not judged here (timing on the desktop).
        color = "#ffaa00"
        bg = "#3a3a1a"
        status = "NOT DECIDED"
    elif gate.passed:
        color = "#00ff88"
        bg = "#1a3a1a"
        status = "PASS"
    else:
        color = "#ff3355"
        bg = "#3a1a1a"
        status = "FAIL"
    icon = GATE_ICONS.get(gate.gate, "?")
    name = GATE_NAMES.get(gate.gate, "?")
    return (
        f'<div style="text-align:center;padding:12px 16px;border:2px solid {color};'
        f'border-radius:12px;background:{bg};min-width:120px">'
        f'<div style="font-size:24px">{icon}</div>'
        f'<div style="color:{color};font-size:20px;font-weight:bold;margin:4px 0">'
        f'{status}</div>'
        f'<div style="color:#aaa;font-size:10px;text-transform:uppercase">Gate {gate.gate.value}</div>'
        f'<div style="color:#888;font-size:9px;margin-top:2px">{escape(name)}</div>'
        f'<div style="color:#666;font-size:9px">{gate.pass_count}/{gate.total_count}</div>'
        f'</div>'
    )


def _score_color(score: float | None) -> str:
    if score is None:
        return "#555"
    if score >= 9:
        return "#00ff88"
    if score >= 7:
        return "#ffcc00"
    if score >= 5:
        return "#ff8800"
    return "#ff3355"


def _svg_three_path_bar(
    internal_score: float | None,
    ui_score: float | None,
    ur22_score: float | None,
    max_val: float = 10,
    width: int = 420,
) -> str:
    third = width // 3
    values = [internal_score, ui_score, ur22_score]
    colors = ["#00bcd4", "#e040fb", "#ff8800"]
    labels = []
    bars = []
    for idx, value in enumerate(values):
        pct = 0 if value is None else min(1, max(0, value / max_val))
        bar_w = int(pct * (third - 12))
        x = idx * third + 6
        label_x = idx * third + third // 2
        label = "N/A" if value is None else f"{value:.1f}"
        labels.append(
            f'<text x="{label_x}" y="18" text-anchor="middle" fill="#aaa" font-size="9">{label}</text>'
        )
        if value is not None:
            bars.append(
                f'<rect x="{x}" y="4" width="{bar_w}" height="16" fill="{colors[idx]}" rx="3"/>'
            )
    return (
        f'<svg width="{width}" height="24" viewBox="0 0 {width} 24">'
        + "".join(bars)
        + "".join(labels)
        + "</svg>"
    )


def _path_badge(label: str, state: str, detail: str) -> str:
    color_map = {"RUN": "#00ff88", "PARTIAL": "#ffcc00", "OFF": "#666"}
    color = color_map.get(state, "#666")
    return (
        f'<div style="padding:10px 14px;border:1px solid {color};border-radius:8px;background:#171717;min-width:180px">'
        f'<div style="color:#aaa;font-size:10px;text-transform:uppercase">{escape(label)}</div>'
        f'<div style="color:{color};font-size:18px;font-weight:bold">{escape(state)}</div>'
        f'<div style="color:#777;font-size:11px">{escape(detail)}</div>'
        f'</div>'
    )


def _source_floor_score(test: dict) -> float | None:
    candidates: list[float] = []
    internal_score = test.get("internal_score")
    if internal_score is None and not test.get("not_run", False):
        internal_score = test.get("objective_score")
    if internal_score is not None:
        candidates.append(float(internal_score))
    ui_score = test.get("ui_score")
    if ui_score is not None:
        candidates.append(float(ui_score))
    if not candidates:
        return None
    return min(candidates)


def _result_matrix_row(test: dict) -> str:
    name = escape(test.get("name", "?"))
    passed = test.get("passed", False)
    not_run = test.get("not_run", False)
    informational = test.get("informational", False)
    detail = escape(test.get("detail", ""))
    suite = escape(test.get("suite", ""))
    not_checked = test.get("not_checked") and test.get("ui_passed") is not False
    status = ("NOT RUN" if not_run else "NOT CHECKED" if not_checked else "INFO" if informational
              else "PASS" if passed else "FAIL")
    status_color = "#666" if not_run else "#ffcc00" if not_checked else "#66ccff" if informational else "#00ff88" if passed else "#ff3355"
    internal_score = test.get("internal_score")
    if internal_score is None and not not_run:
        internal_score = test.get("objective_score")
    ui_score = test.get("ui_score")
    ur22_score = test.get("ur22_score")
    ur22_verify_score = test.get("ur22_verify_score", ur22_score)
    ur22_display_score = ur22_score
    ref_score = _source_floor_score(test)
    if ur22_verify_score is not None and ref_score is not None:
        ur22_display_score = min(float(ur22_verify_score), float(ref_score))
    ur22_detail = escape(test.get("ur22_detail", ""))
    path_bar = _svg_three_path_bar(internal_score, ui_score, ur22_display_score)

    # Health badges
    health_badges = ""
    if test.get("health_fail"):
        health_badges += ' <span style="background:#ff3355;color:#fff;padding:1px 4px;border-radius:3px;font-size:8px">CLIP</span>'
    detail_lower = detail.lower()
    if "dropout" in detail_lower:
        health_badges += ' <span style="background:#ff8800;color:#fff;padding:1px 4px;border-radius:3px;font-size:8px">DROP</span>'
    if "nan" in detail_lower or "inf" in detail_lower:
        health_badges += ' <span style="background:#ff00ff;color:#fff;padding:1px 4px;border-radius:3px;font-size:8px">NaN</span>'
    if "hot_reso" in detail_lower:
        health_badges += ' <span style="background:#ff8800;color:#111;padding:1px 4px;border-radius:3px;font-size:8px">HOT</span>'

    # Test description + scoring criteria
    raw_name = test.get("name", "?")
    _catalog_entry = _CATALOG_TEST_INFO.get(raw_name)
    if _catalog_entry:
        test_desc, test_pass_rule, test_score_branches = _catalog_entry
        test_criteria = test_pass_rule
    else:
        _legacy = TEST_INFO.get(raw_name, ("", ""))
        test_desc, test_criteria = _legacy
        test_score_branches = ""
    desc_html = ""
    if test_desc:
        desc_html = f'<div style="color:#777;font-size:9px;margin-top:1px">{escape(test_desc)}</div>'
        if test_criteria:
            desc_html += f'<div style="color:#6a6;font-size:8px">Pass if: {escape(test_criteria)}</div>'
        if test_score_branches:
            desc_html += f'<div style="color:#556;font-size:8px">Scoring: {escape(test_score_branches)}</div>'

    # Duration from registry (filter + osc)
    try:
        from audio_ears.suites.test_registry import AGGREGATES as _AGG, RECORDINGS as _REC
        _agg = _AGG.get(raw_name)
        if _agg:
            _dur = sum(_REC[r].expected_dur_s for r in _agg.recordings if r in _REC)
            _n = len(_agg.recordings)
            desc_html += f'<div style="color:#555;font-size:8px">{_n} rec | ~{_dur:.0f}s</div>'
        else:
            try:
                from audio_ears.suites.osc_test_registry import AGGREGATES as _OAGG, RECORDINGS as _OREC
                _oagg = _OAGG.get(raw_name)
                if _oagg:
                    _dur = sum(_OREC[r].expected_dur_s for r in _oagg.recordings if r in _OREC)
                    _n = len(_oagg.recordings)
                    desc_html += f'<div style="color:#555;font-size:8px">{_n} rec | ~{_dur:.0f}s</div>'
            except ImportError:
                pass
    except Exception:
        pass

    # Run buttons (call test_runner_server on laptop)
    btn_style = 'style="padding:2px 6px;margin:1px;border:1px solid #555;border-radius:3px;background:#222;color:#aaa;cursor:pointer;font-size:9px"'
    run_btns = (
        f'<td style="padding:4px 4px;white-space:nowrap">'
        f'<button {btn_style} onclick="runTest(\'{raw_name}\',\'all\')">All</button>'
        f'<button {btn_style} onclick="runTest(\'{raw_name}\',\'internal\')">Int</button>'
        f'<button {btn_style} onclick="runTest(\'{raw_name}\',\'ur22\')">UR22</button>'
        f'<button {btn_style} onclick="runTest(\'{raw_name}\',\'ui\')">UI</button>'
        f'</td>'
    )

    # Sanitize name for HTML id
    row_id = raw_name.replace(" ", "_").replace("-", "_")

    return (
        f'<tr id="row_{row_id}" style="border-bottom:1px solid #222">'
        f'<td id="status_{row_id}" style="padding:4px 8px;color:{status_color};font-weight:bold;width:72px">{status}</td>'
        f'<td style="padding:4px 8px;width:260px">{name}{health_badges}'
        f'{desc_html}'
        f'<div style="color:#666;font-size:10px">{suite or "unspecified suite"}</div></td>'
        f'<td id="score_{row_id}" style="padding:4px 8px;width:440px">{path_bar}</td>'
        f'{run_btns}'
        f'</tr>'
    )


def _informational_row(test: dict) -> str:
    name = escape(test.get("name", "?"))
    raw = test.get("objective_score", 0)
    detail = escape(test.get("detail", ""))
    return (
        f'<tr style="border-bottom:1px solid #222">'
        f'<td style="padding:4px 8px;color:#66ccff;font-weight:bold;width:72px">INFO</td>'
        f'<td style="padding:4px 8px;width:220px">{name}</td>'
        f'<td style="padding:4px 8px;width:90px;color:#66ccff;font-weight:bold">{"—" if raw is None else f"{float(raw):.1f}"}</td>'
        f'<td style="padding:4px 8px;font-size:11px;color:#7ec8ff">{detail} | digital-only informational</td>'
        f'</tr>'
    )


def _test_row(test: dict, gate_color: str) -> str:
    name = escape(test.get("name", "?"))
    not_run = test.get("not_run", False)
    informational = test.get("informational", False)
    score = test.get("objective_score", 0)
    if score is None:
        # Material of a test: no score of its own.
        score = 0
        informational = True
    detail = escape(test.get("detail", ""))
    if not_run:
        return (
            f'<tr style="border-bottom:1px solid #222">'
            f'<td style="padding:4px 8px;color:#666;font-weight:bold;width:70px">NOT RUN</td>'
            f'<td style="padding:4px 8px;color:{gate_color}">{name}</td>'
            f'<td style="padding:4px 8px;width:220px;color:#666">tier/suite not executed</td>'
            f'<td style="padding:4px 8px;font-size:11px;color:#666">{detail}</td>'
            f'</tr>'
        )
    if informational:
        bar_color = "#66ccff"
        bar_w = int(min(10, score) * 20)
        return (
            f'<tr style="border-bottom:1px solid #222">'
            f'<td style="padding:4px 8px;color:#66ccff;font-weight:bold;width:70px">INFO</td>'
            f'<td style="padding:4px 8px;color:{gate_color}">{name}</td>'
            f'<td style="padding:4px 8px;width:220px">'
            f'<div style="background:#222;border-radius:3px;height:14px;width:200px;display:inline-block;vertical-align:middle">'
            f'<div style="background:{bar_color};height:14px;width:{bar_w}px;border-radius:3px"></div></div>'
            f' <span style="color:{bar_color};font-size:12px;font-weight:bold">{score:.1f}</span></td>'
            f'<td style="padding:4px 8px;font-size:11px;color:#7ec8ff">{detail} | digital-only informational</td>'
            f'</tr>'
        )
    if test.get("not_checked"):
        return (
            f'<tr style="border-bottom:1px solid #222222">'
            f'<td style="padding:4px 8px;color:#ffcc00;font-weight:bold;width:70px">NOT CHECKED</td>'
            f'<td style="padding:4px 8px;color:{gate_color}">{name}</td>'
            f'<td style="padding:4px 8px;width:220px;color:#ffcc00">nothing to compare with</td>'
            f'<td style="padding:4px 8px;font-size:11px;color:#888888">{detail}</td>'
            f'</tr>'
        )
    passed = test.get("passed", False)
    target_met = test.get("target_met", score >= 9)
    iteration_req = test.get("iteration_required", not target_met)
    status_color = "#00ff88" if passed else "#ff3355"
    bar_color = _score_color(score)
    bar_w = int(min(10, score) * 20)
    # Target badge: green checkmark if >=9, orange arrow if iteration needed
    if target_met:
        target_badge = '<span style="color:#00ff88;font-size:10px" title="Target >=9 met">&#10004;</span>'
    elif passed:
        target_badge = '<span style="color:#ff8800;font-size:10px" title="PASS but <9 — iteration required">&#8635;</span>'
    else:
        target_badge = '<span style="color:#ff3355;font-size:10px" title="FAIL — fix required">&#10008;</span>'
    # Test description + criteria
    raw_name = test.get("name", "?")
    _catalog_entry = _CATALOG_TEST_INFO.get(raw_name)
    if _catalog_entry:
        test_desc, test_pass_rule, test_score_branches = _catalog_entry
        test_criteria = test_pass_rule
    else:
        _legacy = TEST_INFO.get(raw_name, ("", ""))
        test_desc, test_criteria = _legacy
        test_score_branches = ""
    desc_html = ""
    if test_desc:
        desc_html = f'<div style="color:#777;font-size:9px">{escape(test_desc)} | {escape(test_criteria)}</div>'
    return (
        f'<tr style="border-bottom:1px solid #222">'
        f'<td style="padding:4px 8px;color:{status_color};font-weight:bold;width:70px">'
        f'{"PASS" if passed else "FAIL"} {target_badge}</td>'
        f'<td style="padding:4px 8px;color:{gate_color}">{name}{desc_html}</td>'
        f'<td style="padding:4px 8px;width:220px">'
        f'<div style="background:#222;border-radius:3px;height:14px;width:200px;display:inline-block;vertical-align:middle">'
        f'<div style="background:{bar_color};height:14px;width:{bar_w}px;border-radius:3px"></div></div>'
        f' <span style="color:{bar_color};font-size:12px;font-weight:bold">{score:.1f}</span></td>'
        f'<td style="padding:4px 8px;font-size:11px;color:#888">{detail}</td>'
        f'</tr>'
    )


def _gate_tests_with_placeholders(gate: GateResult, executed_suites: list[str]) -> list[dict]:
    tests = list(gate.tests)
    if gate.gate != GateID.E:
        return tests

    present = {test.get("name") for test in tests}
    placeholders = []
    for suite_name, expected_names in EXPECTED_GATE_E.items():
        if suite_name in executed_suites:
            continue
        for test_name in expected_names:
            if test_name in present:
                continue
            placeholders.append(
                {
                    "name": test_name,
                    "not_run": True,
                    "suite": suite_name,
                    "detail": f"{suite_name} suite not executed in this run",
                }
            )
    return tests + placeholders


def _gate_e_subdomains(tests: list[dict], color: str) -> str:
    """Render Gate E subdomain sections (Plan A.15).

    Subdomains: premium (klingt edel), regression (klingt wie gestern),
    stress (überlebt Produktion).
    """
    # Load subdomain definitions from catalog
    try:
        import yaml
        catalog_path = Path(__file__).parent.parent / "data" / "tests_catalog.yaml"
        if not catalog_path.exists():
            return ""
        with open(catalog_path) as f:
            catalog = yaml.safe_load(f)
        gate_e_agg = catalog.get("gate_aggregation", {}).get("gate_e", {})
        subdomains = gate_e_agg.get("subdomains", {})
        if not subdomains:
            return ""
    except Exception:
        return ""

    test_by_name = {t.get("name", ""): t for t in tests}

    subdomain_colors = {
        "premium": "#a8f",
        "regression": "#8af",
        "stress": "#f8a",
    }

    html_parts = []
    for sd_name, sd_def in subdomains.items():
        sd_tests = sd_def.get("tests", [])
        sd_desc = sd_def.get("description", "")
        sd_color = subdomain_colors.get(sd_name, "#888")

        # Collect matching tests
        matched = [test_by_name[tid] for tid in sd_tests if tid in test_by_name]

        if not matched:
            # Suite not executed → show NOT RUN
            html_parts.append(f"""
            <div style="margin:4px 8px;border:1px solid #2a2a3a;border-radius:6px;overflow:hidden">
              <div style="background:#12121e;padding:6px 12px;display:flex;align-items:center;gap:8px">
                <span style="color:{sd_color};font-size:12px;font-weight:bold;text-transform:uppercase">{escape(sd_name)}</span>
                <span style="color:#666;font-size:10px;font-style:italic">{escape(sd_desc)}</span>
                <span style="margin-left:auto;color:#555;font-size:11px;font-weight:bold">NOT RUN</span>
                <span style="color:#444;font-size:10px">{len(sd_tests)} tests | suite not executed</span>
              </div>
            </div>
            """)
            continue

        # Check if all are NOT_RUN placeholders
        not_run_count = sum(1 for t in matched if t.get("not_run"))
        decisive = [t for t in matched if not t.get("informational") and not t.get("not_run")]
        passed = sum(1 for t in decisive if t.get("passed"))
        total = len(decisive)
        scores = [t.get("objective_score", 0) for t in decisive if t.get("objective_score") is not None]
        avg = sum(scores) / len(scores) if scores else 0

        rows = "".join(_test_row(t, sd_color) for t in matched)
        if not_run_count == len(matched):
            status_icon = "NOT RUN"
            status_color = "#555"
        elif passed == total and total > 0:
            status_icon = "PASS"
            status_color = "#00ff88"
        elif total > 0:
            status_icon = "FAIL"
            status_color = "#ff3355"
        else:
            status_icon = "—"
            status_color = "#555"

        html_parts.append(f"""
        <div style="margin:4px 8px;border:1px solid #2a2a3a;border-radius:6px;overflow:hidden">
          <div style="background:#12121e;padding:6px 12px;display:flex;align-items:center;gap:8px;
                      border-bottom:1px solid #2a2a3a">
            <span style="color:{sd_color};font-size:12px;font-weight:bold;text-transform:uppercase">{escape(sd_name)}</span>
            <span style="color:#666;font-size:10px;font-style:italic">{escape(sd_desc)}</span>
            <span style="margin-left:auto;color:{status_color};font-size:11px;font-weight:bold">{status_icon}</span>
            <span style="color:#555;font-size:10px">{passed}/{total} | avg {avg:.1f}</span>
          </div>
          <table style="width:100%">{rows}</table>
        </div>
        """)

    return "".join(html_parts)


def _gate_section(gate: GateResult, executed_suites: list[str]) -> str:
    color = GATE_COLORS.get(gate.gate, "#888")
    name = GATE_NAMES.get(gate.gate, "?")
    icon = GATE_ICONS.get(gate.gate, "?")
    status_color = "#00ff88" if gate.passed else "#ff3355"
    tests = _gate_tests_with_placeholders(gate, executed_suites)
    rows = "".join(_test_row(test, color) for test in tests)

    blocker_html = ""
    if gate.blocker:
        blocker_html = (
            f'<div style="background:#3a1a1a;border:1px solid #ff3355;border-radius:6px;'
            f'padding:8px 12px;margin:8px 0;color:#ff8888;font-size:12px">'
            f'BLOCKER: {escape(gate.blocker)}</div>'
        )

    suite_note = ""
    if gate.gate == GateID.E and "mix_context" not in executed_suites:
        suite_note = (
            '<div style="padding:8px 16px;color:#ffcc00;font-size:11px">'
            'Mix-context premium tests were not executed in this run. They appear as NOT RUN rows below.'
            "</div>"
        )

    # Gate E subdomain sections (Plan A.15)
    subdomain_html = ""
    if gate.gate == GateID.E:
        subdomain_html = _gate_e_subdomains(tests, color)

    return f"""
    <div style="margin:20px 0;border:1px solid #333;border-radius:8px;overflow:hidden">
      <div style="background:#1a1a2a;padding:10px 16px;display:flex;align-items:center;gap:12px;
                  border-bottom:1px solid #333">
        <span style="font-size:20px">{icon}</span>
        <span style="color:{color};font-size:16px;font-weight:bold">Gate {gate.gate.value} — {escape(name)}</span>
        <span style="margin-left:auto;color:{status_color};font-size:14px;font-weight:bold">
          {"PASS" if gate.passed else "FAIL"}</span>
        <span style="color:#666;font-size:11px">{gate.pass_count}/{gate.total_count} tests | avg {gate.score:.1f}/10</span>
      </div>
      {blocker_html}
      {suite_note}
      {subdomain_html}
      <div style="padding:4px 16px 8px;color:#666;font-size:10px">{escape(gate.summary)}</div>
    </div>
    """


def save_html_report_v2(
    output_dir: Path,
    suite_name: str,
    decision: ReleaseDecision,
    calibration: dict,
    metadata: dict,
    test_results: list[dict] | None = None,
    tier: str = "dev",
) -> Path:
    """Generate 6-gate HTML report with path coverage and full result matrix."""
    output_dir.mkdir(parents=True, exist_ok=True)
    ts = datetime.now().strftime("%Y-%m-%d %H:%M:%S")

    all_tests = list(test_results or decision.all_tests())
    decisive_tests = [test for test in all_tests if not test.get("informational")]
    informational_tests = [test for test in all_tests if test.get("informational")]
    total = len(decisive_tests)
    passed = sum(1 for test in decisive_tests if test.get("passed"))
    total_score = sum(test.get("objective_score", 0) for test in decisive_tests)
    max_score = max(1, total * 10)
    executed_suites = [str(suite) for suite in metadata.get("executed_suites", [])]
    ui_executed_suites = [str(suite) for suite in metadata.get("ui_executed_suites", [])]
    ur22_scored_suites = [str(suite) for suite in metadata.get("ur22_scored_suites", [])]

    if tier == "release":
        verdict = decision.verdict
        release_color = "#00ff88" if verdict == "GO" else "#ffaa00" if verdict in ("TIMING UNCHECKED", "INCOMPLETE") else "#ff3355"
        release_bg = "#0a2a0a" if verdict == "GO" else "#2a2a0a" if verdict in ("TIMING UNCHECKED", "INCOMPLETE") else "#2a0a0a"
        release_text = f"RELEASE: {verdict}"
    elif tier == "premium":
        release_color = "#a8f"
        release_bg = "#1a1a2a"
        release_text = "PREMIUM EVALUATION"
    else:
        release_color = "#8af"
        release_bg = "#1a1a2a"
        release_text = "DEVELOPMENT RUN"

    ampels = "".join(
        _gate_ampel(decision.gates[gid]) if gid in decision.gates
        else f'<div style="text-align:center;padding:12px 16px;border:2px solid #444;border-radius:12px;'
             f'background:#1a1a1a;min-width:120px">'
             f'<div id="gate_{gid.value}_score" style="color:#555;font-size:20px">—</div>'
             f'<div style="color:#555;font-size:10px">Gate {gid.value}</div>'
             f'<div style="color:#444;font-size:9px">{escape(GATE_NAMES[gid])}</div>'
             f'<div style="color:#444;font-size:9px">not run</div></div>'
        for gid in GateID
    )

    blockers = decision.blockers
    blocker_label = "Release Blockers" if tier == "release" else "Current Blockers"
    blocker_html = ""
    if blockers:
        items = "".join(f'<li style="color:#ff8888">{escape(blocker)}</li>' for blocker in blockers)
        blocker_html = (
            f'<div style="background:#2a1a1a;border:1px solid #ff3355;border-radius:8px;padding:12px 16px;margin:16px 0">'
            f'<div style="color:#ff3355;font-weight:bold;margin-bottom:6px">{blocker_label}:</div>'
            f'<ul style="margin:0;padding-left:20px">{items}</ul></div>'
        )

    gate_sections = "".join(
        _gate_section(decision.gates[gid], executed_suites)
        for gid in GateID if gid in decision.gates
    )

    if ui_executed_suites:
        ui_state = "RUN" if set(ui_executed_suites) >= set(executed_suites) else "PARTIAL"
        ui_detail = f"{len(ui_executed_suites)}/{max(1, len(executed_suites))} suites replayed via UI"
    else:
        ui_state = "OFF"
        ui_detail = "No UI client was active in this run"

    if metadata.get("ur22_active") and ur22_scored_suites:
        ur22_state = "RUN" if set(ur22_scored_suites) >= set(executed_suites) else "PARTIAL"
        ur22_detail = f"{len(ur22_scored_suites)}/{max(1, len(executed_suites))} suites scored via UR22"
    elif metadata.get("ur22_active"):
        ur22_state = "PARTIAL"
        ur22_detail = "Analog loopback was active, but no per-test UR22 scores were attached"
    else:
        ur22_state = "OFF"
        ur22_detail = "Analog loopback was not active"

    # Detect invalid run conditions
    gate_d = decision.gates.get(GateID.D)
    gate_d_zero = gate_d is not None and gate_d.total_count > 0 and gate_d.pass_count == 0

    path_states = [
        _path_badge("Internal Digital", "RUN", "Objective DSP measurements from engine capture"),
        _path_badge(
            "Via UI",
            ui_state,
            ui_detail,
        ),
        _path_badge(
            "UR22 Analog",
            ur22_state,
            ur22_detail,
        ),
    ]

    result_rows = "".join(_result_matrix_row(test) for test in decisive_tests)
    info_rows = "".join(_informational_row(test) for test in informational_tests)

    # ── All atomic tests — full-width modern layout ──
    # Merge filter + oscillator registries so both suites appear in detail section.
    # Without them the page still opens: its script below reads AGGREGATES.
    AGGREGATES = {}
    try:
        from audio_ears.suites.test_registry import RECORDINGS as _FILTER_RECS, AGGREGATES as _FILTER_AGGS
        RECORDINGS = dict(_FILTER_RECS)
        AGGREGATES = dict(_FILTER_AGGS)
        try:
            from audio_ears.suites.osc_test_registry import RECORDINGS as _OSC_RECS, AGGREGATES as _OSC_AGGS
            RECORDINGS.update(_OSC_RECS)
            AGGREGATES.update(_OSC_AGGS)
        except ImportError:
            pass  # OSC registry not yet available
        # Build lookup for atomic recording scores from test results
        _rec_scores = {}
        for t in all_tests:
            if isinstance(t, dict):
                _rec_scores[t.get("name", "")] = t
        # Build sidebar nav
        nav_items = ""
        for gn, ag in AGGREGATES.items():
            gid2 = gn.replace(" ", "_").replace("-", "_")
            n = len(ag.recordings)
            gate_color = {"hard": "#f55", "quality": "#fa0", "premium": "#a6f", "digital": "#6cf"}.get(ag.gate, "#888")
            nav_items += (
                f'<a href="#grp_header_{gid2}" style="display:block;padding:6px 12px;color:#aaa;text-decoration:none;'
                f'font-size:13px;border-left:3px solid {gate_color};margin-bottom:2px" '
                f'onmouseover="this.style.background=\'#1a2a3a\'" onmouseout="this.style.background=\'none\'">'
                f'{escape(gn)} <span style="color:#556">({n})</span></a>'
            )

        test_section = f'''
<div style="display:flex;margin-top:40px;gap:0">
  <nav style="position:sticky;top:0;width:220px;min-width:220px;height:100vh;overflow-y:auto;background:#0d1117;
              border-right:1px solid #222;padding:12px 0">
    <div style="padding:8px 12px;color:#8af;font-size:14px;font-weight:bold;border-bottom:1px solid #222;margin-bottom:8px">
      Tests ({len(RECORDINGS)})
    </div>
    <a href="#grp_header_gate_a" style="display:block;padding:6px 12px;color:#f88;text-decoration:none;font-size:13px;border-left:3px solid #f55;margin-bottom:2px;font-weight:bold"
       onmouseover="this.style.background=\'#2a1a1a\'" onmouseout="this.style.background=\'none\'">Gate A — CLAP</a>
    {nav_items}
    <a href="#grp_header_gate_f" style="display:block;padding:6px 12px;color:#c8f;text-decoration:none;font-size:13px;border-left:3px solid #a6f;margin-bottom:2px;font-weight:bold;margin-top:8px"
       onmouseover="this.style.background=\'#1a1a2a\'" onmouseout="this.style.background=\'none\'">Gate F — Listening</a>
  </nav>
  <div style="flex:1;padding-left:20px">
    <h2 style="color:#8af;font-size:22px;margin-bottom:16px">Alle {len(RECORDINGS)} Tests</h2>
    <p style="color:#888;font-size:14px;margin-bottom:24px">Klick auf Gruppe zum Auf/Zuklappen.</p>
'''
        for group_name, agg in AGGREGATES.items():
            n_recs = len(agg.recordings)
            group_dur = sum(RECORDINGS[r].expected_dur_s for r in agg.recordings if r in RECORDINGS)
            gid = group_name.replace(" ", "_").replace("-", "_")
            desc = escape(agg.description) if agg.description else ""
            meth = escape(agg.method) if agg.method else ""

            test_section += f'''
<div id="grp_header_{gid}" style="margin-bottom:2px;scroll-margin-top:20px">
  <div onclick="var el=document.getElementById('grp_{gid}');el.style.display=el.style.display==='none'?'':'none'"
       style="background:#1e2a3a;padding:16px 20px;cursor:pointer;border-left:4px solid #4488cc;border-radius:0 8px 8px 0">
    <div style="display:flex;justify-content:space-between;align-items:center">
      <div style="flex:1">
        <span style="color:#6ad;font-size:18px;font-weight:bold">{escape(group_name)}</span>
        <span style="color:#668;font-size:14px;margin-left:12px">{n_recs} Tests | ~{group_dur:.0f}s | {agg.gate}</span>
        <div style="color:#bbb;font-size:14px;margin-top:6px">{desc}</div>
        <div style="color:#7a9;font-size:13px;margin-top:4px">{meth}</div>
      </div>
      <button onclick="event.stopPropagation();runTest('{group_name}','all')"
              style="padding:8px 20px;background:#2a4a6a;border:1px solid #4488cc;border-radius:6px;color:#8cf;cursor:pointer;font-size:14px;white-space:nowrap">
        Alle {n_recs} starten
      </button>
    </div>
  </div>
  <div id="grp_{gid}" style="background:#141a22">
'''
            for rec_name in agg.recordings:
                spec = RECORDINGS.get(rec_name)
                if not spec:
                    continue
                rid = rec_name.replace(" ", "_").replace("-", "_").replace(".", "_")
                rec_desc = escape(spec.description) if spec.description else ""
                rec_scoring = escape(spec.scoring) if spec.scoring else ""
                # Look up actual scores from results
                _rdata = _rec_scores.get(rec_name, {})
                _rint = _rdata.get("internal_score")
                _rur22 = _rdata.get("ur22_score")
                _rui = _rdata.get("ui_score")
                _rscore = _rdata.get("objective_score")
                _rpassed = _rdata.get("passed")
                _rdetail = escape(_rdata.get("detail", "")) if _rdata else ""
                if _rscore is not None:
                    _status_text = "PASS" if _rpassed else "FAIL"
                    _status_color = "#00ff88" if _rpassed else "#ff3355"
                else:
                    _status_text = "---"
                    _status_color = "#556"
                def _score_line(label, val, detail):
                    if val is None:
                        return f'<div style="color:#334;font-size:12px;font-family:monospace">{label:5s} —</div>'
                    c = "#00ff88" if val >= 9 else "#ffcc00" if val >= 7 else "#ff8800" if val >= 5 else "#ff3355"
                    detail_str = f"  {escape(detail)}" if detail else ""
                    return f'<div style="color:{c};font-size:12px;font-family:monospace">{label:5s} {val:.0f}/10{detail_str}</div>'
                _rint_detail = escape(_rdata.get("internal_detail", _rdata.get("detail", ""))) if _rdata else ""
                _rur22_detail = escape(_rdata.get("ur22_detail", "")) if _rdata else ""
                _rui_detail = escape(_rdata.get("ui_detail", "")) if _rdata else ""
                test_section += f'''
    <div id="row_{rid}" style="display:flex;align-items:center;padding:10px 20px 10px 40px;border-bottom:1px solid #1a2030">
      <div id="status_{rid}" style="width:60px;color:{_status_color};font-size:14px;font-weight:bold">{_status_text}</div>
      <div style="flex:1;color:#ccc;font-size:15px">{escape(rec_name)}
        <span style="color:#556;font-size:12px;margin-left:8px">~{spec.expected_dur_s:.0f}s</span>
        <div style="color:#999;font-size:12px;margin-top:2px">{rec_desc}</div>
        <div style="color:#6a8;font-size:11px">{rec_scoring}</div>
      </div>
      <div id="score_{rid}" style="width:420px;padding:4px 8px;background:#0a0f15;border-radius:4px;border:1px solid #1a2030">
        {_score_line("INT:", _rint, _rint_detail)}
        {_score_line("UR22:", _rur22, _rur22_detail)}
        {_score_line("UI:", _rui, _rui_detail)}
      </div>
      <div style="display:flex;gap:4px;margin-left:16px">
        <button onclick="runTest('{rec_name}','all')" style="padding:6px 14px;background:#1a2a3a;border:1px solid #446;border-radius:5px;color:#aac;cursor:pointer;font-size:13px">All</button>
        <button onclick="runTest('{rec_name}','internal')" style="padding:6px 14px;background:#1a2a3a;border:1px solid #446;border-radius:5px;color:#aac;cursor:pointer;font-size:13px">Int</button>
        <button onclick="runTest('{rec_name}','ur22')" style="padding:6px 14px;background:#1a2a3a;border:1px solid #446;border-radius:5px;color:#aac;cursor:pointer;font-size:13px">UR22</button>
        <button onclick="runTest('{rec_name}','ui')" style="padding:6px 14px;background:#1a2a3a;border:1px solid #446;border-radius:5px;color:#aac;cursor:pointer;font-size:13px">UI</button>
      </div>
    </div>
'''
            test_section += '  </div>\n</div>\n'

        # ── Gate A: CLAP Plugin Validierung ──
        test_section += '''
<div id="grp_header_gate_a" style="margin-bottom:2px;margin-top:30px;scroll-margin-top:20px">
  <div style="background:#2a1a1a;padding:16px 20px;border-left:4px solid #f55;border-radius:0 8px 8px 0">
    <div style="display:flex;justify-content:space-between;align-items:center">
      <div style="flex:1">
        <span style="color:#f88;font-size:18px;font-weight:bold">Gate A — CLAP Plugin Validierung</span>
        <div style="color:#bbb;font-size:14px;margin-top:6px">Validiert das CLAP-Plugin ueber Bitwig Studio (clap-validator + Host-Integration)</div>
        <div style="color:#7a9;font-size:13px;margin-top:4px">Bitwig laedt das Plugin, prueft Parameter-Mapping, Audio-Processing, State-Save/Restore</div>
      </div>
      <button onclick="runTest('gate-a-clap','all')"
              style="padding:8px 20px;background:#3a1a1a;border:1px solid #f55;border-radius:6px;color:#faa;cursor:pointer;font-size:14px">
        CLAP Validierung starten
      </button>
    </div>
    <div id="gate_a_result" style="margin-top:8px;color:#556"></div>
  </div>
</div>

<!-- Gate F: Blind Listening Test -->
<div id="grp_header_gate_f" style="margin-bottom:2px;margin-top:8px;scroll-margin-top:20px">
  <div style="background:#1a1a2a;padding:16px 20px;border-left:4px solid #a6f;border-radius:0 8px 8px 0">
    <div style="display:flex;justify-content:space-between;align-items:center">
      <div style="flex:1">
        <span style="color:#c8f;font-size:18px;font-weight:bold">Gate F — Blind Listening Test</span>
        <div style="color:#bbb;font-size:14px;margin-top:6px">Blind A/B Vergleich: aktuelles Build vs Baseline. Du hoerst zwei Versionen ohne zu wissen welche welche ist.</div>
        <div style="color:#7a9;font-size:13px;margin-top:4px">5 Patches (Silky Pad, Ladder Bass, Diode Acid, Comb Pluck, Vocal Stab) je in dry + slow_mod Variante</div>
      </div>
      <button onclick="startListeningTest()"
              style="padding:8px 20px;background:#1a1a3a;border:1px solid #a6f;border-radius:6px;color:#c8f;cursor:pointer;font-size:14px">
        Blindtest starten
      </button>
    </div>
    <div id="listening_panel" style="display:none;margin-top:16px;padding:16px;background:#111;border-radius:8px">
      <div style="display:flex;gap:20px;align-items:center;margin-bottom:12px">
        <div style="flex:1;text-align:center">
          <div style="color:#8af;font-size:16px;margin-bottom:8px">Version A</div>
          <button onclick="playListening('A')" style="padding:12px 30px;background:#1a2a4a;border:2px solid #48c;border-radius:8px;color:#8cf;cursor:pointer;font-size:16px">Play A</button>
        </div>
        <div style="color:#555;font-size:24px">vs</div>
        <div style="flex:1;text-align:center">
          <div style="color:#fa8;font-size:16px;margin-bottom:8px">Version B</div>
          <button onclick="playListening('B')" style="padding:12px 30px;background:#3a2a1a;border:2px solid #c84;border-radius:8px;color:#fc8;cursor:pointer;font-size:16px">Play B</button>
        </div>
      </div>
      <div style="text-align:center;margin-top:12px">
        <span style="color:#888;font-size:14px;margin-right:12px">Welche Version klingt besser?</span>
        <button onclick="voteListening('A')" style="padding:8px 24px;background:#1a2a4a;border:1px solid #48c;border-radius:6px;color:#8cf;cursor:pointer;font-size:14px;margin:4px">A ist besser</button>
        <button onclick="voteListening('same')" style="padding:8px 24px;background:#222;border:1px solid #555;border-radius:6px;color:#aaa;cursor:pointer;font-size:14px;margin:4px">Gleich</button>
        <button onclick="voteListening('B')" style="padding:8px 24px;background:#3a2a1a;border:1px solid #c84;border-radius:6px;color:#fc8;cursor:pointer;font-size:14px;margin:4px">B ist besser</button>
      </div>
      <div id="listening_results" style="margin-top:12px;color:#888;font-size:13px"></div>
    </div>
  </div>
</div>
'''
        test_section += '</div></div>'  # close content + flex container
    except Exception as _reg_err:
        test_section = f'<!-- Registry error: {_reg_err} -->'
    suite_list = ", ".join(executed_suites) if executed_suites else "unspecified"
    # Structured calibration display (Plan A.14)
    cal_display_order = [
        ("sample_rate", "Sample Rate"),
        ("engine_noise_floor_db", "Engine Noise Floor"),
        ("ur22_noise_floor_db", "UR22 Noise Floor above 20 Hz (mean of both sides)"),
        ("ur22_noise_floor_l_db", "UR22 Noise Floor above 20 Hz L"),
        ("ur22_noise_floor_r_db", "UR22 Noise Floor above 20 Hz R"),
        ("noise_floor_l_dbfs", "UR22 Noise Floor L"),
        ("noise_floor_r_dbfs", "UR22 Noise Floor R"),
        ("engine_ref_db", "Engine Reference Level"),
        ("ur22_ref_db", "UR22 Reference Level"),
        ("gain_offset_db", "Gain Offset (global)"),
        ("gain_offset_l_db", "Gain Offset L"),
        ("gain_offset_r_db", "Gain Offset R"),
        ("lr_delta_db", "L/R Delta"),
        ("latency_samples", "UR22 Alignment Offset (samples)"),
        ("latency_samples_l", "UR22 Alignment Offset L (samples)"),
        ("latency_samples_r", "UR22 Alignment Offset R (samples)"),
        ("latency_ms", "UR22 Alignment Offset (ms)"),
        ("latency_delta_samples", "Alignment Delta L/R (samples)"),
        ("peak_headroom_l_db", "Headroom L"),
        ("peak_headroom_r_db", "Headroom R"),
        ("crosstalk_lr_db", "Crosstalk L→R"),
        ("crosstalk_rl_db", "Crosstalk R→L"),
        ("polarity_ok", "Polarity"),
        ("output_knob_position", "Output Knob"),
        ("input_l_knob_position", "Input L Knob"),
        ("input_r_knob_position", "Input R Knob"),
        ("timestamp", "Timestamp"),
    ]
    cal_rows = ""
    shown_keys = set()
    # Map None reasons for fields that require full K3/K5/K6 calibration
    _none_reasons = {
        "peak_headroom_l_db": "K3 not executed",
        "peak_headroom_r_db": "K3 not executed",
        "crosstalk_lr_db": "K6 not executed",
        "crosstalk_rl_db": "K6 not executed",
        "polarity_ok": "K6 not executed",
    }
    for key, label in cal_display_order:
        if key in calibration:
            val = calibration[key]
            if val is None:
                reason = _none_reasons.get(key, "not measured")
                fmt_val = f'<span style="color:#555">N/A</span> <span style="color:#444;font-size:9px">({reason})</span>'
                cal_rows += f'<tr><td style="padding:2px 8px;color:#888">{escape(label)}</td><td style="padding:2px 8px">{fmt_val}</td></tr>'
            else:
                fmt_val = f"{val:.1f} dB" if isinstance(val, float) and "db" in key.lower() else escape(str(val))
                cal_rows += f'<tr><td style="padding:2px 8px;color:#888">{escape(label)}</td><td style="padding:2px 8px">{fmt_val}</td></tr>'
            shown_keys.add(key)
    # Show remaining keys not in display order
    for key, value in calibration.items():
        if key not in shown_keys:
            cal_rows += f'<tr><td style="padding:2px 8px;color:#666">{escape(str(key))}</td><td style="padding:2px 8px;color:#777">{escape(str(value))}</td></tr>'
    # Calibration status
    cal_status = calibration.get("calibration_status", "unknown")
    cal_blocks = calibration.get("calibration_blocks", [])
    cal_stale = calibration.get("stale", False)
    if cal_stale:
        cal_status_color = "#ff3355"
        cal_status_text = "STALE"
    elif "partial" in str(cal_status):
        cal_status_color = "#ffcc00"
        cal_status_text = cal_status
    elif cal_status == "valid":
        cal_status_color = "#00ff88"
        cal_status_text = "valid"
    else:
        cal_status_color = "#888"
        cal_status_text = cal_status
    cal_rows += f'<tr><td style="padding:2px 8px;color:#888">Calibration Status</td><td style="padding:2px 8px;color:{cal_status_color};font-weight:bold">{escape(str(cal_status_text))}</td></tr>'
    if cal_blocks:
        cal_rows += f'<tr><td style="padding:2px 8px;color:#888">Blocks Executed</td><td style="padding:2px 8px">{escape(", ".join(cal_blocks))}</td></tr>'
    meta_rows = "".join(
        f'<tr><td style="padding:2px 8px;color:#888">{escape(str(key))}</td><td style="padding:2px 8px;font-size:11px">{escape(str(value))}</td></tr>'
        for key, value in metadata.items()
    )

    tier_colors = {"dev": "#8af", "premium": "#a8f", "release": "#ff8"}
    tier_label = {"dev": "Development", "premium": "Premium", "release": "Release Candidate"}

    html = f"""<!DOCTYPE html>
<html><head><meta charset="utf-8">
<title>WorldSynth — {escape(suite_name)} ({escape(tier_label.get(tier, tier))})</title>
<style>
  body {{ background:#111;color:#ddd;font-family:'JetBrains Mono','Fira Code',monospace;margin:20px;font-size:13px }}
  h1 {{ color:#e040fb;margin:0 }}
  h2 {{ color:#00ff88;margin:20px 0 10px }}
  table {{ border-collapse:collapse;width:100% }}
  tr:nth-child(even) {{ background:#161616 }}
</style></head><body>

<div style="display:flex;align-items:center;gap:16px;margin-bottom:16px">
  <h1>WorldSynth Quality Report</h1>
  <span style="background:{tier_colors.get(tier, '#888')};color:#111;padding:2px 10px;border-radius:4px;font-size:11px;font-weight:bold">
    {escape(tier_label.get(tier, tier).upper())}</span>
</div>
<div style="color:#888;margin:4px 0">{escape(ts)} | {escape(suite_name)} | suites: {escape(suite_list)} | {total} results | {passed} passed |
  {total_score:.0f}/{max_score} ({total_score/max_score*100:.0f}%) | {len(informational_tests)} informational</div>
<div style="color:#ccc;margin:4px 0;font-size:13px">
  Target &#8805;9: <b style="color:#00ff88">{sum(1 for t in decisive_tests if t.get('target_met', t.get('objective_score',0) >= 9))}</b>/{total} met |
  <b style="color:#ff8800">{sum(1 for t in decisive_tests if t.get('passed') and not t.get('target_met', t.get('objective_score',0) >= 9))}</b> iteration required |
  <b style="color:#ff3355">{sum(1 for t in decisive_tests if not t.get('passed'))}</b> fail
</div>

<div style="background:{release_bg};border:3px solid {release_color};border-radius:12px;padding:16px 24px;margin:16px 0;text-align:center">
  <div style="color:{release_color};font-size:28px;font-weight:bold;letter-spacing:2px">{release_text}</div>
  <div style="color:#888;font-size:11px;margin-top:4px">{sum(1 for g in decision.gates.values() if g.total_count > 0)}/6 gates evaluated | {sum(1 for g in decision.gates.values() if g.passed and g.total_count > 0)}/{sum(1 for g in decision.gates.values() if g.total_count > 0)} passed{' | not release-evaluable' if tier != 'release' else ''}</div>
</div>

<div style="display:flex;gap:12px;flex-wrap:wrap;justify-content:center;margin:16px 0">{ampels}</div>
{blocker_html}

{"" if not (ur22_state == "RUN" and gate_d_zero) else
'<div style="background:#3a1a0a;border:2px solid #ff8800;border-radius:8px;padding:12px 16px;margin:16px 0">'
'<div style="color:#ff8800;font-size:16px;font-weight:bold">RUN PARTIALLY INVALID</div>'
'<div style="color:#ccc;font-size:12px;margin-top:4px">UR22 was active but no signal data was collected. '
'Multi-path comparison is not usable. Only Internal diagnostic scores are reliable.</div></div>'}

<h2>Signal Paths</h2>
<div style="display:flex;gap:12px;flex-wrap:wrap">{''.join(path_states)}</div>

{test_section}

<h2>Digital-only Checks</h2>
<div style="color:#888;font-size:11px;margin-bottom:6px">
  These rows describe idealized internal measurements only. They are useful for diagnostics, but are excluded from release pass/fail scoring.
</div>
<table>
  <tr style="color:#666">
    <td style="padding:4px 8px">Status</td>
    <td style="padding:4px 8px">Test</td>
    <td style="padding:4px 8px">Score</td>
    <td style="padding:4px 8px">Detail</td>
  </tr>
  {info_rows}
</table>

{gate_sections}

<h2 style="color:#ffcc00">Calibration</h2>
<table style="width:auto">{cal_rows}</table>

<h2 style="color:#ffcc00">Run Metadata</h2>
<table style="width:auto">{meta_rows}</table>

<h2 style="color:#ffcc00">Source Policy</h2>
<table style="width:auto">
<tr><td style="color:#999">primary_path</td><td>internal</td></tr>
<tr><td style="color:#999">gate_relevant_paths</td><td>[internal]</td></tr>
<tr><td style="color:#999">ur22_mode</td><td>{'semantic' if tier == 'release' else 'plausibility'}</td></tr>
<tr><td style="color:#999">ui_mode</td><td>{escape(str(metadata.get('ui_mode', 'off' if not metadata.get('via_ui') else 'advisory')))}</td></tr>
<tr><td style="color:#999">repeat_policy</td><td>runs=1, aggregate=median</td></tr>
</table>

<h2 style="color:#ffcc00">UI Transport</h2>
{'<table style="width:auto">'
+ '<tr><td style="color:#999">transport_type</td><td>' + escape(str(metadata.get('transport_type', 'websocket'))) + '</td></tr>'
+ '<tr><td style="color:#999">event_latency_ms</td><td>' + escape(str(metadata.get('event_latency_ms', 'N/A'))) + '</td></tr>'
+ '<tr><td style="color:#999">event_jitter_ms</td><td>' + escape(str(metadata.get('event_jitter_ms', 'N/A'))) + '</td></tr>'
+ '<tr><td style="color:#999">dropped_events</td><td>' + escape(str(metadata.get('dropped_events', 'N/A'))) + '</td></tr>'
+ '<tr><td style="color:#999">out_of_order_events</td><td>' + escape(str(metadata.get('out_of_order_events', 'N/A'))) + '</td></tr>'
+ '</table>' if metadata.get('via_ui') else '<div style="color:#555;font-size:11px">UI was not active in this run.</div>'}

<h2 style="color:#ffcc00">Baseline Registry</h2>
<div style="color:#888;font-size:11px">{'No baselines registered.' if not _load_baseline_count() else f'{_load_baseline_count()} baselines registered'}</div>

<h2 style="color:#ffcc00">Report Versions (v3)</h2>
<table style="width:auto">
<tr><td style="color:#999">tests_catalog_version</td><td>1.0</td></tr>
<tr><td style="color:#999">metrics_catalog_version</td><td>1.0</td></tr>
<tr><td style="color:#999">patch_pack_version</td><td>1.0</td></tr>
<tr><td style="color:#999">manifest_version</td><td>1.0</td></tr>
<tr><td style="color:#999">run_profile_id</td><td>{escape(str(metadata.get('run_profile_id', 'legacy_' + (tier or 'dev'))))}</td></tr>
<tr><td style="color:#999">analyzer_registry_version</td><td>1.0</td></tr>
<tr><td style="color:#999">baseline_registry_version</td><td>1.0</td></tr>
<tr><td style="color:#999">listening_manifest_version</td><td>1.0</td></tr>
<tr><td style="color:#999">calibration_snapshot_id</td><td>{escape(str(calibration.get('timestamp', 'N/A')))}</td></tr>
<tr><td style="color:#999">test_info_source</td><td>{'catalog (tests_catalog.yaml)' if _CATALOG_TEST_INFO else 'hardcoded (TEST_INFO dict)'}</td></tr>
</table>

<div style="margin-top:30px;color:#555;font-size:11px">
  WorldSynth Quality Report v3 | Generated by audio_ears | {escape(ts)}
</div>

<!-- Test Runner Integration -->
<div id="runner-status" style="position:fixed;bottom:0;left:0;right:0;background:#111;border-top:2px solid #444;padding:8px 16px;font-size:12px;display:none;z-index:1000">
  <span id="runner-text" style="color:#8af">Idle</span>
  <button onclick="document.getElementById('runner-status').style.display='none'" style="float:right;background:none;border:none;color:#888;cursor:pointer;font-size:14px">X</button>
</div>

<script>
// `./ear report` opens this page with the token of the runner it started.
const RUNNER_URL = 'http://127.0.0.1:8891';
const RUNNER_TOKEN = new URLSearchParams(location.hash.slice(1)).get('runner') ?? '';
function askRunner(path, params) {{
    return fetch(RUNNER_URL + path + '?' + new URLSearchParams({{ ...params, token: RUNNER_TOKEN }}));
}}

// Gate mapping: which test groups belong to which gate
const GATE_MAP = {{
    'C': {json.dumps([n for n, a in AGGREGATES.items() if a.gate == 'hard'])},
    'E_quality': {json.dumps([n for n, a in AGGREGATES.items() if a.gate == 'quality'])},
    'E_premium': {json.dumps([n for n, a in AGGREGATES.items() if a.gate == 'premium'])},
    'B': {json.dumps([n for n, a in AGGREGATES.items() if a.gate == 'digital'])},
}};

// Track all test results for gate calculation
const _testResults = {{}};
const _prevScores = {{}};

function updateRow(test, score, passed, path, duration) {{
    const rowId = test.replace(/ /g,'_').replace(/-/g,'_').replace(/\\./g,'_');
    const statusEl = document.getElementById('status_' + rowId);
    const scoreEl = document.getElementById('score_' + rowId);
    if (statusEl) {{
        statusEl.textContent = passed ? 'PASS' : 'FAIL';
        statusEl.style.color = passed ? '#00ff88' : '#ff3355';
    }}
    if (scoreEl) {{
        // Save previous score
        const prevKey = rowId + '_' + path;
        const prevScore = _prevScores[prevKey];
        _prevScores[prevKey] = score;
        // Update the specific path score in the 3-bar display
        const color = passed ? '#00ff88' : '#ff3355';
        const bgColor = passed ? '#0a2a0a' : '#2a0a0a';
        // Find or create path score spans
        let container = scoreEl.querySelector('.live-scores');
        if (!container) {{
            container = document.createElement('div');
            container.className = 'live-scores';
            container.style.cssText = 'display:flex;gap:8px;margin-top:4px';
            scoreEl.appendChild(container);
        }}
        // Map path to slot
        const slots = {{'internal': 0, 'ur22': 1, 'ui': 2, 'all': -1}};
        const labels = {{'internal': 'INT', 'ur22': 'UR22', 'ui': 'UI'}};
        if (path === 'all') {{
            // Update all three with same score
            container.innerHTML = ['internal','ur22','ui'].map(p =>
                '<span style="background:' + bgColor + ';border:1px solid ' + color + ';border-radius:4px;padding:2px 8px;font-size:12px">' +
                '<span style="color:#888;font-size:9px">' + labels[p] + '</span> ' +
                '<span style="color:' + color + ';font-weight:bold">' + score + '</span></span>'
            ).join('');
        }} else {{
            // Update just one path
            let span = container.querySelector('[data-path="' + path + '"]');
            if (!span) {{
                span = document.createElement('span');
                span.setAttribute('data-path', path);
                span.style.cssText = 'border-radius:4px;padding:2px 8px;font-size:12px';
                container.appendChild(span);
            }}
            span.style.background = bgColor;
            span.style.border = '1px solid ' + color;
            const prevHtml = prevScore !== undefined ? ' <span style="color:#666;font-size:10px">(vorher ' + prevScore + ')</span>' : '';
            span.innerHTML = '<span style="color:#888;font-size:10px">' + labels[path] + '</span> ' +
                '<span style="color:' + color + ';font-weight:bold;font-size:14px">' + score + '</span>' + prevHtml;
        }}
    }}
}}

function updateGates() {{
    // Recalculate gate scores from collected test results
    function calcGate(testNames) {{
        let scores = [], fails = 0, total = 0;
        testNames.forEach(name => {{
            if (_testResults[name] !== undefined) {{
                total++;
                scores.push(_testResults[name].score);
                if (!_testResults[name].passed) fails++;
            }}
        }});
        if (total === 0) return null;
        const avg = scores.reduce((a,b) => a+b, 0) / scores.length;
        return {{ avg: avg.toFixed(1), total, passed: scores.length - fails, fails, all: testNames.length }};
    }}

    const gates = {{
        'C': calcGate(GATE_MAP['C']),
        'E': calcGate([...GATE_MAP['E_quality'], ...GATE_MAP['E_premium']]),
        'B': calcGate(GATE_MAP['B']),
    }};

    // Update gate ampel elements (if they have IDs)
    ['C', 'E', 'B'].forEach(g => {{
        const el = document.getElementById('gate_' + g + '_score');
        if (el && gates[g]) {{
            const r = gates[g];
            const color = r.fails === 0 ? '#00ff88' : '#ff3355';
            el.innerHTML = '<span style="font-size:20px;font-weight:bold;color:' + color + '">' + r.avg + '</span>' +
                '<span style="color:#888;font-size:11px"> (' + r.passed + '/' + r.total + ' of ' + r.all + ')</span>';
        }}
    }});
}}

async function runTest(test, path) {{
    const bar = document.getElementById('runner-status');
    const txt = document.getElementById('runner-text');
    bar.style.display = 'block';
    txt.style.color = '#ff8';
    txt.textContent = 'Running: ' + test + ' (' + path + ')...';

    // Mark row as running
    const rowId = test.replace(/ /g,'_').replace(/-/g,'_');
    const statusEl = document.getElementById('status_' + rowId);
    if (statusEl) {{ statusEl.textContent = '...'; statusEl.style.color = '#ff8'; }}

    try {{
        const r = await askRunner('/run', {{ test, path }});
        const j = await r.json();
        if (j.error) {{
            txt.style.color = '#f55';
            txt.textContent = 'Error: ' + j.error;
            if (statusEl) {{ statusEl.textContent = 'ERR'; statusEl.style.color = '#f55'; }}
            return;
        }}
        const poll = setInterval(async () => {{
            try {{
                const s = await askRunner('/status');
                const st = await s.json();
                if (!st.running) {{
                    clearInterval(poll);
                    if (st.last_result) {{
                        const output = st.last_result.output || '';
                        const pass = output.includes('PASS');
                        const scoreMatch = output.match(/(\\d+\\.?\\d*)\\/10/);
                        const score = scoreMatch ? parseFloat(scoreMatch[1]) : 0;
                        const dur = st.last_result.duration;
                        txt.style.color = pass ? '#0f8' : '#f55';
                        txt.textContent = test + ': ' + (scoreMatch ? score + '/10 ' : '') + (pass?'PASS':'FAIL') + ' (' + dur.toFixed(1) + 's)';
                        updateRow(test, score, pass, path, dur);
                        _testResults[test] = {{ score, passed: pass }};
                        updateGates();
                    }}
                }} else {{
                    txt.textContent = 'Running: ' + test + ' (' + Math.round(st.elapsed) + 's)...';
                }}
            }} catch(e) {{}}
        }}, 1000);
    }} catch(e) {{
        txt.style.color = '#f55';
        txt.textContent = 'Runner nicht aktiv. Starte: ./ear report';
        if (statusEl) {{ statusEl.textContent = '---'; statusEl.style.color = '#666'; }}
    }}
}}

// Gate F: Blind Listening Test
let _listeningPatch = 0;
const _listeningPatches = ['silky_pad', 'ladder_mono_bass', 'diode_acid_lead', 'comb_pluck', 'vocal_stab'];
const _listeningVotes = [];

function startListeningTest() {{
    const panel = document.getElementById('listening_panel');
    panel.style.display = panel.style.display === 'none' ? 'block' : 'none';
    _listeningPatch = 0;
    _listeningVotes.length = 0;
    document.getElementById('listening_results').textContent =
        'Patch 1/5: ' + _listeningPatches[0] + ' — Hoere beide Versionen und waehle.';
}}

function playListening(version) {{
    // Trigger test runner to render and play the patch
    const patch = _listeningPatches[_listeningPatch];
    askRunner('/run', {{ test: 'listening_' + patch + '_' + version, path: 'internal' }}).then((r) => r.json())
        .then((j) => {{ if (j.error) throw new Error(j.error); }})
        .catch((e) => {{ document.getElementById('listening_results').textContent = patch + ' ' + version + ': ' + e.message; }});
}}

function voteListening(vote) {{
    _listeningVotes.push({{ patch: _listeningPatches[_listeningPatch], vote }});
    _listeningPatch++;
    const el = document.getElementById('listening_results');
    if (_listeningPatch >= _listeningPatches.length) {{
        const aWins = _listeningVotes.filter(v => v.vote === 'A').length;
        const bWins = _listeningVotes.filter(v => v.vote === 'B').length;
        const same = _listeningVotes.filter(v => v.vote === 'same').length;
        el.innerHTML = '<div style="color:#8af;font-size:16px;margin-top:8px">Ergebnis: A=' + aWins + ' | B=' + bWins + ' | Gleich=' + same + '</div>' +
            '<div style="color:#888;margin-top:4px">' + _listeningVotes.map(v => v.patch + ': ' + v.vote).join(' | ') + '</div>';
        // Update Gate F
        const el2 = document.getElementById('gate_F_score');
        if (el2) el2.innerHTML = '<span style="font-size:20px;font-weight:bold;color:#a6f">' + aWins + '/' + _listeningPatches.length + '</span>';
    }} else {{
        el.textContent = 'Patch ' + (_listeningPatch+1) + '/5: ' + _listeningPatches[_listeningPatch] + ' — Hoere beide Versionen und waehle.';
    }}
}}
</script>
</body></html>"""

    path = output_dir / f"{suite_name}_report.html"
    path.write_text(html)
    return path
