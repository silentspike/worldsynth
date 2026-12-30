#!/usr/bin/env python3
"""WorldSynth UI Test Client — steuert das TestHarness im UI ueber WebSocket."""
import json, os, socket, struct, sys, time, base64, argparse, select, secrets
import functools, threading

# The engine's WebSocket: the appliance (audio_ears/core/site.py) unless
# WORLDSYNTH_WS_HOST / WORLDSYNTH_WS_PORT name another one (127.0.0.1 for an
# engine on the machine the UI runs on, e.g. functional UI tests without the appliance).
from audio_ears.core.site import APPLIANCE_ENGINE_HOST as _APPLIANCE_ENGINE_HOST
from audio_ears.core.ws import holds_a_frame, take_frame
WS_HOST = os.environ.get("WORLDSYNTH_WS_HOST") or _APPLIANCE_ENGINE_HOST
WS_PORT = int(os.environ.get("WORLDSYNTH_WS_PORT") or 9090)
TIMEOUT = 5.0  # Seconds to wait for response
DRAIN_LIMIT_NS = 2_000_000_000  # how long a stream that never pauses is read before the client goes on
SCREENSHOT_DIR = "docs/screenshots"


class TestError(Exception):
    """Raised when a test command fails."""
    pass


def _locked(method):
    """Run a method of the client with the socket to itself (see `_idle_reader`)."""
    @functools.wraps(method)
    def held(self, *args, **kwargs):
        with self._io_lock:
            return method(self, *args, **kwargs)
    return held



UI_CTL_DEFAULT_PORT = 9099
PAGE_BEAT_MS = 100  # how often the page looks at its clock (BEAT_MS, TestHarness.svelte)


def ui_ctl_port() -> int:
    """The control port of the UI window to take native pictures from."""
    value = os.environ.get("WORLDSYNTH_UI_CTL_PORT", "")
    return int(value) if value.isdigit() else UI_CTL_DEFAULT_PORT


def picture_of_another_engine(ws_url, engine_port: int) -> str:
    """Why a native picture is not this client's, or "" when it is: the window
    that took it names the engine it is connected to (#538). Two windows on
    one control port gave the first window's picture to the second's test."""
    if not ws_url:
        return ""
    tail = str(ws_url).rstrip("/").rsplit(":", 1)
    if len(tail) == 2 and tail[1].isdigit() and int(tail[1]) != int(engine_port):
        return (f"the picture came from the UI window at {ws_url}, not at the engine of this test "
                f"(port {engine_port}): start each window with its own --ui-ctl-port and set "
                f"WORLDSYNTH_UI_CTL_PORT")
    return ""

def held_up(answer: dict, sent: float) -> str:
    """Where a late answer was held up: on the way to the window, in it or on the way back. `sent`: time.time() of the command."""
    times = answer.get("times") or {}
    came, answered = times.get("came"), times.get("answered")
    if came is None or answered is None:
        return ""
    still = [f"{gap['ms'] / 1000:.1f} s until {gap['until'] / 1000 - sent:.1f} s" for gap in times.get("stood", ()) if gap["until"] / 1000 >= sent]
    return (f": the window had it after {came / 1000 - sent:.1f} s and answered after {answered / 1000 - sent:.1f} s"
            + (f"; its page stood still for {', '.join(still)}" if still else "; its page did not stand still"))


