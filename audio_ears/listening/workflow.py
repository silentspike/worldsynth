"""Listening workflow helpers for Gate F preparation and ingestion."""
from __future__ import annotations

import json
import os
from datetime import datetime
from pathlib import Path

import numpy as np

from ..core.capture import WAV_DIR, load_capture, load_ur22_segment
from .bs1116 import create_bs1116_session
from .mushra import create_mushra_session


PRIMARY_RECORDINGS = {
    "P1-Smoothness": "sweep_cutoff",
    "P2-BassRetain": "bass_modulated",
    "P6-TopoMorph": "topo_Ladder",
    "P8-VocalQual": "vocal_A",
}

LISTENING_DIR_CANDIDATES = (
    "listening",
    "listening_v2",
    "listening_auto",
)


def _slug(value: str) -> str:
    return "".join(ch.lower() if ch.isalnum() else "_" for ch in value).strip("_")


def _choose_primary_recording(test_name: str, recordings: list[str]) -> str | None:
    if not recordings:
        return None
    preferred = PRIMARY_RECORDINGS.get(test_name)
    if preferred and preferred in recordings:
        return preferred
    return recordings[-1]


def _capture_path(recording_name: str) -> Path | None:
    for suffix in (".f32raw", ".wav", ".raw"):
        candidate = WAV_DIR / f"{recording_name}{suffix}"
        if candidate.exists():
            return candidate
    return None


def _iter_listening_roots(output_dir: Path) -> list[Path]:
    roots: list[Path] = []
    for dirname in LISTENING_DIR_CANDIDATES:
        candidate = output_dir / dirname
        if candidate.is_dir():
            roots.append(candidate)
    for candidate in sorted(output_dir.glob("listening*")):
        if candidate.is_dir() and candidate not in roots:
            roots.append(candidate)
    return roots


def _resolve_listening_root(output_dir: Path) -> Path:
    output_dir.mkdir(parents=True, exist_ok=True)
    for dirname in LISTENING_DIR_CANDIDATES:
        candidate = output_dir / dirname
        if candidate.exists():
            if candidate.is_dir() and os.access(candidate, os.W_OK | os.X_OK):
                return candidate
            continue
        if os.access(output_dir, os.W_OK | os.X_OK):
            return candidate
    raise PermissionError(
        f"No writable listening directory available under {output_dir}"
    )


def _trim_stereo(
    left_a: np.ndarray,
    right_a: np.ndarray,
    left_b: np.ndarray,
    right_b: np.ndarray,
) -> tuple[np.ndarray, np.ndarray, np.ndarray, np.ndarray]:
    n = min(len(left_a), len(right_a), len(left_b), len(right_b))
    return left_a[:n], right_a[:n], left_b[:n], right_b[:n]


def _rms(signal: np.ndarray) -> float:
    return float(np.sqrt(np.mean(np.square(signal)) + 1e-30))


def _match_level(reference: np.ndarray, target: np.ndarray) -> np.ndarray:
    ref_rms = _rms(reference)
    target_rms = _rms(target)
    if ref_rms <= 1e-12 or target_rms <= 1e-12:
        return target
    gain = ref_rms / target_rms
    return np.clip(target * gain, -1.0, 1.0)


def _case_priority(result: dict) -> tuple[int, float, str, str]:
    gate_priority = {
        "premium": 0,
        "rt_safety": 1,
        "quality": 2,
        "hard": 3,
        "analog": 4,
        "listening": 5,
    }
    passed = 1 if result.get("passed", False) else 0
    score = float(result.get("objective_score", 10.0))
    gate_rank = gate_priority.get(str(result.get("gate", "")), 9)
    return (passed, score, gate_rank, str(result.get("name", "")))


def _fft_lowpass(signal: np.ndarray, sr: int, cutoff_hz: float = 3500.0) -> np.ndarray:
    spectrum = np.fft.rfft(signal)
    freqs = np.fft.rfftfreq(len(signal), d=1.0 / sr)
    spectrum[freqs > cutoff_hz] = 0
    filtered = np.fft.irfft(spectrum, n=len(signal))
    peak = max(1.0, float(np.max(np.abs(filtered))))
    return (filtered / peak).astype(np.float32)


