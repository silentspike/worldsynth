"""A control led from one end of its way to the other while a take records, and whether the take holds the whole way.

Each step used to wait its whole length after `set_param`, which waits as well: 61 steps of 50 ms took 4.3 s, the take
was over after 3.3 s, and the last quarter of every warp was never heard. So each step has its time on the clock, and
the last value is read back from the engine. When each step went out and when the last one stood there is written beside
the take: the analysis judges none whose last step came after its end, and knows the way that was really led.
"""
from __future__ import annotations

import json
import time
from pathlib import Path
from typing import Callable

STEPS = 60            # of a warp, over the length of its take
NEAR = 0.005          # of the way: what the last step of a control at the window may be off
CONFIRM_WITHIN_S = 1.0


def beside(folder: Path, file_name: str) -> Path:
    return folder / f"{file_name}.led.json"


def lead(set_value: Callable[[float], None], read_value: Callable[[], float | None], start: float, end: float,
         seconds: float, steps: int, began: float) -> dict:
    """Lead the control from `start` to `end` within `seconds` of `began` (time.monotonic(), when the take was asked for).

    Says how long after `began` each step was sent (`sent_s`), what the engine held at the end and how long after `began`
    it was read there; `led_s` is None if it never was."""
    sent = []
    for step in range(steps + 1):
        wait = began + seconds * step / steps - time.monotonic()
        if wait > 0:
            time.sleep(wait)
        sent.append(time.monotonic() - began)
        set_value(start + (end - start) * step / steps)
    until, held = time.monotonic() + CONFIRM_WITHIN_S, None
    while time.monotonic() < until:
        try:
            held = read_value()
        except OSError:  # no answer, asked again
            held = None
        if held is not None and abs(held - end) <= NEAR * abs(end - start):
            return {"to": end, "held": held, "led_s": time.monotonic() - began, "sent_s": sent}
        time.sleep(0.01)
    return {"to": end, "held": held, "led_s": None, "sent_s": sent}


def write(folder: Path, file_name: str, led: dict) -> None:
    beside(folder, file_name).write_text(json.dumps(led))


def sent_s(folder: Path, file_name: str) -> list[float]:
    """When each step of the way in this take was sent."""
    return json.loads(beside(folder, file_name).read_text())["sent_s"]


def why_not_whole(folder: Path, file_name: str, take_s: float) -> str | None:
    """Why the take does not hold the whole way of its control; None if it does. It began after it was asked for, so
    what was read `led_s` after that lies before its end."""
    try:
        led = json.loads(beside(folder, file_name).read_text())
    except (OSError, ValueError):
        return "NOT MEASURED: nothing says how far the control was led in this take"
    if led["led_s"] is None:
        return f"NOT MEASURED: the control was led to {led['to']:g}, the engine held {led['held']}"
    if led["led_s"] > take_s:
        return f"NOT MEASURED: the control reached {led['to']:g} after {led['led_s']:.2f} s, the take ends at {take_s:.2f} s"
    return None
