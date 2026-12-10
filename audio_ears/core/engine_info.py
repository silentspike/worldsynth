"""What engine a suite is about to measure (#547).

After a test build the engine at the standard path of the
appliance is a debug build, about sixteen times the size of a release and
many times as slow; a suite that started or met it measured that without
saying so. The engine says how it was built (`engine_info`), the preflight
refuses a debug engine, and every result names the build it measured.
"""
import json
import os
import time

ALLOW_DEBUG = "WORLDSYNTH_ALLOW_DEBUG_ENGINE"
# What the suites measure at: they analyse every recording at 48 kHz (capture.SAMPLE_RATE)
# and their timings at periods of 128 frames (oscillators.ENGINE_PERIOD). Only O26 and O27
# restart the engine at other settings on purpose, and back again after them.
EXPECTED_SAMPLE_RATE = 48000
EXPECTED_PERIOD_FRAMES = 128


def engine_info(host: str | None = None, port: int | None = None, timeout: float = 3.0) -> dict | None:
    """{"build", "voices", "period_frames", "latency_us", "sample_rate"} of the running engine, or None.

    Period and rate are what the device runs at (#538); `latency_us` is all
    that is queued in front of the converter, not one period.
    """
    from . import ws as ws_mod
    try:
        s = ws_mod.ws_connect(host or ws_mod.WS_HOST, port or ws_mod.WS_PORT)
    except Exception:
        return None
    try:
        ws_mod.ws_send_text(s, json.dumps({"cmd": "engine_info"}))
        deadline = time.time() + timeout
        while time.time() < deadline:
            raw = ws_mod.ws_recv(s, timeout=max(0.1, deadline - time.time()))
            if raw is None:
                return None
            try:
                message = json.loads(raw)
            except ValueError:
                continue
            if isinstance(message, dict) and message.get("cmd") == "engine_info":
                return message
        return None
    finally:
        try:
            s.close()
        except OSError:
            pass


def debug_refusal(info: dict | None) -> str | None:
    """Why a suite may not measure this engine, or None."""
    if info is None or info.get("build") != "Debug":
        return None
    if os.environ.get(ALLOW_DEBUG) == "1":
        return None
    return ("the running engine is a debug build (engine_info: build Debug): its timing and its "
            "sound under load are not those of the engine; start a ReleaseFast build "
            f"(or set {ALLOW_DEBUG}=1 to measure it on purpose)")


def runtime_refusal(info: dict | None) -> str | None:
    """Why a run may not start on this engine's rate and period, or None.

    Six suites of the UI path analyse at 48 kHz without asking the engine;
    an engine at 44.1 or 96 kHz would put every frequency they read 8 % or
    twice off, and no line would say so. Checked once, before the first
    test, on the state the run starts on. No engine at all is left to the
    connection that follows.
    """
    if info is None:
        return None
    rate, period = info.get("sample_rate"), info.get("period_frames")
    wrong = []
    if rate != EXPECTED_SAMPLE_RATE:
        wrong.append(f"sample_rate {EXPECTED_SAMPLE_RATE} expected, the engine runs at {rate if rate is not None else 'an unnamed rate'}")
    if period != EXPECTED_PERIOD_FRAMES:
        wrong.append(f"period_frames {EXPECTED_PERIOD_FRAMES} expected, the engine runs at {period if period is not None else 'an unnamed period'}")
    if not wrong:
        return None
    return ("the running engine does not run as the suites measure (engine_info): " + "; ".join(wrong)
            + "; start it at 48 kHz with periods of 128 frames")