def _write_stereo_wav(path: Path, left: np.ndarray, right: np.ndarray, sr: int) -> None:
    import soundfile as sf

    path.parent.mkdir(parents=True, exist_ok=True)
    stereo = np.column_stack([left, right]).astype(np.float32)
    sf.write(str(path), stereo, sr)


def _write_handover_html(package_dir: Path, suite_label: str, cases: list[dict]) -> Path:
    rows = []
    for idx, case in enumerate(cases, start=1):
        rows.append(
            "<tr>"
            f"<td>{idx}</td>"
            f"<td>{case['test_name']}</td>"
            f"<td>{case['suite']}</td>"
            f"<td>{case['score']}</td>"
            f"<td>{case['detail']}</td>"
            f"<td>{Path(case['bs1116_session']).name}</td>"
            f"<td>{Path(case['mushra_session']).name}</td>"
            "</tr>"
        )
    html = f"""<!DOCTYPE html>
<html>
<head>
  <meta charset="utf-8">
  <title>Gate F Handover — {suite_label}</title>
  <style>
    body {{ background:#111; color:#ddd; font-family:'JetBrains Mono','Fira Code',monospace; margin:24px; }}
    h1, h2 {{ color:#ffcc00; }}
    table {{ border-collapse:collapse; width:100%; }}
    td, th {{ border-bottom:1px solid #333; padding:8px; vertical-align:top; text-align:left; }}
    tr:nth-child(even) {{ background:#161616; }}
    code {{ color:#8af; }}
  </style>
</head>
<body>
  <h1>Gate F Handover</h1>
  <p>This package is prepared for blind listening only. Use files in <code>public/</code>; do not inspect <code>private/</code> before rating.</p>
  <h2>Workflow</h2>
  <ol>
    <li>Open the session JSON files from <code>public/</code>.</li>
    <li>Listen to the matching WAVs in <code>audio/</code>.</li>
    <li>Write your responses into the JSON files and keep them in place.</li>
    <li>Rerun <code>python3 -m audio_ears --tier release</code> to ingest the results.</li>
  </ol>
  <h2>Cases</h2>
  <table>
    <tr><th>#</th><th>Test</th><th>Suite</th><th>Score</th><th>Detail</th><th>BS.1116</th><th>MUSHRA</th></tr>
    {''.join(rows)}
  </table>
</body>
</html>"""
    path = package_dir / "handover.html"
    path.write_text(html)
    return path


