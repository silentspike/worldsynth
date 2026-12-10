"""WorldSynth QA System v3 — Artifact Retention Policy.

Manages cleanup of test artifacts (raw recordings, reports, calibration data)
based on tier-specific retention rules from the plan (A.16).

Rules:
  dev:     keep_raw=7 days,  keep_reports=30 days
  review:  keep_raw=30 days, keep_reports=180 days
  release: keep_raw=365 days, keep_reports=3650 days (10 years)
  calibration_artifacts: ALWAYS keep (audit trail)
"""
from __future__ import annotations

import time
from pathlib import Path


# Retention policy (days)
RETENTION_POLICY = {
    "dev": {
        "keep_raw_days": 7,
        "keep_reports_days": 30,
    },
    "review": {
        "keep_raw_days": 30,
        "keep_reports_days": 180,
    },
    "release": {
        "keep_raw_days": 365,
        "keep_reports_days": 3650,  # 10 years
    },
}

# Calibration artifacts are NEVER deleted
CALIBRATION_PATTERNS = [
    "cal_*.f32raw", "cal_*.ur22", "cal_*.raw", "cal_*.cap",
    "calibration.json", "cal_*.run_id",
]


def get_retention_days(tier: str, artifact_type: str) -> int | None:
    """Get retention days for a tier and artifact type.

    Returns None for calibration artifacts (never delete).
    """
    policy = RETENTION_POLICY.get(tier, RETENTION_POLICY["dev"])
    if artifact_type == "calibration":
        return None  # never delete
    elif artifact_type == "raw":
        return policy["keep_raw_days"]
    elif artifact_type == "report":
        return policy["keep_reports_days"]
    return policy["keep_raw_days"]


def is_calibration_artifact(path: Path) -> bool:
    """Check if a file is a calibration artifact (never delete)."""
    name = path.name.lower()
    return (
        name.startswith("cal_")
        or name == "calibration.json"
        or "calibration" in name
    )


def find_expired_artifacts(
    directory: Path,
    tier: str,
    artifact_type: str = "raw",
) -> list[Path]:
    """Find artifacts that exceed their retention period.

    Args:
        directory: Directory to scan
        tier: Run tier (dev/review/release)
        artifact_type: "raw" or "report"

    Returns:
        List of expired file paths (calibration artifacts excluded)
    """
    retention_days = get_retention_days(tier, artifact_type)
    if retention_days is None:
        return []  # never expires

    cutoff = time.time() - (retention_days * 86400)
    expired = []

    if not directory.exists():
        return []

    for f in directory.iterdir():
        if not f.is_file():
            continue
        if is_calibration_artifact(f):
            continue  # NEVER delete calibration artifacts
        if f.stat().st_mtime < cutoff:
            expired.append(f)

    return expired


def cleanup_artifacts(
    directory: Path,
    tier: str,
    artifact_type: str = "raw",
    dry_run: bool = True,
) -> list[Path]:
    """Remove expired artifacts.

    Args:
        directory: Directory to clean
        tier: Run tier
        artifact_type: "raw" or "report"
        dry_run: If True, only list files without deleting

    Returns:
        List of removed (or would-be-removed) files
    """
    expired = find_expired_artifacts(directory, tier, artifact_type)

    if not dry_run:
        for f in expired:
            f.unlink()

    return expired
