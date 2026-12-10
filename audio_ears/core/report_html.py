"""HTML report — butterfly layout (Engine left, UR22 right), SVG charts, audio players."""
import base64
import json
from datetime import datetime
from pathlib import Path
from typing import Any

import numpy as np


def _svg_gauge(score: float, max_score: float = 10, size: int = 60) -> str:
    """SVG circular gauge for a score."""
    pct = min(1, max(0, score / max_score))
    r = size // 2 - 4
    cx, cy = size // 2, size // 2
    circumference = 2 * 3.14159 * r
    dash = circumference * pct
    gap = circumference - dash
    color = "#00ff88" if pct >= 0.9 else "#ffcc00" if pct >= 0.7 else "#ff8800" if pct >= 0.5 else "#ff3355"
    return (
        f'<svg width="{size}" height="{size}" viewBox="0 0 {size} {size}">'
        f'<circle cx="{cx}" cy="{cy}" r="{r}" fill="none" stroke="#333" stroke-width="4"/>'
        f'<circle cx="{cx}" cy="{cy}" r="{r}" fill="none" stroke="{color}" stroke-width="4" '
        f'stroke-dasharray="{dash:.1f} {gap:.1f}" stroke-linecap="round" '
        f'transform="rotate(-90 {cx} {cy})"/>'
        f'<text x="{cx}" y="{cy+4}" text-anchor="middle" fill="{color}" '
        f'font-size="14" font-weight="bold">{score:.1f}</text></svg>'
    )


def _svg_butterfly_bar(engine_score: float, ur22_score: float, max_val: float = 10, width: int = 500,
                       internal_score: float | None = None) -> str:
    """SVG 3-tier bar: Internal ◄ Engine | UR22 ► Analog."""
    third = width // 3
    e_pct = min(1, max(0, engine_score / max_val))
    u_pct = min(1, max(0, ur22_score / max_val))
    i_pct = min(1, max(0, (internal_score or 0) / max_val))

    i_color = "#00bcd4"  # cyan = internal/digital
    e_color = "#e040fb"  # purple = engine via UI
    u_color = "#ff8800"  # orange = UR22 analog

    # Three segments: [Internal] [Engine/UI] [UR22]
    i_w = int(i_pct * (third - 10))
    e_w = int(e_pct * (third - 10))
    u_w = int(u_pct * (third - 10))

    i_label = f'{internal_score:.1f}' if internal_score is not None else 'N/A'
    u_label = f'{ur22_score:.1f}' if ur22_score >= 0 else 'N/A'

    return (
        f'<svg width="{width}" height="24" viewBox="0 0 {width} 24">'
        # Internal bar
        f'<rect x="5" y="4" width="{i_w}" height="16" fill="{i_color}" rx="3"/>'
        f'<text x="{third//2}" y="17" text-anchor="middle" fill="#aaa" font-size="9">{i_label}</text>'
        # Engine/UI bar
        f'<rect x="{third+5}" y="4" width="{e_w}" height="16" fill="{e_color}" rx="3"/>'
        f'<text x="{third + third//2}" y="17" text-anchor="middle" fill="#ccc" font-size="9">{engine_score:.1f}</text>'
        # UR22 bar
        f'<rect x="{2*third+5}" y="4" width="{u_w}" height="16" fill="{u_color}" rx="3"/>'
        f'<text x="{2*third + third//2}" y="17" text-anchor="middle" fill="#aaa" font-size="9">{u_label}</text>'
        f'</svg>'
    )


def _svg_waveform(signal: np.ndarray, width: int = 700, height: int = 60, color: str = "#00ff88") -> str:
    """SVG waveform visualization."""
    n = min(len(signal), width * 2)
    if n < 2:
        return f'<svg width="{width}" height="{height}"></svg>'
    # Downsample
    indices = np.linspace(0, len(signal) - 1, n, dtype=int)
    samples = signal[indices]
    peak = np.max(np.abs(samples)) or 1
    mid = height // 2
    points = []
    for i, s in enumerate(samples):
        x = i * width / n
        y = mid - (s / peak) * (mid - 2)
        points.append(f"{x:.1f},{y:.1f}")
    path = " ".join(points)
    return (
        f'<svg width="{width}" height="{height}" viewBox="0 0 {width} {height}">'
        f'<line x1="0" y1="{mid}" x2="{width}" y2="{mid}" stroke="#333" stroke-width="0.5"/>'
        f'<polyline points="{path}" fill="none" stroke="{color}" stroke-width="1"/>'
        f'</svg>'
    )


