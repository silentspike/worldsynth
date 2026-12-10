"""WebSocket connection to WorldSynth engine — low-level WS framing."""
import base64
import json
import os
import select
import socket
import struct
import threading
import time
import weakref
from typing import NamedTuple

# One frame at a time: a suite may set controls from one thread while
# another starts a recording on the same connection, and sendall() of two
# threads can interleave their bytes.
_SEND_LOCK = threading.Lock()

# What came off a socket and is not a whole frame yet, or not yet asked for.
# Every reader here goes through _read_frame and this buffer: TCP cuts frames
# anywhere, and a reader that gives up inside one, or a drain that throws raw
# bytes away, leaves the next reader in the middle of a frame, where payload
# is read as a header.
_PENDING: "weakref.WeakKeyDictionary[socket.socket, bytearray]" = weakref.WeakKeyDictionary()
_READ_LOCK = threading.Lock()


class Frame(NamedTuple):
    opcode: int
    data: bytes
    size: int  # bytes on the wire, header included


def _span(buf: bytearray) -> tuple[int, int] | None:
    """(where the payload of the first frame of `buf` begins, where it ends), or None while the frame is not whole."""
    if len(buf) < 2:
        return None
    length = buf[1] & 0x7F
    at = 2
    if length == 126:
        at = 4
        if len(buf) < at:
            return None
        length = struct.unpack_from(">H", buf, 2)[0]
    elif length == 127:
        at = 10
        if len(buf) < at:
            return None
        length = struct.unpack_from(">Q", buf, 2)[0]
    if buf[1] & 0x80:
        at += 4
    return (at, at + length) if len(buf) >= at + length else None


def holds_a_frame(buf: bytearray) -> bool:
    return _span(buf) is not None


def take_frame(buf: bytearray) -> Frame | None:
    """The first whole WebSocket frame of `buf`, taken out of it, or None."""
    span = _span(buf)
    if span is None:
        return None
    at, size = span
    mask = bytes(buf[at - 4:at]) if buf[1] & 0x80 else b""
    opcode = buf[0] & 0x0F
    data = bytes(buf[at:size])
    del buf[:size]
    if mask:
        data = bytes(b ^ mask[i % 4] for i, b in enumerate(data))
    return Frame(opcode, data, size)


def _read_frame(s: socket.socket, wait: float) -> Frame | None:
    """The next whole frame, or None when none is complete within `wait`
    seconds (0: what has already come). OSError when the connection closed."""
    deadline = time.monotonic() + wait
    while True:
        with _READ_LOCK:
            buf = _PENDING.setdefault(s, bytearray())
            frame = take_frame(buf)
            if frame is not None:
                return frame
            if select.select([s], [], [], 0)[0]:
                chunk = s.recv(65536)
                if not chunk:
                    raise ConnectionError("the connection closed")
                buf += chunk
                continue
        left = deadline - time.monotonic()
        if left <= 0:
            return None
        select.select([s], [], [], min(left, 0.1))


def _drain(s: socket.socket) -> None:
    """Throw away every frame that has come; the start of an unfinished one stays."""
    try:
        while _read_frame(s, 0) is not None:
            pass
    except OSError:
        pass

# The engine's WebSocket: the appliance (audio_ears/core/site.py) unless
# WORLDSYNTH_WS_HOST / WORLDSYNTH_WS_PORT name another one (as in ui_test.py).
from . import site as _site
WS_HOST = os.environ.get("WORLDSYNTH_WS_HOST") or _site.APPLIANCE_ENGINE_HOST
WS_PORT = int(os.environ.get("WORLDSYNTH_WS_PORT") or 9090)


def ws_connect(host: str = WS_HOST, port: int = WS_PORT, _refresh: bool = False) -> socket.socket:
    """Connect to engine WebSocket, with the engine's token (#536)."""
    from audio_ears.core.engine_token import handshake_refused, ws_path
    path = ws_path(host, refresh=_refresh)
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.settimeout(5.0)
    s.connect((host, port))
    # Every command goes out when it is sent. Without this the kernel holds a
    # small frame back until the one before it is acknowledged: on a link
    # with 75 ms round trip a note off sent 50 ms after its note on arrived
    # 70 to 78 ms after it, and in 3 of 12 tries a command got no answer
    # within a second.
    s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    key = base64.b64encode(os.urandom(16)).decode()
    handshake = (
        f"GET {path} HTTP/1.1\r\nHost: {host}:{port}\r\n"
        f"Upgrade: websocket\r\nConnection: Upgrade\r\n"
        f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n"
    )
    s.sendall(handshake.encode())
    resp = b""
    while b"\r\n\r\n" not in resp:
        chunk = s.recv(4096)
        if not chunk:
            break
        resp += chunk
    # The engine may send its first frame right behind the answer.
    _PENDING[s] = bytearray(resp.partition(b"\r\n\r\n")[2])
    refused = handshake_refused(resp)
    if refused:
        s.close()
        # A copy of the token the engine no longer has: fetch it once more.
        if " 401 " in f"{refused} " and not _refresh:
            return ws_connect(host, port, _refresh=True)
        raise ConnectionRefusedError(f"engine at {host}:{port} refused the WebSocket: {refused}")
    return s


