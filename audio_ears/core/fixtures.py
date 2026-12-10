"""Fixture/preset loader — YAML-based test setups."""
import yaml
from pathlib import Path
import json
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
    fixture = fixtures[name]
    # What the window has a control for, as scripts/ui-controls-table.py read it from the window.
    window = DATA_DIR / "ui_controls.json"
    if name == "worldsynth" and window.exists():
        fixture["ui_window"] = {int(number): entry for number, entry in json.loads(window.read_text()).items()}
    for reasons in ("ui_without_control", "ui_ends_before_the_engine"):
        if reasons in fixture:
            fixture[reasons] = _each_number(fixture[reasons] or {})
    return fixture


def _each_number(reasons: dict) -> dict[int, str]:
    """{209: why, "464-661": why} with every number of a range on its own."""
    each = {}
    for numbers, why in reasons.items():
        first, _, last = str(numbers).partition("-")
        each.update({number: why for number in range(int(first), int(last or first) + 1)})
    return each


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