class UITestClient:
    """Client for the WorldSynth in-app TestHarness (WP-163)."""

    # A client built without __init__ (tests) still has a lock.
    _io_lock = threading.RLock()
    _reader: threading.Thread | None = None
    _page_ahead: tuple[float, float] | None = None  # (how sure in seconds, the page's clock minus this one's)

    def __init__(self, host: str | None = None, port: int | None = None):
        # Read when called, not when defined: `--host` sets WS_HOST after
        # the class exists, and a default taken at definition ignored it.
        self.host = host if host is not None else WS_HOST
        self.port = port if port is not None else WS_PORT
        # Use a process-unique range so delayed results from previous clients
        # cannot accidentally match this client's first commands.
        self._seq = secrets.randbelow(1_000_000_000)
        self._event_log: list[tuple] = []
        self._unanswered = {}
        self._io_lock = threading.RLock()
        self._stop_reader = threading.Event()
        self._sock = self._ws_connect()
        # Verify connection by sending a get_state and waiting for response
        self._verify_harness()
        self._start_idle_reader()

    def _start_idle_reader(self) -> None:
        if self._reader is not None and self._reader.is_alive():
            return
        # A client that was closed and connects again reads again.
        self._stop_reader.clear()
        self._reader = threading.Thread(target=self._idle_reader, name="ui-test-idle-reader", daemon=True)
        self._reader.start()

    def _idle_reader(self) -> None:
        """Read while nothing else does.

        The engine sends every client 20 metering frames a second (and 50
        messages of values while the scene morph is on) and drops a client
        that leaves them unread: measured, after about 26 s the stream ends.
        A suite that drives the engine directly for that long (scene morph
        over the UI: the whole internal pass) lost its UI client that way.
        """
        while not self._stop_reader.wait(0.05):
            if not self._io_lock.acquire(timeout=0.2):
                continue
            try:
                self._drain_buffer()
            except (OSError, ValueError):
                return  # closed: the next command says so
            finally:
                self._io_lock.release()

    def _ws_connect(self) -> socket.socket:
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 2 * 1024 * 1024)  # 2MB buffer
        s.settimeout(TIMEOUT)
        s.connect((self.host, self.port))
        # The engine lets in only who brings its token (#536).
        from audio_ears.core.engine_token import ws_path
        key = base64.b64encode(os.urandom(16)).decode()
        s.send(
            f"GET {ws_path(self.host)} HTTP/1.1\r\n"
            f"Host: {self.host}:{self.port}\r\n"
            f"Upgrade: websocket\r\n"
            f"Connection: Upgrade\r\n"
            f"Sec-WebSocket-Key: {key}\r\n"
            f"Sec-WebSocket-Version: 13\r\n"
            f"\r\n".encode()
        )
        resp = bytearray()
        while b"\r\n\r\n" not in resp:
            chunk = s.recv(4096)
            if not chunk:
                break
            resp.extend(chunk)
        head, _, rest = bytes(resp).partition(b"\r\n\r\n")
        if b"101" not in head:
            raise ConnectionError(f"WebSocket handshake failed: {head[:200]}")
        # The engine may send its first frames with the answer.
        self._unread = bytearray(rest)
        return s

    @_locked
    def _ws_send(self, obj: dict) -> None:
        data = json.dumps(obj).encode()
        frame = bytearray([0x81])  # text frame, FIN
        mask_key = os.urandom(4)
        if len(data) < 126:
            frame.append(0x80 | len(data))
        elif len(data) < 65536:
            frame.append(0x80 | 126)
            frame.extend(struct.pack(">H", len(data)))
        else:
            frame.append(0x80 | 127)
            frame.extend(struct.pack(">Q", len(data)))
        frame.extend(mask_key)
        frame.extend(bytearray(b ^ mask_key[i % 4] for i, b in enumerate(data)))
        self._sock.sendall(frame)

    _unanswered: dict[int, tuple[str, float]] = {}  # commands given up on: an answer that still comes is told
    _unread = bytearray()  # what came off the socket and is not a whole frame yet; each connection has its own

    def _next_frame(self):
        """The next whole frame of the stream. Raises socket.timeout where the rest of it has not come yet.

        What has come stays for the next call: a command waits in pieces of
        0.1 s, and where one ended inside a frame, its first bytes used to be
        thrown away. The next header was then read out of the middle of a
        payload, and answers were missed until the command gave up (6 s).
        """
        while True:
            frame = take_frame(self._unread)
            if frame is not None:
                return frame
            chunk = self._sock.recv(65536)
            if not chunk:
                # The stream ended. This used to be told as None, the same as
                # "a frame that is not a message": whoever drained the socket
                # then read "nothing" from it for ever.
                raise ConnectionError("the engine closed the connection of the UI test client")
            self._unread.extend(chunk)

    @_locked
    def _ws_recv(self) -> dict | None:
        """Receive a WS text frame, skip binary frames. Returns a message (a JSON object) or None."""
        try:
            opcode, payload, _size = self._next_frame()
            if opcode == 0x02:  # binary — skip (metering frames)
                return None
            if opcode == 0x01:  # text
                try:
                    message = json.loads(payload.decode())
                except (json.JSONDecodeError, UnicodeDecodeError):
                    return None
                # A message is an object. A bare number or string is not one.
                if not isinstance(message, dict):
                    return None
                if message.get("cmd") == "ui_test_result" and message.get("seq") in self._unanswered:
                    action, sent = self._unanswered.pop(message["seq"])
                    took = time.monotonic() - sent
                    print(f"  [ui-test] the answer to '{action}' came after {took:.1f} s{held_up(message, time.time() - took)}", flush=True)
                return message
            return None
        except socket.timeout:
            return None

    @_locked
    def _verify_harness(self, timeout: float = 12.0) -> None:
        """Verify TestHarness is running by sending get_state and waiting for response."""
        # Drain any pending messages first (metering frames, ready signal, etc.)
        self._sock.settimeout(0.5)
        for _ in range(20):
            try:
                self._ws_recv()
            except ConnectionError:
                raise
            except Exception:
                break
        self._sock.settimeout(TIMEOUT)

        # NOTE: Do NOT disable metering here — it affects ALL clients
        # including the WebKitGTK UI, which needs metering for OSC/Spectrum display

        # Send get_state to verify harness is alive
        deadline = time.monotonic() + timeout
        last_error: Exception | None = None
        while time.monotonic() < deadline:
            try:
                self.get_state()
                return
            except (TimeoutError, TestError) as e:
                last_error = e
                time.sleep(0.25)
        raise TimeoutError(
            "TestHarness not responding on the engine WS relay. "
            "Ensure the UI is running in --ui-only mode and connected to the remote WS. "
            f"Last error: {last_error}"
        )

    @_locked
    def _drain_buffer(self):
        """Drain all pending frames from socket without blocking (metering frames etc.).

        Raises ConnectionError if the engine has closed the connection.
        """
        drained = 0
        # What waits is read in milliseconds; the limit is for a stream that never pauses.
        deadline = time.monotonic_ns() + DRAIN_LIMIT_NS
        while time.monotonic_ns() < deadline:
            readable, _, _ = select.select([self._sock], [], [], 0)
            if not readable and not holds_a_frame(self._unread):
                break
            try:
                self._ws_recv()
                drained += 1
            except ConnectionError:
                raise
            except Exception:
                break
        return drained

    @_locked
    def _send_and_wait(self, action: str, timeout: float | None = None, **kwargs) -> dict:
        """Send a ui_test command and wait for the matching result."""
        # Drain accumulated metering frames BEFORE sending command
        self._drain_buffer()

        self._seq += 1
        seq = self._seq
        cmd = {"cmd": "ui_test", "action": action, "seq": seq, **kwargs}
        self._ws_send(cmd)

        wait = timeout or TIMEOUT
        sent = time.monotonic()
        deadline = sent + wait
        handed_on = None  # the engine sends every command to all its clients, the one that gave it too
        # Short socket timeout to quickly drain binary metering frames (4KB each, 20Hz)
        old_timeout = self._sock.gettimeout()
        self._sock.settimeout(0.1)
        try:
            while time.monotonic() < deadline:
                msg = self._ws_recv()
                if msg is None:
                    continue
                if msg.get("cmd") == "ui_test" and msg.get("seq") == seq:
                    handed_on = time.monotonic() - sent
                if (
                    msg.get("cmd") == "ui_test_result"
                    and msg.get("seq") == seq
                    and msg.get("action") == action
                ):
                    self._compare_clocks(msg, sent)
                    if not msg.get("ok", False):
                        raise TestError(f"[{action}] {msg.get('error', 'Unknown error')}")
                    return msg
                if msg.get("cmd") == "ui_test_result" and msg.get("action") == action and "seq" not in msg:
                    if not msg.get("ok", False):
                        raise TestError(f"[{action}] {msg.get('error', 'Unknown error')}")
                    return msg
        finally:
            self._sock.settimeout(old_timeout)
        self._unanswered[seq] = (action, sent)
        raise TimeoutError(f"No response for '{action}' within {wait}s; the engine "
                           + ("did not hand it on" if handed_on is None else f"handed it on after {handed_on:.2f} s"))

    def _compare_clocks(self, answer: dict, sent: float) -> None:
        """How far the clock of the page's machine is ahead, from the answer that took the shortest way. `sent`:
        time.monotonic() of the command."""
        times = answer.get("times") or {}
        came, answered = times.get("came"), times.get("answered")
        if came is None or answered is None:
            return
        back, now = time.time(), time.monotonic()
        way = (now - sent) - (answered - came) / 1000
        if self._page_ahead is None or way < self._page_ahead[0]:
            self._page_ahead = (way, (came / 1000 - (back - (now - sent)) + answered / 1000 - back) / 2)

    def page_clock(self, at: float) -> float:
        """A time.time() of this machine on the clock of the machine the window is on."""
        return at + (self._page_ahead[1] if self._page_ahead else 0.0)

    def page_gaps(self) -> list[tuple[float, float]]:
        """When the page stood still lately (its last 50 times): from when its beat was due to when it came, as
        time.time() of this machine."""
        times = self._send_and_wait("control_state", testids=[], timeout=10.0).get("times") or {}
        ahead = self.page_clock(0.0)
        return [((gap["until"] - gap["ms"] + PAGE_BEAT_MS) / 1000 - ahead, gap["until"] / 1000 - ahead) for gap in times.get("stood", ())]

    @_locked
    def run_batch(self, commands: list[dict], timeout: float = 20.0) -> dict:
        """Run commands concurrently in the UI and block until all were applied.

        Each sub-command gets its own seq so rejected ones (e.g. element not
        found) can be reported. Returns the harness acknowledgement of the batch
        plus ``errors``: one dict per rejected sub-command.
        """
        self._drain_buffer()
        subs: dict[int, dict] = {}
        for command in commands:
            self._seq += 1
            subs[self._seq] = {**command, "seq": self._seq}
        self._seq += 1
        batch_seq = self._seq
        self._ws_send({
            "cmd": "ui_test", "action": "parallel", "seq": batch_seq,
            "commands": list(subs.values()),
        })
        self._event_log.append((time.time(), "parallel", batch_seq, {"count": len(subs)}))

        errors: list[dict] = []
        deadline = time.monotonic() + timeout
        old_timeout = self._sock.gettimeout()
        self._sock.settimeout(0.1)
        try:
            while time.monotonic() < deadline:
                msg = self._ws_recv()
                if msg is None or msg.get("cmd") != "ui_test_result":
                    continue
                seq = msg.get("seq")
                if seq in subs and not msg.get("ok", False):
                    errors.append({**subs[seq], "error": msg.get("error", "Unknown error")})
                elif seq == batch_seq and msg.get("action") == "parallel":
                    if not msg.get("ok", False):
                        raise TestError(f"[parallel] {msg.get('error', 'Unknown error')}")
                    msg["errors"] = errors
                    return msg
        finally:
            self._sock.settimeout(old_timeout)
        raise TimeoutError(
            f"UI did not acknowledge a batch of {len(subs)} commands within {timeout}s"
        )

    @_locked
    def fire_and_forget(self, action: str, **kwargs) -> None:
        """Send command without waiting for response. Cursor moves, no timeout risk."""
        self._drain_buffer()
        self._seq += 1
        cmd = {"cmd": "ui_test", "action": action, "seq": self._seq, **kwargs}
        self._ws_send(cmd)
        self._event_log.append((time.time(), action, self._seq, kwargs))

    # ── Public API ─────────────────────────────────────────────

    def click(self, text: str | None = None, selector: str | None = None, *, testid: str | None = None,
              instant: bool = False) -> dict:
        """Click an element by data-testid (preferred), text content, or CSS selector. `instant`: without the
        cursor's way to it, here and in set_knob, select and key (a pass over every control)."""
        return self._send_and_wait("click", text=text, selector=selector, testid=testid, instant=instant)

    def init(self) -> dict:
        """Click INIT and wait until the window has taken the engine's whole state over. It builds its sections anew
        then: on a machine that stood still that came after the answer to the click, and a control that was touched
        next was replaced under the hand. The open tabs stay. TimeoutError when it does not come; INIT may be clicked twice."""
        before = self.get_state().get("full_sync_epoch", 0)
        answer = self.click(testid="btn-header-init", instant=True)
        last, deadline = before, time.monotonic() + TIMEOUT
        while time.monotonic() < deadline:
            now = self.get_state().get("full_sync_epoch", 0)
            if now > before and now == last:
                return answer
            last = now
            time.sleep(0.05)
        raise TimeoutError(f"the window did not take the engine's state over within {TIMEOUT}s of INIT")

    def fill(self, testid: str, text: str) -> dict:
        """Put text into a field as typing does (value, then an input event)."""
        return self._send_and_wait("fill", testid=testid, text=text)

    def put_file(self, testid: str, name: str, text: str = "", *, base64: str | None = None) -> dict:
        """Give a file field (an <input type=file>) or a place to drop files on a file of this name; `base64`: a binary one."""
        content = {"text": text} if base64 is None else {"base64": base64}
        return self._send_and_wait("put_file", testid=testid, name=name, **content)

    def dblclick(self, testid: str | None = None, selector: str | None = None) -> dict:
        """Double-click an element (knobs and sliders go to the engine's default)."""
        return self._send_and_wait("dblclick", testid=testid, selector=selector)

    def set_knob(self, label: str | None = None, value: float = 0, *, testid: str | None = None,
                 instant: bool = False) -> dict:
        """Set a knob to a specific value by data-testid (preferred) or aria-label."""
        return self._send_and_wait("set_knob", label=label, value=value, testid=testid, instant=instant)

    def ride(self, testid: str, points: list[tuple[float, float]], events: list[dict] = ()) -> list[float]:
        """Lead a control through `points` of (ms, value) by the clock of the page, and play `events` (as in the engine's
        notes_plan) from the same moment. Returns when each value went, in ms from then. Blocks until the last one
        did; never sent twice, a take has one course."""
        return self._send_and_wait("ride", testid=testid, points=[[round(ms, 3), value] for ms, value in points],
                                   timeout=points[-1][0] / 1000.0 + TIMEOUT, **({"events": list(events)} if events else {}))["went"]

    def select(self, label: str | None = None, value: str = "", *, testid: str | None = None,
               instant: bool = False) -> dict:
        """Set a dropdown/select value by data-testid (preferred) or aria-label."""
        return self._send_and_wait("select", label=label, value=value, testid=testid, instant=instant)

    def draw(self, points: list[list[float]], *, testid: str | None = None, pixels: bool = False) -> dict:
        """Draw on the LFO draw canvas, or drag what has the testid. Points are [[x,y], ...] in 0-1 range,
        or with `pixels` pixels from its middle, which holds also while it is drawn larger or smaller."""
        return self._send_and_wait("draw", points=points, testid=testid, **({"pixels": True} if pixels else {}))

    def key(self, key: str, *, testid: str | None = None, phase: str | None = None,
            modifiers: list[str] | None = None, instant: bool = False) -> dict:
        """Press a key. With a testid that control is given the keyboard first and gets the key.

        phase "down" only presses it, "up" only releases it (a key held
        across other keys); without, it is pressed and released. modifiers
        are held with it: "ctrl", "shift", "alt", "meta".
        """
        extra = {} if phase is None else {"phase": phase}
        if instant:
            extra["instant"] = True
        if modifiers:
            extra["modifiers"] = list(modifiers)
        if testid is None:
            return self._send_and_wait("key", key=key, **extra)
        return self._send_and_wait("key", key=key, testid=testid, **extra)

    def wheel(self, testid: str, delta_y: float = -100.0, count: int = 1) -> dict:
        """Turn the wheel over a control `count` notches (delta_y negative: up)."""
        return self._send_and_wait("wheel", testid=testid, delta_y=delta_y, count=count)

    def drag(self, from_testid: str, to_testid: str, capture: bool = False) -> dict:
        """Press the pointer on one control and let it go over another.

        With `capture` the control keeps the pointer, as a knob or a slider
        does (setPointerCapture): the move and the release go to it."""
        return self._send_and_wait("drag", drag_from=from_testid, drag_to=to_testid, drag_capture=capture)

    def note_on(self, note: int = 60, velocity: int = 100) -> dict:
        """Send note-on to engine."""
        return self._send_and_wait("note_on", note=note, velocity=velocity)

    def note_off(self, note: int = 60) -> dict:
        """Send note-off to engine."""
        return self._send_and_wait("note_off", note=note)

    def send_param(self, param_id: int, value: float) -> None:
        """Send a raw engine param update over the relay WS."""
        self._ws_send({"cmd": "set_param", "id": param_id, "val": value})
        self._event_log.append((time.time(), "set_param_direct", None, {"id": param_id, "value": value}))

    def chord(self, notes: list[int], velocity: int = 100) -> dict:
        """Play multiple notes simultaneously."""
        return self._send_and_wait("chord", notes=notes, velocity=velocity)

    def note_hold(self, note: int = 60, duration_ms: int = 1000, velocity: int = 100) -> dict:
        """Play a note for a specific duration."""
        return self._send_and_wait(
            "note_hold",
            timeout=duration_ms / 1000.0 + TIMEOUT,
            note=note,
            duration_ms=duration_ms,
            velocity=velocity,
        )

    def get_state(self) -> dict:
        """Get current UI state (active tab, knob values, etc.)."""
        result = self._send_and_wait("get_state")
        return result.get("state", {})

    @_locked
    def get_layout(self) -> dict:
        """Get flattened UI map with positions, sizes, values, testids for every element."""
        old_timeout = self._sock.gettimeout()
        self._sock.settimeout(15.0)
        try:
            layout, sent = {}, 0
            while True:
                result = self._send_and_wait("get_layout", offset=sent, timeout=15.0)
                page, count = result.get("layout", {}), result.get("count", 0)
                if not page and sent < count:
                    raise RuntimeError(f"the window gave {sent} of {count} entries of its layout")
                layout.update(page)
                sent += len(page)
                if sent >= count:
                    return layout
        finally:
            self._sock.settimeout(old_timeout)

    def control_state(self, testids: list[str], valuetext: bool = False, reach: bool = False) -> dict:
        """What the named controls show: selects give value/index/text, buttons
        and radios give `on`, knobs and sliders give `value` (and, asked for,
        `valuetext`: what they say of it, 1/8T or 2x). Unknown ids map to
        None. Unlike get_layout this reaches every control, however deep. With
        `reach` also how far each goes and how finely: `min`, `max`, `step` (0:
        no steps, None: the control does not say), its `height`, `left` and `width` in pixels and, for
        a point that is dragged, its `unit`: the pixels down for one unit of its value."""
        result = self._send_and_wait("control_state", testids=list(testids), valuetext=valuetext, reach=reach, timeout=10.0)
        return result.get("states", {})

    def controls(self) -> list[dict]:
        """Every control in the window, with what it SHOWS (never what the store holds). Each has `testid`, `tag`,
        `role`, `label`, `kind`, `visible`, `disabled`, its middle `x`/`y` and size `w`/`h`, and:

        - `params`: the engine parameters it sets, [] for a command, a view button or an object (a shape, a pattern).
        - `kind`: "value" (knob, slider, field, drawn point), "select", "choice" (one of a group: stays when pressed
          again), "toggle" (there and back), "set" (a button without a state), "route" (a cell of the matrix),
          "surface" (a pad, a canvas, the effect order), "field", "button".
        - `sets`: what each of `params` holds once it is chosen or on, "on" for anything but 0; `off`: once it is off.
          A select has them in its `options`.
        - `shows`: the value of each of `params` as the window shows it, where it shows one; `pressed`: a button's.
        - `min`, `max`, `step` of a value (step 0: none, None: the control does not say).

        Raises if two controls share a testid: the second could never be reached."""
        found: list[dict] = []
        while True:
            page = self._send_and_wait("controls", offset=len(found), timeout=15.0)
            if page.get("twice"):
                raise RuntimeError(f"testids given twice: {', '.join(page['twice'])}")
            if not page.get("controls") and len(found) < page.get("total", 0):
                raise RuntimeError(f"the window gave {len(found)} of {page['total']} controls")
            found += page.get("controls", [])
            if len(found) >= page.get("total", 0):
                return found

    def find_element(self, label: str, layout: dict | None = None) -> dict | None:
        """Find an element by aria-label in the flattened layout. Returns its properties."""
        if layout is None:
            layout = self.get_layout()
        return layout.get(label)

    def find_by_testid(self, testid: str, layout: dict | None = None) -> dict | None:
        """Find an element by data-testid in the flattened layout."""
        if layout is None:
            layout = self.get_layout()
        return layout.get(testid)

    def find_by_param(self, param_id: int, layout: dict | None = None) -> tuple[str, dict] | None:
        """Find an element by its paramId (data-param-id). Returns (testid, entry) or None."""
        if layout is None:
            layout = self.get_layout()
        for key, entry in layout.items():
            if isinstance(entry, dict) and entry.get("pid") == param_id:
                return (key, entry)
        return None

    def list_testids(self, layout: dict | None = None) -> list[str]:
        """List all data-testid values in the current layout (debug helper)."""
        if layout is None:
            layout = self.get_layout()
        return [k for k in layout if isinstance(layout[k], dict) and layout[k].get("tid")]

    def assert_state(self, condition: str, expected, **kwargs) -> dict:
        """Assert a UI condition (tab_active, knob_value, element_visible, element_exists)."""
        return self._send_and_wait("assert", condition=condition, expected=expected, **kwargs)

    def parallel(self, *commands: dict) -> dict:
        """Execute multiple commands in parallel."""
        return self._send_and_wait("parallel", commands=list(commands))

    @_locked
    def reconnect(self, timeout: float = 90.0) -> None:
        """New connection after the engine was restarted. The UI reconnects by
        itself a few seconds later; wait until its test harness answers again.
        A failed attempt closes its socket: connections left open and unread
        use up the client slots of the engine."""
        try:
            self._sock.close()
        except Exception:
            pass
        deadline = time.monotonic() + timeout
        while True:
            try:
                self._sock = self._ws_connect()
                self._verify_harness()
                self._start_idle_reader()
                return
            except Exception:
                try:
                    self._sock.close()
                except Exception:
                    pass
                if time.monotonic() > deadline:
                    raise
                time.sleep(3.0)

    @_locked
    def reload(self) -> None:
        """Reload the UI page in the existing GTK window (picks up new dist/ without restart)."""
        self._ws_send({"cmd": "ui_test", "action": "reload"})
        import time; time.sleep(2)
        # Reconnect since the page reload kills the WS connection
        self._sock.close()
        self._sock = self._ws_connect()
        self._verify_harness()
        self._start_idle_reader()

    def screenshot(
        self,
        name: str = "screenshot",
        *,
        selector: str | None = None,
        scale: float = 1.0,
    ) -> str:
        """Capture a screenshot.
        Full-window screenshots stay on the native GTK path after explicitly
        hiding the animated test cursor. Area/scale captures use the
        TestHarness capture path."""
        if selector is None and scale == 1.0:
            self._send_and_wait("hide_cursor")
            return self._native_screenshot(name)

        result = self._send_and_wait("screenshot", name=name, selector=selector, scale=scale)
        path = result.get("path", "")
        if not path:
            raise TestError("Screenshot returned empty path")
        return path

    def _native_screenshot(self, name: str) -> str:
        ctl = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        ctl.settimeout(20.0)
        try:
            # The window's own control port (one a window, #538): 9099 unless
            # the window was started with --ui-ctl-port / WORLDSYNTH_UI_CTL_PORT.
            ctl.connect(("127.0.0.1", ui_ctl_port()))
            # It takes only who brings the token, as the engine does.
            from audio_ears.core.engine_token import handshake_refused, ws_path
            key = base64.b64encode(os.urandom(16)).decode()
            ctl.sendall(
                f"GET {ws_path(self.host)} HTTP/1.1\r\n"
                f"Host: 127.0.0.1:9091\r\n"
                f"Upgrade: websocket\r\n"
                f"Connection: Upgrade\r\n"
                f"Sec-WebSocket-Key: {key}\r\n"
                f"Sec-WebSocket-Version: 13\r\n"
                f"\r\n".encode()
            )
            resp = ctl.recv(4096)
            if refused := handshake_refused(resp):
                raise ConnectionError(f"the window's control server refused the test client: {refused}")

            cmd = json.dumps({"cmd": "gtk_screenshot", "id_str": name}).encode()
            frame = bytearray([0x81])
            mk = os.urandom(4)
            frame.append(0x80 | len(cmd))
            frame.extend(mk)
            frame.extend(bytearray(b ^ mk[i % 4] for i, b in enumerate(cmd)))
            ctl.sendall(frame)

            deadline = time.monotonic() + 20.0
            while time.monotonic() < deadline:
                try:
                    h = ctl.recv(2)
                    if len(h) < 2:
                        continue
                    length = h[1] & 0x7F
                    if length == 126:
                        length = struct.unpack(">H", ctl.recv(2))[0]
                    elif length == 127:
                        length = struct.unpack(">Q", ctl.recv(8))[0]
                    payload = bytearray()
                    while len(payload) < length:
                        payload.extend(ctl.recv(min(length - len(payload), 65536)))
                    msg = json.loads(payload.decode())
                    if msg.get("ok"):
                        path = msg.get("path", "")
                        if not path:
                            raise TestError("Native screenshot returned empty path")
                        # A window at another engine took it: not this test's picture.
                        foreign = picture_of_another_engine(msg.get("ws_url"), self.port)
                        if foreign:
                            raise TestError(foreign)
                        return path
                    if msg.get("error"):
                        raise TestError(f"Screenshot failed: {msg['error']}")
                except socket.timeout:
                    break
            raise TimeoutError("Screenshot timeout")
        finally:
            ctl.close()

    def capture_animation(self, selector: str | None = None, frames: int = 10,
                          interval_ms: int = 100, name: str = "anim",
                          scale: float = 1.0, probe: bool = False) -> list[str]:
        """Capture N screenshots for animation analysis. Returns list of paths."""
        kwargs: dict = {"frames": frames, "interval_ms": interval_ms, "name": name, "scale": scale}
        if selector:
            kwargs["selector"] = selector
        if probe:
            kwargs["probe"] = True
        result = self._send_and_wait("capture_animation", **kwargs)
        existing_paths = result.get("paths", [])
        if existing_paths:
            return list(existing_paths)
        paths = []
        os.makedirs(SCREENSHOT_DIR, exist_ok=True)
        ts = int(time.time())
        for i, frame_b64 in enumerate(result.get("frames", [])):
            data = base64.b64decode(frame_b64)
            ext = "jpg" if data.startswith(b"\xff\xd8") else "png"
            path = f"{SCREENSHOT_DIR}/{name}_{ts}_{i:03d}.{ext}"
            with open(path, "wb") as f:
                f.write(data)
            paths.append(path)
        return paths

    def measure_animation(self, selector: str = "canvas", duration_ms: int = 1000,
                          probe: bool = False) -> dict:
        """Measure animation metrics (raf_count, avg_frame_ms)."""
        kwargs = {"selector": selector, "duration_ms": duration_ms}
        if probe:
            kwargs["probe"] = True
        return self._send_and_wait("measure_animation", **kwargs)

    def note_via_ui(self, note_name: str = "C4", duration_ms: int = 1000) -> dict:
        """Play a note by pressing a keyboard key in the UI (pointerdown/up). More realistic than direct WS."""
        return self._send_and_wait(
            "note_via_ui",
            timeout=duration_ms / 1000.0 + TIMEOUT,
            note_name=note_name,
            duration_ms=duration_ms,
        )

    def record_start(self) -> dict:
        """Start recording UI interactions."""
        return self._send_and_wait("record_start")

    def record_stop(self, name: str = "recording") -> dict:
        """Stop recording, save to tests/{name}_{time}.json (`path` in the answer). Returns recorded events."""
        return self._send_and_wait("record_stop", name=name)

    def replay(self, events: list[dict] | str) -> dict:
        """Replay recorded events. Pass list of events or path to JSON file."""
        if isinstance(events, str):
            with open(events) as f:
                data = json.load(f)
                events = data.get("events", data)
        return self._send_and_wait("replay", commands=events)

    def ws_log_start(self, filter: str = "set_param") -> dict:
        """Start logging WS traffic (filtered)."""
        return self._send_and_wait("ws_log_start", filter=filter)

    def ws_log_stop(self) -> dict:
        """Stop logging and return captured messages."""
        return self._send_and_wait("ws_log_stop")

    def close(self) -> None:
        """Close the WebSocket connection."""
        stop = getattr(self, "_stop_reader", None)
        if stop is not None:
            stop.set()
        with self._io_lock:
            self._sock.close()


