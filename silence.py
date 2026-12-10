#!/usr/bin/env python3
"""PANIC: silence the engine now, after a test that left notes hanging.

All notes off and all sound off on every channel (`midi_panic`), then the
init patch on every layer (`reset`: a delay that runs on and a reverb tail
stop with it). Each command is waited for until the engine confirms it.

It called ws_connect, note_off, send_param_id and reset_params of the
audio_ears package, which has none of them, and died before it silenced
anything (#535).
"""
import json
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from audio_ears.core.ws import ws_connect, ws_recv, ws_send_text  # noqa: E402


def confirmed(s, ack: str, timeout: float = 3.0) -> bool:
    """Whether the engine answered `ack` with ok within `timeout` (other messages are skipped)."""
    deadline = time.time() + timeout
    while time.time() < deadline:
        data = ws_recv(s, timeout=max(0.1, deadline - time.time()))
        if data is None:
            return False
        try:
            msg = json.loads(data)
        except (ValueError, UnicodeDecodeError):
            continue  # a metering frame or another client's message
        if isinstance(msg, dict) and msg.get("ok") is True and ack in json.dumps(msg):
            return True
    return False


def main() -> int:
    s = ws_connect()
    try:
        for cmd in ("midi_panic", "reset"):
            ws_send_text(s, json.dumps({"cmd": cmd}))
            if not confirmed(s, cmd):
                print(f"SILENCE FAILED: the engine did not confirm {cmd}", file=sys.stderr)
                return 1
    finally:
        s.close()
    print("SILENCE")
    return 0


if __name__ == "__main__":
    sys.exit(main())