def start_drain(s: socket.socket) -> None:
    """Read and discard what the engine sends on a connection that is only
    used for sending. The engine broadcasts metering and the relay of UI test
    commands to every client; a connection that is not read fills up between
    two commands, and the engine then closes it as dead."""

    def run() -> None:
        while True:
            try:
                _read_frame(s, 1.0)
            except (OSError, ValueError):
                return

    threading.Thread(target=run, daemon=True).start()


def ws_send_text(s: socket.socket, text: str, max_retries: int = 3) -> None:
    """Send a text frame over WebSocket. Drains receive buffer first to prevent overflow.

    Retries on timeout — the laptop may be under heavy load (WebKitGTK + Python + SSH).
    The engine on the appliance is fine; it's the local TCP buffer that fills up.
    """
    with _SEND_LOCK:
        _ws_send_text_locked(s, text, max_retries)


def _ws_send_text_locked(s: socket.socket, text: str, max_retries: int) -> None:
    _drain(s)  # metering frames at 20 Hz fill the buffer up fast

    payload = text.encode("utf-8")
    frame = bytearray([0x81])
    mask_key = os.urandom(4)
    length = len(payload)
    if length < 126:
        frame.append(0x80 | length)
    elif length < 65536:
        frame.append(0x80 | 126)
        frame.extend(struct.pack(">H", length))
    else:
        frame.append(0x80 | 127)
        frame.extend(struct.pack(">Q", length))
    frame.extend(mask_key)
    frame.extend(bytearray(b ^ mask_key[i % 4] for i, b in enumerate(payload)))

    for attempt in range(max_retries):
        try:
            s.settimeout(10.0)
            s.sendall(frame)
            return
        except (TimeoutError, OSError) as e:
            if attempt < max_retries - 1:
                # What filled the buffer during the timeout goes first.
                time.sleep(0.5)
                _drain(s)
            else:
                raise


class CpuTimingError(RuntimeError):
    """No complete metering frame came within the time asked for, with what did come."""


METERING_FRAME_MIN = 4136  # cpu_load at 4112, latency at 4132; the frame of today is longer


def read_cpu_timing(s: socket.socket, n_frames: int = 20, timeout: float = 2.0) -> dict:
    """Read N binary metering frames and extract CPU timing.

    Binary frame layout (at least 4136 bytes):
      offset 4112-4115: cpu_load (f32, 0.0-1.0)
      offset 4132-4135: output latency (u32, microseconds): all that is queued
                        in front of the converter, not one block (#538)

    The frames are read through a buffer, however TCP cuts them: a header
    that came in two pieces was dropped before and every frame after it
    read wrong, and a frame cut off blocked in recv past any timeout (the
    probe of #358 AC-QM-2 hung for nine minutes on 2026-12-02). Every wait
    ends at `timeout`. Fewer than N frames by then: what came. None at all:
    CpuTimingError, with the bytes and frames that did come.

    Returns dict with cpu_load_avg, cpu_load_max, latency_us_avg, latency_ms_avg.
    """
    cpu_loads = []
    latencies = []
    deadline = time.monotonic() + timeout
    had = len(_PENDING.get(s, b""))
    taken = 0
    others = 0
    closed = False
    while len(cpu_loads) < n_frames:
        try:
            frame = _read_frame(s, max(0.0, deadline - time.monotonic()))
        except OSError:
            closed = True
            break
        if frame is None:
            break
        taken += frame.size
        if frame.opcode == 2 and len(frame.data) >= METERING_FRAME_MIN:
            cpu_loads.append(struct.unpack_from("<f", frame.data, 4112)[0])
            latencies.append(struct.unpack_from("<I", frame.data, 4132)[0])
        else:
            others += 1
    unfinished = len(_PENDING.get(s, b""))

    if not cpu_loads:
        why = "the connection closed" if closed else f"{timeout:.1f} s passed"
        raise CpuTimingError(
            f"no complete metering frame: {why} after {taken + unfinished - had} bytes, {others} other frame(s), "
            f"{unfinished} byte(s) of an unfinished one")

    import numpy as np
    return {
        "cpu_load_avg": float(np.mean(cpu_loads)),
        "cpu_load_max": float(np.max(cpu_loads)),
        "latency_us_avg": float(np.mean(latencies)),
        "latency_ms_avg": float(np.mean(latencies)) / 1000.0,
    }


