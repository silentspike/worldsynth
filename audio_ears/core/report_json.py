"""JSON report — machine-readable for CI/regression/diff."""
import json
from datetime import datetime
from pathlib import Path
from typing import Any


def _normalize_json_value(value: Any) -> Any:
    """Convert numpy/path-like values into stable plain JSON types."""
    if value is None or isinstance(value, (str, int, float, bool)):
        return value
    if isinstance(value, Path):
        return str(value)
    if isinstance(value, dict):
        return {str(key): _normalize_json_value(item) for key, item in value.items()}
    if isinstance(value, (list, tuple, set)):
        return [_normalize_json_value(item) for item in value]
    if hasattr(value, "item"):
        try:
            return _normalize_json_value(value.item())
        except Exception:
            pass
    return str(value)


def save_json_report(
    output_dir: Path,
    suite_name: str,
    calibration: dict,
    metadata: dict,
    test_results: list[dict],
    timelines: list[dict],
    decision: Any | None = None,
) -> Path:
    """Save full JSON report for CI regression."""
    output_dir.mkdir(parents=True, exist_ok=True)
    normalized_results = _normalize_json_value(test_results)
    normalized_timelines = _normalize_json_value(timelines)
    normalized_calibration = _normalize_json_value(calibration)
    normalized_metadata = _normalize_json_value(metadata)

    # Per-test metrics
    for result in normalized_results:
        test_name = result.get("name", "unknown")
        metrics_path = output_dir / f"{test_name}_metrics.json"
        metrics_path.write_text(json.dumps(result, indent=2))

    # Per-test timelines
    for tl in normalized_timelines:
        tl_path = output_dir / f"{tl.get('test', 'unknown')}_timeline.json"
        tl_path.write_text(json.dumps(tl, indent=2))

    # Summary
    decisive_results = [r for r in normalized_results if not r.get("informational")]
    informational_results = [r for r in normalized_results if r.get("informational")]
    # Compared with nothing: neither passed nor failed, and no score to average.
    unchecked = [r for r in decisive_results if r.get("not_checked")]
    decisive_results = [r for r in decisive_results if not r.get("not_checked")]
    total_tests = len(decisive_results)
    passed = sum(1 for r in decisive_results if r.get("passed", False))
    obj_scores = [r["objective_score"] for r in decisive_results if "objective_score" in r]
    avg_obj = sum(obj_scores) / max(1, len(obj_scores))

    summary = {
        "suite": suite_name,
        "timestamp": datetime.now().isoformat(),
        "calibration": normalized_calibration,
        "metadata": normalized_metadata,
        "total_tests": total_tests,
        "passed": passed,
        "failed": total_tests - passed,
        "not_checked": len(unchecked),
        "informational": len(informational_results),
        "average_objective_score": round(avg_obj, 2),
        "tests": [
            {
                "name": r.get("name"),
                "passed": r.get("passed"),
                "objective_score": r.get("objective_score"),
                "internal_score": r.get("internal_score"),
                "internal_detail": r.get("internal_detail"),
                "ur22_score": r.get("ur22_score"),
                "ur22_detail": r.get("ur22_detail"),
                "ui_score": r.get("ui_score"),
                "ui_detail": r.get("ui_detail"),
                "informational": r.get("informational", False),
                "not_checked": r.get("not_checked"),
                "profile_match_pct": r.get("profile_match_pct"),
                "engine_rms_db": r.get("engine_rms_db"),
                "ur22_rms_db": r.get("ur22_rms_db"),
            }
            for r in normalized_results
        ],
        "results": normalized_results,
        "timelines": normalized_timelines,
    }
    if decision is not None:
        summary["release_allowed"] = decision.release_allowed
        summary["verdict"] = decision.verdict  # GO, NO-GO, INCOMPLETE (a test not checked) or TIMING UNCHECKED (desktop)
        summary["blockers"] = decision.blockers
        summary["gates"] = {
            gate_id.value: {
                "passed": gate.passed,
                "summary": gate.summary,
                "blocker": gate.blocker,
                "pass_count": gate.pass_count,
                "total_count": gate.total_count,
                "score": round(gate.score, 2),
            }
            for gate_id, gate in decision.gates.items()
        }
    summary = _normalize_json_value(summary)

    summary_path = output_dir / f"{suite_name}_summary.json"
    summary_path.write_text(json.dumps(summary, indent=2))
    return summary_path