# ── CLI Test Runners ─────────────────────────────────────────────


def smoke_test():
    """Quick 5-point check (~5s)."""
    print("=== SMOKE TEST ===")
    t0 = time.monotonic()
    c = UITestClient()
    results = []

    # 1. Connection OK (already verified by __init__)
    results.append(("Connection", True))
    print("  [1/5] Connection .......... PASS")

    # 2. get_state returns valid data
    try:
        state = c.get_state()
        ok = isinstance(state, dict) and "knobs" in state
        results.append(("get_state", ok))
        print(f"  [2/5] get_state ........... {'PASS' if ok else 'FAIL'}")
    except Exception as e:
        results.append(("get_state", False))
        print(f"  [2/5] get_state ........... FAIL: {e}")

    # 3. Click the actual LFO drawer tab (text "LFO" is ambiguous in the layout)
    try:
        c.click(testid="tab-lfo-lfo")
        results.append(("click", True))
        print("  [3/5] click(LFO) ......... PASS")
    except Exception as e:
        results.append(("click", False))
        print(f"  [3/5] click(LFO) ......... FAIL: {e}")

    # 4. Set knob
    try:
        c.set_knob(testid="knob-lfo-rate", value=1.0)
        results.append(("set_knob", True))
        print("  [4/5] set_knob(LFO Rate=1.0) PASS")
    except Exception as e:
        results.append(("set_knob", False))
        print(f"  [4/5] set_knob(LFO Rate=1.0) FAIL: {e}")

    # 5. Assert the set_knob command reached the concrete control
    try:
        state = c.get_state()
        value = state.get("knobs", {}).get("LFO Rate")
        ok = value is not None and abs(float(value) - 1.0) < 0.01
        if not ok:
            raise AssertionError(f"LFO Rate knob not updated: {value}")
        results.append(("assert", True))
        print("  [5/5] assert(knob value) .. PASS")
    except Exception as e:
        results.append(("assert", False))
        print(f"  [5/5] assert(knob value) .. FAIL: {e}")

    c.close()
    elapsed = time.monotonic() - t0
    passed = sum(1 for _, ok in results if ok)
    print(f"\n  {passed}/{len(results)} PASS ({elapsed:.1f}s)")
    return 0 if passed == len(results) else 1


