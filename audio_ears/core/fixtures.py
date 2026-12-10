"""Fixture/preset loader — YAML-based test setups."""
import yaml
from pathlib import Path
from typing import Any


DATA_DIR = Path(__file__).parent.parent / "data"


def load_fixture(name: str = "worldsynth") -> dict[str, Any]:
    """Load a fixture definition from data/fixtures.yaml."""
    path = DATA_DIR / "fixtures.yaml"
    if not path.exists():
        raise FileNotFoundError(f"Fixture file not found: {path}")
    with open(path) as f:
        fixtures = yaml.safe_load(f)
    if name not in fixtures:
        raise KeyError(f"Fixture '{name}' not found. Available: {list(fixtures.keys())}")
    return fixtures[name]


def load_thresholds(capture_type: str = "engine") -> dict[str, Any]:
    """Load thresholds for engine or ur22."""
    path = DATA_DIR / f"thresholds_{capture_type}.yaml"
    if not path.exists():
        return {}
    with open(path) as f:
        return yaml.safe_load(f) or {}


def load_target_profiles() -> dict[str, dict]:
    """Load perceptual target profiles (lead_fat, pad_lush, etc.)."""
    path = DATA_DIR / "target_profiles.yaml"
    if not path.exists():
        return {}
    with open(path) as f:
        return yaml.safe_load(f) or {}
