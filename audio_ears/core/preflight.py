"""Checks before a suite starts that need more than the engine."""
from __future__ import annotations

from typing import Callable, Optional, Tuple


def ur22_preflight(path_mode: str, list_devices: Callable[[], Optional[str]]) -> Tuple[Optional[str], str]:
    """Whether the UR22 is there, asked only when the run records it.

    `--path ui` and `--path internal` record nothing over the UR22, so a
    missing or unplugged interface must not stop them. `list_devices` gives
    the output of `arecord -l` on the appliance, None when it failed.
    Returns (error or None, the line the preflight prints).
    """
    if path_mode not in ("all", "ur22"):
        return None, f"UR22:       SKIPPED (--path {path_mode})"
    try:
        listing = list_devices()
    except Exception as e:  # ssh down, timeout
        return f"UR22 check failed: {e}", ""
    if listing is None or "UR22" not in listing:
        return "UR22 device not found on appliance (arecord -l)", ""
    return None, "UR22:       OK (device available)"