def unit_test():
    """Full unit test suite for all actions."""
    print("=== UNIT TESTS ===")
    t0 = time.monotonic()
    c = UITestClient()
    passed = 0
    failed = 0
    total = 0

    def check(name: str, fn):
        nonlocal passed, failed, total
        total += 1
        try:
            fn()
            passed += 1
            print(f"  PASS  {name}")
        except Exception as e:
            failed += 1
            print(f"  FAIL  {name}: {e}")

    # CLICK tests
    check("CLICK-1: click by text", lambda: c.click(text="LFO"))
    check("CLICK-2: click by selector", lambda: c.click(selector='[role="tab"]'))
    check("CLICK-3: click error on missing", lambda: _expect_error(c, "click", text="NONEXISTENT_BUTTON_XYZ"))

    # KNOB tests
    c.ws_log_start("set_param")
    check("KNOB-1: set_knob by testid", lambda: c.set_knob(testid="knob-lfo-rate", value=5.0))
    time.sleep(0.2)
    check("KNOB-2: knob sends param via WS", lambda: _check_knob_ws_log(c, 5.0))
    check("KNOB-3: knob error on missing", lambda: _expect_error(c, "set_knob", testid="knob-fake-knob-xyz", value=1.0))

    # SELECT tests
    check("SEL-1: select dropdown", lambda: c.select(label="LFO Waveform", value="Saw"))

    # STATE tests
    check("STATE-1: get_state returns dict", lambda: _check_state_dict(c))
    check("STATE-2: assert tab_active", lambda: c.assert_state("tab_active", "LFO"))
    check("STATE-3: assert element_exists", lambda: c.assert_state("element_exists", True, selector=".lfo-section"))

    # DRAW tests
    check("DRAW-1: draw points", lambda: c.click(text="DRAW"))
    check("DRAW-2: draw triangle", lambda: c.draw(points=[[0, 0.5], [0.25, 0], [0.5, 1], [0.75, 0], [1, 0.5]]))

    # NOTE tests
    check("NOTE-1: note_on", lambda: c.note_on(60, 100))
    check("NOTE-2: note_off", lambda: c.note_off(60))
    check("NOTE-3: chord", lambda: c.chord([60, 64, 67], 100))
    time.sleep(0.3)
    check("NOTE-4: all notes off", lambda: [c.note_off(n) for n in [60, 64, 67]])

    # WS LOG tests
    check("WSL-1: ws_log_start", lambda: c.ws_log_start("set_param"))
    check("WSL-2: ws_log_stop has entries", lambda: _check_ws_log(c))

    # RECORD/REPLAY tests
    check("REC-1: record/replay persists and replays", lambda: _check_record_replay(c))

    # ERROR tests
    check("ERR-1: error raises TestError", lambda: _expect_error(c, "click", text="IMPOSSIBLE_ELEMENT"))

    # SCREENSHOT tests
    check("SS-1: screenshot returns path", lambda: _check_screenshot(c))
    check("SS-2: section screenshot", lambda: _check_section_screenshot(c))

    c.close()
    elapsed = time.monotonic() - t0
    print(f"\n  {passed}/{total} PASS, {failed} FAIL ({elapsed:.1f}s)")
    return 0 if failed == 0 else 1