def save_html_report(
    output_dir: Path,
    suite_name: str,
    calibration: dict,
    metadata: dict,
    test_results: list[dict],
    waveforms: dict[str, np.ndarray] | None = None,
) -> Path:
    """Generate butterfly HTML report."""
    output_dir.mkdir(parents=True, exist_ok=True)
    ts = datetime.now().strftime("%Y-%m-%d %H:%M:%S")

    total = len(test_results)
    passed = sum(1 for r in test_results if r.get("passed"))

    # 3-Gate scoring
    # Material of a test has no score of its own (objective_score None): listed, not counted.
    scored = [r for r in test_results if r.get("objective_score", 0) is not None]
    hard = [r for r in scored if r.get("gate") == "hard"]
    quality = [r for r in scored if r.get("gate") == "quality"]
    taste = [r for r in scored if r.get("gate") == "taste"]
    digital = [r for r in test_results if r.get("gate") == "digital"]
    hard_pass = sum(1 for r in hard if r.get("passed"))
    hard_ok = hard_pass == len(hard)
    total_w = sum(r.get("weight", 0) for r in quality)
    quality_score = sum(r.get("objective_score", 0) * r.get("weight", 0) for r in quality) / max(0.01, total_w) if quality else 0
    quality_ok = quality_score >= 8.5
    taste = [r for r in scored if r.get("gate") == "taste"]
    premium = [r for r in scored if r.get("gate") == "premium"]
    taste_scores = [r.get("objective_score", 0) for r in taste]
    taste_avg = sum(taste_scores) / max(1, len(taste_scores)) if taste else 0
    taste_ok = all(r.get("passed") for r in taste) if taste else True
    prem_scores = [r.get("objective_score", 0) for r in premium]
    prem_avg = sum(prem_scores) / max(1, len(prem_scores)) if premium else 0
    prem_ok = all(r.get("passed") for r in premium) if premium else True

    # Build HTML
    rows = []
    for r in test_results:
        name = r.get("name", "?")
        e_score = r.get("engine_score", r.get("objective_score", 0))
        u_score = r.get("ur22_score", 0)
        status = "PASS" if r.get("passed") else "FAIL"
        s_color = "#00ff88" if r.get("passed") else "#ff3355"
        detail = r.get("detail", "")
        caveat = r.get("caveat")
        ur22_detail = r.get("ur22_detail", "")

        # 3-tier scores
        i_score = r.get("internal_score", e_score)  # internal defaults to engine score
        if u_score < 0:
            ur22_label = '<span style="color:#666">N/A</span>'
            butterfly = _svg_butterfly_bar(e_score, 0, internal_score=i_score)
        else:
            ur22_label = f'{u_score:.0f}'
            butterfly = _svg_butterfly_bar(e_score, max(0, u_score), internal_score=i_score)

        # Gate badge
        gate = r.get("gate", "")
        gate_html = ""
        if gate == "hard":
            gate_html = ' <span style="background:#224;color:#8af;padding:1px 4px;border-radius:3px;font-size:9px">HARD</span>'
        elif gate == "quality":
            w = r.get("weight", 0)
            gate_html = f' <span style="background:#243;color:#8f8;padding:1px 4px;border-radius:3px;font-size:9px">Q {w:.0%}</span>'
        elif gate == "taste":
            gate_html = ' <span style="background:#432;color:#fa8;padding:1px 4px;border-radius:3px;font-size:9px">TASTE</span>'
        elif gate == "premium":
            gate_html = ' <span style="background:#423;color:#f8a;padding:1px 4px;border-radius:3px;font-size:9px">PREMIUM</span>'
        elif caveat == "digital":
            gate_html = ' <span style="background:#553;color:#ff8;padding:1px 4px;border-radius:3px;font-size:9px">DIGITAL</span>'

        rows.append(
            f'<tr>'
            f'<td style="padding:4px 8px;color:{s_color};font-weight:bold">{status}</td>'
            f'<td style="padding:4px 8px">{name}{gate_html}</td>'
            f'<td style="padding:4px 8px">{butterfly}</td>'
            f'<td style="padding:4px 8px;font-size:11px;color:#999">{detail}</td>'
            f'<td style="padding:4px 8px;font-size:11px;color:#888">{ur22_detail}</td>'
            f'</tr>'
        )

    # Waveform section
    waveform_html = ""
    if waveforms:
        waveform_html = '<h2 style="color:#e040fb;margin-top:30px">Waveforms</h2>'
        for name, sig in list(waveforms.items())[:20]:
            svg = _svg_waveform(sig[:min(len(sig), 4000)], color="#e040fb" if "engine" in name else "#ff8800")
            waveform_html += f'<div style="margin:8px 0"><span style="color:#888;font-size:11px">{name}</span><br/>{svg}</div>'

    # Calibration table
    cal_rows = "".join(
        f'<tr><td style="padding:2px 8px;color:#888">{k}</td><td style="padding:2px 8px">{v}</td></tr>'
        for k, v in calibration.items()
    )

    # Metadata table
    meta_rows = "".join(
        f'<tr><td style="padding:2px 8px;color:#888">{k}</td><td style="padding:2px 8px;font-size:11px">{v}</td></tr>'
        for k, v in metadata.items()
    )

    html = f"""<!DOCTYPE html>
<html><head><meta charset="utf-8">
<title>audio_ears v2 — {suite_name}</title>
<style>
  body {{ background:#111;color:#ddd;font-family:'JetBrains Mono',monospace;margin:20px;font-size:13px }}
  h1 {{ color:#e040fb;margin:0 }}
  h2 {{ color:#00ff88;margin:20px 0 10px }}
  table {{ border-collapse:collapse;width:100% }}
  tr:nth-child(even) {{ background:#1a1a1a }}
  .legend {{ display:flex;gap:20px;margin:10px 0;font-size:12px }}
  .legend span {{ display:inline-flex;align-items:center;gap:4px }}
  .dot {{ width:10px;height:10px;border-radius:50%;display:inline-block }}
</style></head><body>
<h1>audio_ears v2 — {suite_name}</h1>
<div style="color:#888;margin:4px 0">{ts} | {total} tests | {passed} passed</div>
<div style="display:flex;gap:20px;margin:10px 0">
  <div style="padding:8px 16px;border:2px solid {'#00ff88' if hard_ok else '#ff3355'};border-radius:8px">
    <div style="color:#888;font-size:10px">HARD GATE</div>
    <div style="color:{'#00ff88' if hard_ok else '#ff3355'};font-size:18px;font-weight:bold">{'PASS' if hard_ok else 'FAIL'}</div>
    <div style="color:#888;font-size:10px">{hard_pass}/{len(hard)} tests</div>
  </div>
  <div style="padding:8px 16px;border:2px solid {'#00ff88' if quality_ok else '#ff8800'};border-radius:8px">
    <div style="color:#888;font-size:10px">QUALITY GATE</div>
    <div style="color:{'#00ff88' if quality_ok else '#ff8800'};font-size:18px;font-weight:bold">{quality_score:.1f}/10</div>
    <div style="color:#888;font-size:10px">min 8.5 | {len(quality)} tests weighted</div>
  </div>
  {'<div style="padding:8px 16px;border:2px solid ' + ('#00ff88' if taste_ok else '#ff8800') + ';border-radius:8px"><div style="color:#888;font-size:10px">TASTE GATE</div><div style="color:' + ('#00ff88' if taste_ok else '#ff8800') + ';font-size:18px;font-weight:bold">' + (f'{taste_avg:.1f}/10' if taste else 'N/A') + '</div><div style="color:#888;font-size:10px">' + str(len(taste)) + ' patches | baseline</div></div>' if taste else ''}
  {'<div style="padding:8px 16px;border:2px solid ' + ('#00ff88' if prem_ok else '#ff8800') + ';border-radius:8px"><div style="color:#888;font-size:10px">PREMIUM</div><div style="color:' + ('#00ff88' if prem_ok else '#ff8800') + ';font-size:18px;font-weight:bold">' + f'{prem_avg:.1f}/10' + '</div><div style="color:#888;font-size:10px">' + str(len(premium)) + ' musical quality</div></div>' if premium else ''}
  <div style="padding:8px 16px;border:1px solid #555;border-radius:8px">
    <div style="color:#888;font-size:10px">DIGITAL</div>
    <div style="color:#888;font-size:18px">{len(digital)} tests</div>
    <div style="color:#666;font-size:10px">informational only</div>
  </div>
</div>
<div class="legend">
  <span><span class="dot" style="background:#00bcd4"></span> Internal (raw WS, pure DSP)</span>
  <span><span class="dot" style="background:#e040fb"></span> Via UI (dual-send, cursor)</span>
  <span><span class="dot" style="background:#ff8800"></span> UR22 (analog loopback)</span>
</div>

<h2>3-Tier Scores — Internal | UI | UR22</h2>
<table>
<tr style="color:#666"><td>Status</td><td>Test</td><td>Internal | Via UI | UR22</td><td>Details</td><td>UR22</td></tr>
{"".join(rows)}
</table>

{waveform_html}

<h2 style="color:#ffcc00">Calibration</h2>
<table style="width:auto">{cal_rows}</table>

<h2 style="color:#ffcc00">Run Metadata</h2>
<table style="width:auto">{meta_rows}</table>

<div style="margin-top:30px;color:#555;font-size:11px">
  Generated by audio_ears v2.0.0 | Perceptual scores are heuristic target-profile matches, not absolute quality proofs.
</div>
</body></html>"""

    path = output_dir / f"{suite_name}_report.html"
    path.write_text(html)
    return path