def prepare_listening_package(
    output_dir: Path,
    suite_label: str,
    test_results: list[dict],
    suite_recording_maps: dict[str, dict[str, list[str]]],
    calibration: dict,
    listener_id: str = "listener_01",
    max_cases: int | None = None,
) -> dict:
    """Export current decisive problem cases as blind-listening packages."""
    timestamp = datetime.now().strftime("%Y%m%d_%H%M%S")
    listening_root = _resolve_listening_root(output_dir)
    package_dir = listening_root / f"{suite_label}_{timestamp}"
    audio_dir = package_dir / "audio"
    public_dir = package_dir / "public"
    private_dir = package_dir / "private"
    package_dir.mkdir(parents=True, exist_ok=True)
    public_dir.mkdir(parents=True, exist_ok=True)
    private_dir.mkdir(parents=True, exist_ok=True)
    cases = []

    candidates = sorted(
        [
            result for result in test_results
            if not result.get("informational") and result.get("objective_score", 10) < 9
        ],
        key=_case_priority,
    )

    for result in candidates:
        suite_name = str(result.get("suite", ""))
        recordings = suite_recording_maps.get(suite_name, {}).get(result.get("name", ""), [])
        recording_name = _choose_primary_recording(result.get("name", ""), recordings)
        if not recording_name:
            continue

        capture_path = _capture_path(recording_name)
        if capture_path is None:
            continue
        digital_left, digital_right, sr = load_capture(capture_path)
        analog_segment = load_ur22_segment(recording_name, sr)
        if analog_segment is None:
            continue
        analog_left, analog_right, _ = analog_segment
        digital_left, digital_right, analog_left, analog_right = _trim_stereo(
            digital_left,
            digital_right,
            analog_left,
            analog_right,
        )
        if len(digital_left) < sr // 2:
            continue

        ref_mono = (digital_left + digital_right) * 0.5
        analog_mono = (analog_left + analog_right) * 0.5
        matched_mono = _match_level(ref_mono, analog_mono)
        gain = _rms(matched_mono) / max(_rms(analog_mono), 1e-12)
        analog_left = np.clip(analog_left * gain, -1.0, 1.0)
        analog_right = np.clip(analog_right * gain, -1.0, 1.0)
        anchor_left = _fft_lowpass(digital_left, sr)
        anchor_right = _fft_lowpass(digital_right, sr)

        case_slug = _slug(f"{result['name']}_{recording_name}")
        ref_path = audio_dir / f"{case_slug}_reference.wav"
        analog_path = audio_dir / f"{case_slug}_analog.wav"
        anchor_path = audio_dir / f"{case_slug}_anchor.wav"
        _write_stereo_wav(ref_path, digital_left, digital_right, sr)
        _write_stereo_wav(analog_path, analog_left, analog_right, sr)
        _write_stereo_wav(anchor_path, anchor_left, anchor_right, sr)

        bs1116 = create_bs1116_session(str(ref_path), {"analog_path": str(analog_path)}, listener_id=listener_id)
        bs1116_path = bs1116.save(public_dir)
        (private_dir / f"{bs1116_path.stem}_manifest.json").write_text(json.dumps({
            "type": "BS.1116",
            "case_name": result["name"],
            "recording_name": recording_name,
            "suite": suite_name,
            "session_path": str(bs1116_path),
            "reference_path": str(ref_path),
            "test_path": str(analog_path),
            "hidden_ref_is_a": bs1116.trials[0].hidden_ref_is_a,
            "threshold_0_to_10": 8.5,
        }, indent=2))

        mushra = create_mushra_session(
            str(ref_path),
            {"analog_path": str(analog_path)},
            str(anchor_path),
            listener_id=listener_id,
        )
        mushra_path = mushra.save(public_dir)
        test_labels = [label for label, path in mushra.trials[0].conditions.items() if path == str(analog_path)]
        (private_dir / f"{mushra_path.stem}_manifest.json").write_text(json.dumps({
            "type": "MUSHRA/BS.1534",
            "case_name": result["name"],
            "recording_name": recording_name,
            "suite": suite_name,
            "session_path": str(mushra_path),
            "reference_path": str(ref_path),
            "anchor_path": str(anchor_path),
            "test_path": str(analog_path),
            "test_labels": test_labels,
            "hidden_ref_label": mushra.trials[0].hidden_ref_label,
            "anchor_label": mushra.trials[0].anchor_label,
            "threshold_0_to_10": 8.5,
        }, indent=2))

        cases.append({
            "test_name": result["name"],
            "recording_name": recording_name,
            "score": result.get("objective_score"),
            "suite": suite_name,
            "detail": result.get("detail", ""),
            "internal_score": result.get("internal_score", result.get("objective_score")),
            "ui_score": result.get("ui_score"),
            "ur22_score": result.get("ur22_score"),
            "reference": str(ref_path),
            "analog": str(analog_path),
            "anchor": str(anchor_path),
            "bs1116_session": str(bs1116_path),
            "mushra_session": str(mushra_path),
        })
        if max_cases is not None and len(cases) >= max_cases:
            break

    (package_dir / "README.md").write_text(
        "\n".join([
            "# Listening Package",
            "",
            "Use the files in `public/` for the actual blind listening pass.",
            "Do not inspect `private/` before rating; it contains the answer key for Gate F ingestion.",
            "",
            "Workflow:",
            "1. Open the WAVs in `audio/` in your listening environment.",
            "2. Open `handover.html` for a case overview and session file names.",
            "3. Complete the JSON sessions in `public/` by adding `responses` entries.",
            "4. Keep the files in place and rerun `python3 -m audio_ears --tier release`.",
            "",
            "Scoring targets:",
            "- BS.1116: rate the analog-path item on the 1.0-5.0 scale.",
            "- MUSHRA: rate the analog-path item on the 0-100 scale.",
            "- Gate F expects a median-equivalent score >= 8.5/10.",
            "",
            f"Generated cases: {len(cases)}",
            f"Calibration gain_offset_db: {calibration.get('gain_offset_db', 'n/a')}",
        ]),
    )
    handover_html = _write_handover_html(package_dir, suite_label, cases)
    (package_dir / "index.json").write_text(json.dumps({
        "suite": suite_label,
        "listener_id": listener_id,
        "generated_at": datetime.now().isoformat(),
        "case_count": len(cases),
        "handover_html": str(handover_html),
        "cases": cases,
    }, indent=2))
    return {
        "package_dir": str(package_dir),
        "case_count": len(cases),
        "handover_html": str(handover_html),
        "cases": cases,
    }