def _expect_error(c: UITestClient, action: str, **kwargs):
    """Expect a TestError to be raised."""
    try:
        c._send_and_wait(action, **kwargs)
        raise AssertionError(f"Expected TestError for {action}, but got success")
    except TestError:
        pass  # Expected


def _check_knob_state(c: UITestClient, label: str, expected: float):
    state = c.get_state()
    actual = state.get("knobs", {}).get(label)
    if actual is None:
        raise AssertionError(f"Knob '{label}' not found in state")
    if abs(actual - expected) > 0.1:
        raise AssertionError(f"Knob '{label}' = {actual}, expected {expected}")


def _check_knob_ws_log(c: UITestClient, expected_value: float):
    result = c.ws_log_stop()
    log = result.get("log", [])
    for entry in log:
        val = entry.get("value", -999)
        if entry.get("type") == "set_param" and abs(val - expected_value) < 0.5:
            return  # Found
    raise AssertionError(f"No set_param with value ~{expected_value} in WS log: {log}")


def _check_state_dict(c: UITestClient):
    state = c.get_state()
    if not isinstance(state, dict):
        raise AssertionError(f"State is not dict: {type(state)}")
    for key in ["knobs", "active_buttons", "selects"]:
        if key not in state:
            raise AssertionError(f"State missing key: {key}")


