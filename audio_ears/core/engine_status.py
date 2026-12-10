"""Run-time counters of the engine, read over a short-lived connection of its own."""
from __future__ import annotations

import json
import time

from .ws import WS_HOST, WS_PORT, ws_connect, ws_recv, ws_send_text


def read_xrun_counters(host: str = WS_HOST, port: int = WS_PORT, timeout_s: float = 3.0) -> dict | None:
    """Xrun counters of the running engine, or None if they cannot be read.

    `callback_overruns`: audio callbacks that took longer than their period.
    `device_xruns`: the sound device ran empty and had to be recovered, which
    is an audible gap. Engines built before the counter existed report None.
    """
    try:
        sock = ws_connect(host, port)
    except OSError:
        return None
    try:
        ws_send_text(sock, json.dumps({"cmd": "metering"}))
        deadline = time.time() + timeout_s
        while time.time() < deadline:
            data = ws_recv(sock, timeout=max(0.1, deadline - time.time()))
            if data is None:
                continue
            try:
                message = json.loads(data)
            except (ValueError, UnicodeDecodeError):
                continue
            if not isinstance(message, dict) or message.get("type") != "metering" or "xruns" not in message:
                continue
            device = message.get("device_xruns")
            return {
                "callback_overruns": int(message["xruns"]),
                "device_xruns": None if device is None else int(device),
            }
    except OSError:
        return None
    finally:
        try:
            sock.close()
        except OSError:
            pass
    return None


# Last readings of engines that were restarted during the run (sample-rate
# tests restart the engine; its counters then start at zero again).
_restart_readings: list[dict | None] = []


def note_restart() -> None:
    """Call right before the engine is restarted: keeps its counters."""
    _restart_readings.append(read_xrun_counters())


def clear_restarts() -> None:
    _restart_readings.clear()


def _total(reading: dict | None) -> int | None:
    if reading is None or reading.get("device_xruns") is None:
        return None
    return int(reading["callback_overruns"]) + int(reading["device_xruns"])


def xrun_delta(before: dict | None, after: dict | None, restarts: list[dict | None] | None = None) -> int | None:
    """Xruns that happened between two readings.

    `restarts` are the last readings of engines that were restarted in
    between (default: those recorded with `note_restart()`). Each restarted
    engine contributes what it counted until its restart.

    None means "not measured": a reading is missing, the engine does not
    report device xruns, or it was restarted without a recorded reading
    (counters went down).
    """
    if restarts is None:
        restarts = list(_restart_readings)
    start = _total(before)
    end = _total(after)
    if start is None or end is None:
        return None
    total = 0
    for reading in restarts:
        value = _total(reading)
        if value is None or value < start:
            return None
        total += value - start
        start = 0  # the next engine starts counting at zero
    if end < start:
        return None
    return total + end - start