def _score_bs1116_response(response: dict, hidden_ref_is_a: bool) -> float | None:
    test_grade = response.get("grade_b") if hidden_ref_is_a else response.get("grade_a")
    if test_grade is None:
        return None
    return max(0.0, min(10.0, ((float(test_grade) - 1.0) / 4.0) * 10.0))


def _evaluate_bs1116(manifest: dict, session_data: dict) -> dict | None:
    responses = session_data.get("responses", [])
    if not responses:
        return None
    scores = [
        score for score in (
            _score_bs1116_response(response, bool(manifest.get("hidden_ref_is_a")))
            for response in responses
        )
        if score is not None
    ]
    if not scores:
        return None
    avg_score = float(np.mean(scores))
    return {
        "name": f"F-BS1116-{manifest['case_name']}",
        "objective_score": round(avg_score, 1),
        "passed": avg_score >= float(manifest.get("threshold_0_to_10", 8.5)),
        "gate": "listening",
        "detail": (
            f"{manifest['recording_name']} analog-path rating {avg_score:.1f}/10 "
            f"from {len(scores)} response(s)"
        ),
        "suite": "listening",
    }


def _evaluate_mushra(manifest: dict, session_data: dict) -> dict | None:
    responses = session_data.get("responses", [])
    test_labels = list(manifest.get("test_labels", []))
    if not responses or not test_labels:
        return None
    scores = []
    for response in responses:
        response_scores = response.get("scores", {})
        values = [float(response_scores[label]) for label in test_labels if label in response_scores]
        if values:
            scores.append(float(np.mean(values)) / 10.0)
    if not scores:
        return None
    avg_score = float(np.mean(scores))
    return {
        "name": f"F-MUSHRA-{manifest['case_name']}",
        "objective_score": round(avg_score, 1),
        "passed": avg_score >= float(manifest.get("threshold_0_to_10", 8.5)),
        "gate": "listening",
        "detail": (
            f"{manifest['recording_name']} analog-path rating {avg_score:.1f}/10 "
            f"from {len(scores)} response(s)"
        ),
        "suite": "listening",
    }


def load_completed_listening_results(output_dir: Path) -> list[dict]:
    """Load completed public listening sessions using their private manifests."""
    listening_roots = _iter_listening_roots(output_dir)
    if not listening_roots:
        return []

    results = []
    for listening_root in listening_roots:
        for manifest_path in sorted(listening_root.glob("**/private/*_manifest.json")):
            manifest = json.loads(manifest_path.read_text())
            session_path = Path(manifest.get("session_path", ""))
            if not session_path.exists():
                continue
            session_data = json.loads(session_path.read_text())
            result = None
            if manifest.get("type") == "BS.1116":
                result = _evaluate_bs1116(manifest, session_data)
            elif manifest.get("type") == "MUSHRA/BS.1534":
                result = _evaluate_mushra(manifest, session_data)
            if result is not None:
                results.append(result)
    return results