def _check_ws_log(c: UITestClient):
    # The rate knob is on the LFO tab; the DRAW tests before left DRAW open.
    # Inside the check: a knob not found fails this check, not the whole run.
    c.click(testid="tab-lfo-lfo")
    c.set_knob(testid="knob-lfo-rate", value=3.0)
    result = c.ws_log_stop()
    log = result.get("log", [])
    if len(log) == 0:
        raise AssertionError("WS log is empty — expected at least 1 set_param entry")


def _check_record_replay(c: UITestClient):
    result = c.record_start()
    if not result.get("ok"):
        raise AssertionError(f"record_start failed: {result}")

    c.click(testid="tab-lfo-lfo")  # the text "LFO" is ambiguous in the layout
    c.set_knob(testid="knob-lfo-rate", value=4.0)

    stop = c.record_stop(name="unit_test_recording")
    path = stop.get("path")
    if not path:
        raise AssertionError(f"record_stop returned no path: {stop}")
    if not os.path.exists(path):
        raise AssertionError(f"recording file not found: {path}")

    with open(path, encoding="utf-8") as f:
        payload = json.load(f)

    events = payload.get("events", [])
    if len(events) < 2:
        raise AssertionError(f"recording has too few events: {events}")

    replay = c.replay(events)
    if replay.get("count") != len(events):
        raise AssertionError(f"replay count mismatch: {replay} vs {len(events)}")