# Where the notes the engine plays lie in a metering frame: a 128-bit mask
# after the levels, the spectrum, the waveform and the CPU word (#539).
METERING_NOTES_AT = 4 * 4 + 512 * 4 + 512 * 4 + 4


def ws_recv_metering(s: socket.socket, wait: float = 0.3, timeout: float = 2.0) -> bytes | None:
    """The newest binary metering frame that came within `wait` seconds (at
    least one is waited for up to `timeout`), or None. Text frames are
    skipped."""
    newest = None
    start = time.monotonic()
    while True:
        end = start + (timeout if newest is None else min(wait, timeout))
        try:
            frame = _read_frame(s, max(0.0, end - time.monotonic()))
        except OSError:
            return newest
        if frame is None:
            return newest
        if frame.opcode == 2 and len(frame.data) >= METERING_NOTES_AT + 16:
            newest = frame.data
        if newest is not None and time.monotonic() - start > wait:
            return newest


def notes_playing(frame: bytes | None) -> list[int] | None:
    """The MIDI notes a metering frame says the engine plays."""
    if frame is None:
        return None
    mask = frame[METERING_NOTES_AT:METERING_NOTES_AT + 16]
    return [b * 8 + bit for b in range(16) for bit in range(8) if mask[b] >> bit & 1]


def ws_recv(s: socket.socket, timeout: float = 2.0):
    """The next text frame within `timeout` seconds, or None (also when the
    connection closed). Metering frames on the way are skipped."""
    deadline = time.monotonic() + timeout
    while True:
        try:
            frame = _read_frame(s, max(0.0, deadline - time.monotonic()))
        except OSError:
            return None
        if frame is None:
            return None
        if frame.opcode == 1:
            return frame.data
        if time.monotonic() > deadline:
            return None


def engine_param_values(ids: list[int], layer: int = 0, timeout: float = 4.0) -> dict[int, float]:
    """The engine's current values of `ids` for `layer`, asked on a
    connection of its own (`sync_params` answers with `param_values`, one
    message a layer, a layer's numbers counted from layer * 1000).
    Missing ids are left out; the caller decides what that means."""
    stride = 1000
    wanted = set(layer * stride + int(i) for i in ids)
    found: dict[int, float] = {}
    s = ws_connect()
    try:
        ws_send_text(s, json.dumps({"cmd": "sync_params"}))
        deadline = time.time() + timeout
        while time.time() < deadline and not wanted <= set(found):
            data = ws_recv(s, timeout=max(0.1, deadline - time.time()))
            if data is None:
                break
            if b"param_values" not in data:
                continue
            try:
                msg = json.loads(data)
            except ValueError:
                continue
            for pid, value in zip(msg.get("ids", []), msg.get("values", [])):
                if pid in wanted:
                    found[int(pid) - layer * stride] = float(value)
    finally:
        s.close()
    return found


def engine_layer_values(layer: int = 0, timeout: float = 4.0) -> dict[int, float]:
    """Everything the engine holds for `layer`, by the number within the layer,
    as one answer to `sync_params`. What the layers share is layer A's."""
    stride = 1000
    whole: dict[int, dict[int, float]] = {}
    came: dict[str, int] = {}
    closed = ""
    s = ws_connect()
    try:
        ws_send_text(s, json.dumps({"cmd": "sync_params"}))
        deadline = time.monotonic() + timeout
        while not {0, layer} <= set(whole):
            try:
                frame = _read_frame(s, max(0.0, deadline - time.monotonic()))
            except OSError as e:
                closed = f"; the connection ended: {e}"
                break
            if frame is None:
                break
            if frame.opcode != 1:
                came["metering"] = came.get("metering", 0) + 1
                if time.monotonic() > deadline:
                    break
                continue
            try:
                msg = json.loads(frame.data)
            except ValueError:
                came["unreadable"] = came.get("unreadable", 0) + 1
                continue
            kind = str(msg.get("type") or msg.get("cmd") or "other")
            came[kind] = came.get(kind, 0) + 1
            # Only the whole state: what others set in the meantime comes as a message of its own.
            if msg.get("type") != "param_values" or not msg.get("full") or not msg.get("ids"):
                continue
            of = int(msg["ids"][0]) // stride
            whole[of] = {int(pid) - of * stride: float(value) for pid, value in zip(msg["ids"], msg.get("values", []))}
    finally:
        s.close()
    if layer not in whole:
        raise TimeoutError(f"the engine did not answer with the values of layer {'ABCD'[layer]} within {timeout} s{closed}; "
                           f"what came: {', '.join(f'{kind} {n}' for kind, n in came.items()) or 'nothing'}")
    return {**whole.get(0, {}), **whole[layer]}