def _check_screenshot(c: UITestClient):
    path = c.screenshot(name="unit_test_ss")
    if not path:
        raise AssertionError("Screenshot returned empty path")
    if not os.path.exists(path):
        raise AssertionError(f"Screenshot file not found: {path}")
    size = os.path.getsize(path)
    if size < 1000:
        raise AssertionError(f"Screenshot too small: {size} bytes")


def _check_section_screenshot(c: UITestClient):
    path = c.screenshot(name="unit_test_lfo", selector=".lfo-section")
    if not path:
        raise AssertionError("Section screenshot returned empty path")
    if not os.path.exists(path):
        raise AssertionError(f"Screenshot file not found: {path}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="WorldSynth UI Test Client")
    parser.add_argument("--smoke", action="store_true", help="Run 5-point smoke test (<5s)")
    parser.add_argument("--unit", action="store_true", help="Run full unit test suite")
    parser.add_argument("--host", default=WS_HOST, help="Engine WS host")
    parser.add_argument("--port", type=int, default=WS_PORT, help="Engine WS port")
    args = parser.parse_args()

    WS_HOST = args.host
    WS_PORT = args.port

    if args.smoke:
        sys.exit(smoke_test())
    elif args.unit:
        sys.exit(unit_test())
    else:
        print("Usage: python3 ui_test.py --smoke | --unit")
        print("  --smoke  Quick 5-point check (<5s)")
        print("  --unit   Full unit test suite")
        sys.exit(0)
