#!/usr/bin/env python3
"""A CLAP host of a few lines that opens the plugin's window and turns a knob in it (#524).

Before Bitwig: what a host does with the window, on a machine with an X
server (XWayland on the development desktop: DISPLAY=:0 and its XAUTHORITY).

  scripts/clap-gui-probe.py zig-out/lib/worldsynth.clap

1. load the plugin, init, activate (48 kHz), start processing; a thread
   calls process() every 5 ms and keeps every event the plugin sends out
2. a window of its own as the host's, gui.create / set_parent / show
3. the plugin's window must be in it when set_parent and show return (as
   Bitwig checks), the UI must hang in that one (XQueryTree) and get the size set
4. through the window's test harness (the token of the instance is read
   from the window's environment, as only its user can): a knob dragged
   with the pointer, and the host must see GESTURE_BEGIN, the values,
   GESTURE_END for that parameter
5. a preset loaded as from the host's browser, its recording missing: the
   window must show its value, its name and the mark, the host's log must
   name the file
6. gui.set_size: the window must follow; gui.destroy: it must end
7. a window opened after the load must show the same; the state saved before
   it (a project, a step of the host's undo) must bring the value back and
   take name and mark away

Prints one line a check and ends with 1 if one fails.
"""
import ctypes as C
import json
import os
import pathlib
import sys
import tempfile
import threading
import time

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

# ── CLAP structures (clap 1.2) ──────────────────────────────────────
class Version(C.Structure):
    _fields_ = [("major", C.c_uint32), ("minor", C.c_uint32), ("revision", C.c_uint32)]

class Host(C.Structure):
    pass

HOST_FN = C.CFUNCTYPE(None, C.POINTER(Host))
HOST_EXT = C.CFUNCTYPE(C.c_void_p, C.POINTER(Host), C.c_char_p)
Host._fields_ = [("clap_version", Version), ("host_data", C.c_void_p), ("name", C.c_char_p), ("vendor", C.c_char_p),
                 ("url", C.c_char_p), ("version", C.c_char_p), ("get_extension", HOST_EXT),
                 ("request_restart", HOST_FN), ("request_process", HOST_FN), ("request_callback", HOST_FN)]

class HostParams(C.Structure):
    _fields_ = [("rescan", C.CFUNCTYPE(None, C.POINTER(Host), C.c_uint32)),
                ("clear", C.CFUNCTYPE(None, C.POINTER(Host), C.c_uint32, C.c_uint32)),
                ("request_flush", HOST_FN)]

class HostLog(C.Structure):
    _fields_ = [("log", C.CFUNCTYPE(None, C.POINTER(Host), C.c_int32, C.c_char_p))]

class Entry(C.Structure):
    _fields_ = [("clap_version", Version), ("init", C.CFUNCTYPE(C.c_bool, C.c_char_p)),
                ("deinit", C.CFUNCTYPE(None)), ("get_factory", C.CFUNCTYPE(C.c_void_p, C.c_char_p))]

class Descriptor(C.Structure):
    _fields_ = [("clap_version", Version), ("id", C.c_char_p), ("name", C.c_char_p), ("vendor", C.c_char_p),
                ("url", C.c_char_p), ("manual_url", C.c_char_p), ("support_url", C.c_char_p),
                ("version", C.c_char_p), ("description", C.c_char_p), ("features", C.POINTER(C.c_char_p))]

class Plugin(C.Structure):
    pass

P = C.POINTER(Plugin)
Plugin._fields_ = [("desc", C.POINTER(Descriptor)), ("plugin_data", C.c_void_p),
                   ("init", C.CFUNCTYPE(C.c_bool, P)), ("destroy", C.CFUNCTYPE(None, P)),
                   ("activate", C.CFUNCTYPE(C.c_bool, P, C.c_double, C.c_uint32, C.c_uint32)),
                   ("deactivate", C.CFUNCTYPE(None, P)), ("start_processing", C.CFUNCTYPE(C.c_bool, P)),
                   ("stop_processing", C.CFUNCTYPE(None, P)), ("reset", C.CFUNCTYPE(None, P)),
                   ("process", C.CFUNCTYPE(C.c_int32, P, C.c_void_p)),
                   ("get_extension", C.CFUNCTYPE(C.c_void_p, P, C.c_char_p)), ("on_main_thread", C.CFUNCTYPE(None, P))]

class Factory(C.Structure):
    pass

Factory._fields_ = [("get_plugin_count", C.CFUNCTYPE(C.c_uint32, C.POINTER(Factory))),
                    ("get_plugin_descriptor", C.CFUNCTYPE(C.POINTER(Descriptor), C.POINTER(Factory), C.c_uint32)),
                    ("create_plugin", C.CFUNCTYPE(P, C.POINTER(Factory), C.POINTER(Host), C.c_char_p))]

class Window(C.Structure):
    _fields_ = [("api", C.c_char_p), ("handle", C.c_uint64)]

class Gui(C.Structure):
    _fields_ = [("is_api_supported", C.CFUNCTYPE(C.c_bool, P, C.c_char_p, C.c_bool)),
                ("get_preferred_api", C.c_void_p),
                ("create", C.CFUNCTYPE(C.c_bool, P, C.c_char_p, C.c_bool)),
                ("destroy", C.CFUNCTYPE(None, P)),
                ("set_scale", C.CFUNCTYPE(C.c_bool, P, C.c_double)),
                ("get_size", C.CFUNCTYPE(C.c_bool, P, C.POINTER(C.c_uint32), C.POINTER(C.c_uint32))),
                ("can_resize", C.c_void_p), ("get_resize_hints", C.c_void_p), ("adjust_size", C.c_void_p),
                ("set_size", C.CFUNCTYPE(C.c_bool, P, C.c_uint32, C.c_uint32)),
                ("set_parent", C.CFUNCTYPE(C.c_bool, P, C.POINTER(Window))),
                ("set_transient", C.c_void_p), ("suggest_title", C.c_void_p),
                ("show", C.CFUNCTYPE(C.c_bool, P)), ("hide", C.CFUNCTYPE(C.c_bool, P))]

class PresetLoad(C.Structure):
    _fields_ = [("from_location", C.CFUNCTYPE(C.c_bool, P, C.c_uint32, C.c_char_p, C.c_char_p))]

class Stream(C.Structure):
    """clap_istream and clap_ostream: one function, the bytes and how many of them."""

STREAM_FN = C.CFUNCTYPE(C.c_int64, C.POINTER(Stream), C.c_void_p, C.c_uint64)
Stream._fields_ = [("ctx", C.c_void_p), ("move", STREAM_FN)]

class State(C.Structure):
    _fields_ = [("save", C.CFUNCTYPE(C.c_bool, P, C.POINTER(Stream))), ("load", C.CFUNCTYPE(C.c_bool, P, C.POINTER(Stream)))]

class Header(C.Structure):
    _fields_ = [("size", C.c_uint32), ("time", C.c_uint32), ("space_id", C.c_uint16), ("type", C.c_uint16), ("flags", C.c_uint32)]

class ParamValue(C.Structure):
    _fields_ = [("header", Header), ("param_id", C.c_uint32), ("cookie", C.c_void_p), ("note_id", C.c_int32),
                ("port_index", C.c_int16), ("channel", C.c_int16), ("key", C.c_int16), ("value", C.c_double)]

class Gesture(C.Structure):
    _fields_ = [("header", Header), ("param_id", C.c_uint32)]

class InEvents(C.Structure):
    pass

InEvents._fields_ = [("ctx", C.c_void_p), ("size", C.CFUNCTYPE(C.c_uint32, C.POINTER(InEvents))),
                     ("get", C.CFUNCTYPE(C.c_void_p, C.POINTER(InEvents), C.c_uint32))]

class OutEvents(C.Structure):
    pass

OutEvents._fields_ = [("ctx", C.c_void_p), ("try_push", C.CFUNCTYPE(C.c_bool, C.POINTER(OutEvents), C.POINTER(Header)))]

class AudioBuffer(C.Structure):
    _fields_ = [("data32", C.POINTER(C.POINTER(C.c_float))), ("data64", C.c_void_p), ("channel_count", C.c_uint32),
                ("latency", C.c_uint32), ("constant_mask", C.c_uint64)]

class Process(C.Structure):
    _fields_ = [("steady_time", C.c_int64), ("frames_count", C.c_uint32), ("transport", C.c_void_p),
                ("audio_inputs", C.c_void_p), ("audio_outputs", C.POINTER(AudioBuffer)),
                ("audio_inputs_count", C.c_uint32), ("audio_outputs_count", C.c_uint32),
                ("in_events", C.POINTER(InEvents)), ("out_events", C.POINTER(OutEvents))]

GESTURE_BEGIN, GESTURE_END, PARAM_VALUE = 7, 8, 5

# ── Xlib ────────────────────────────────────────────────────────────
X = C.CDLL("libX11.so.6")
X.XOpenDisplay.restype = C.c_void_p
X.XOpenDisplay.argtypes = [C.c_char_p]
X.XDefaultRootWindow.restype = C.c_ulong
X.XDefaultRootWindow.argtypes = [C.c_void_p]
X.XCreateSimpleWindow.restype = C.c_ulong
X.XCreateSimpleWindow.argtypes = [C.c_void_p, C.c_ulong, C.c_int, C.c_int, C.c_uint, C.c_uint, C.c_uint, C.c_ulong, C.c_ulong]
X.XMapWindow.argtypes = [C.c_void_p, C.c_ulong]
X.XFlush.argtypes = [C.c_void_p]
X.XQueryTree.argtypes = [C.c_void_p, C.c_ulong, C.POINTER(C.c_ulong), C.POINTER(C.c_ulong), C.POINTER(C.POINTER(C.c_ulong)), C.POINTER(C.c_uint)]
X.XFree.argtypes = [C.c_void_p]

class XWindowAttributes(C.Structure):
    _fields_ = [("x", C.c_int), ("y", C.c_int), ("width", C.c_int), ("height", C.c_int), ("rest", C.c_byte * 256)]

X.XGetWindowAttributes.argtypes = [C.c_void_p, C.c_ulong, C.POINTER(XWindowAttributes)]


def children(dpy, win):
    root, parent, kids, n = C.c_ulong(), C.c_ulong(), C.POINTER(C.c_ulong)(), C.c_uint()
    X.XQueryTree(dpy, win, C.byref(root), C.byref(parent), C.byref(kids), C.byref(n))
    out = [kids[i] for i in range(n.value)]
    if n.value:
        X.XFree(kids)
    return out


def size_of(dpy, win):
    attrs = XWindowAttributes()
    X.XGetWindowAttributes(dpy, win, C.byref(attrs))
    return attrs.width, attrs.height


failures = []


def window_pids(container):
    """The window's programs hung into `container`, from /proc (not pgrep -f)."""
    want = ["--x11-parent", str(container)]
    pids = []
    for d in pathlib.Path("/proc").iterdir():
        if not d.name.isdigit():
            continue
        try:
            args = d.joinpath("cmdline").read_bytes().decode(errors="replace").split("\0")
        except OSError:
            continue
        if any(args[i:i + 2] == want for i in range(len(args) - 1)):
            pids.append(d.name)
    return pids


def check(name, ok, detail=""):
    print(f"{'PASS' if ok else 'FAIL'}  {name}{(': ' + detail) if detail else ''}", flush=True)
    if not ok:
        failures.append(name)


def until(cond, seconds):
    end = time.time() + seconds
    while time.time() < end:
        value = cond()
        if value:
            return value
        time.sleep(0.1)
    return cond()


def window_access(container):
    """Environment and server address of the window's program in `container`."""
    pids = window_pids(container)
    if not pids:
        return pids, {}, [], ""
    env = dict(kv.split("=", 1) for kv in pathlib.Path(f"/proc/{pids[0]}/environ").read_bytes().decode().split("\0") if "=" in kv)
    cmdline = pathlib.Path(f"/proc/{pids[0]}/cmdline").read_bytes().decode().split("\0")
    return pids, env, cmdline, cmdline[cmdline.index("--ws-url") + 1] if "--ws-url" in cmdline else ""


def window_client(port):
    """A client of the window's test harness, once its UI answers; None after 20 s."""
    from ui_test import UITestClient
    for _ in range(40):
        client = None
        try:
            client = UITestClient(host="127.0.0.1", port=port)
            client.control_state([CUTOFF_KNOB])
            return client
        except Exception:
            if client:
                client.close()
            time.sleep(0.5)
    return None


CUTOFF, CUTOFF_KNOB = 31, "knob-filter-cutoff"  # layer A's filter_cutoff, as the host knows it
NAME, MARK = "label-preset-current", "label-preset-warning"


def preset_shown(client, cutoff, name, mark):
    """Whether the window shows this cutoff, this name and the mark beside it or none; what it shows."""
    def text(state):
        return ((state or {}).get("text") or "").strip()
    state = {}

    def there():
        state.update(client.control_state([CUTOFF_KNOB, NAME, MARK]))
        value = (state[CUTOFF_KNOB] or {}).get("value")
        return value is not None and abs(value - cutoff) < 1 and name in text(state[NAME]) and bool(state[MARK]) == mark
    return until(there, 5), f"cutoff {(state[CUTOFF_KNOB] or {}).get('value')}, name {text(state[NAME])!r}, mark {text(state[MARK])!r}"


def save_state(plugin, state):
    kept = bytearray()

    def write(_s, data, n):
        kept.extend(C.string_at(data, n))
        return n
    return state.save(plugin, C.byref(Stream(None, STREAM_FN(write)))), bytes(kept)


def load_state(plugin, state, kept):
    at = [0]

    def read(_s, data, n):
        piece = kept[at[0]:at[0] + n]
        C.memmove(data, piece, len(piece))
        at[0] += len(piece)
        return len(piece)
    return state.load(plugin, C.byref(Stream(None, STREAM_FN(read))))


def main():
    path = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else ROOT / "zig-out/lib/worldsynth.clap").resolve()
    lib = C.CDLL(str(path))
    entry = Entry.in_dll(lib, "clap_entry")
    check("entry init", entry.init(str(path).encode()))
    factory = C.cast(entry.get_factory(b"clap.plugin-factory"), C.POINTER(Factory))
    desc = factory.contents.get_plugin_descriptor(factory, 0)

    flushes = [0]
    params = HostParams(C.CFUNCTYPE(None, C.POINTER(Host), C.c_uint32)(lambda h, f: None),
                        C.CFUNCTYPE(None, C.POINTER(Host), C.c_uint32, C.c_uint32)(lambda h, i, f: None),
                        HOST_FN(lambda h: flushes.__setitem__(0, flushes[0] + 1)))

    logged = []
    log = HostLog(HostLog._fields_[0][1](lambda _h, severity, text: logged.append((severity, text.decode()))))

    def host_ext(_h, name):
        ext = {b"clap.params": params, b"clap.log": log}.get(name)
        return C.cast(C.pointer(ext), C.c_void_p).value if ext is not None else None

    keep = [HOST_EXT(host_ext), HOST_FN(lambda h: None), HOST_FN(lambda h: None), HOST_FN(lambda h: None)]
    host = Host(Version(1, 2, 7), None, b"clap-gui-probe", b"worldsynth", b"", b"1", *keep)
    plugin = factory.contents.create_plugin(factory, C.byref(host), desc.contents.id)
    check("create and init", bool(plugin) and plugin.contents.init(plugin))
    check("activate", plugin.contents.activate(plugin, 48000.0, 32, 1024))
    check("start processing", plugin.contents.start_processing(plugin))

    # The audio thread of this host: process() every 5 ms, every event kept.
    events = []
    lock = threading.Lock()

    def push(_list, header):
        h = header.contents
        if h.type in (GESTURE_BEGIN, GESTURE_END):
            pid = C.cast(header, C.POINTER(Gesture)).contents.param_id
            value = None
        elif h.type == PARAM_VALUE:
            pv = C.cast(header, C.POINTER(ParamValue)).contents
            pid, value = pv.param_id, pv.value
        else:
            return True
        with lock:
            events.append((h.type, pid, value))
        return True

    push_fn = OutEvents._fields_[1][1](push)
    out = OutEvents(None, push_fn)
    # One value of the host at a time (automation): set host_value[0] to (id, value).
    host_value = [None]
    host_event = ParamValue(Header(C.sizeof(ParamValue), 0, 0, PARAM_VALUE, 0), 0, None, -1, -1, -1, -1, 0.0)

    def in_size(_l):
        return 1 if host_value[0] is not None else 0

    def in_get(_l, _i):
        pid, value = host_value[0]
        host_event.param_id, host_event.value = pid, value
        host_value[0] = None
        return C.cast(C.pointer(host_event), C.c_void_p).value

    in_size_fn, in_get_fn = InEvents._fields_[1][1](in_size), InEvents._fields_[2][1](in_get)
    in_events = InEvents(None, in_size_fn, in_get_fn)
    frames = 256
    left, right = (C.c_float * 1024)(), (C.c_float * 1024)()
    chans = (C.POINTER(C.c_float) * 2)(C.cast(left, C.POINTER(C.c_float)), C.cast(right, C.POINTER(C.c_float)))
    audio = AudioBuffer(chans, None, 2, 0, 0)
    proc = Process(0, frames, None, None, C.pointer(audio), 0, 1, C.pointer(in_events), C.pointer(out))
    running = [True]

    def audio_thread():
        while running[0]:
            plugin.contents.process(plugin, C.cast(C.pointer(proc), C.c_void_p))
            proc.steady_time += proc.frames_count
            time.sleep(0.005)

    t = threading.Thread(target=audio_thread, daemon=True)
    t.start()

    dpy = X.XOpenDisplay(None)
    check("X display", bool(dpy), os.environ.get("DISPLAY", "?"))
    parent = X.XCreateSimpleWindow(dpy, X.XDefaultRootWindow(dpy), 0, 0, 1600, 1000, 0, 0, 0)
    X.XMapWindow(dpy, parent)
    X.XFlush(dpy)

    gui = C.cast(plugin.contents.get_extension(plugin, b"clap.gui"), C.POINTER(Gui)).contents
    check("gui x11 supported", gui.is_api_supported(plugin, b"x11", False))
    check("gui create", gui.create(plugin, b"x11", False))
    w, h = C.c_uint32(), C.c_uint32()
    gui.get_size(plugin, C.byref(w), C.byref(h))
    check("gui size", (w.value, h.value) == (1600, 1000), f"{w.value}x{h.value}")
    started = time.monotonic()
    check("gui set_parent", gui.set_parent(plugin, C.byref(Window(b"x11", parent))))
    # What Bitwig checks, and when: a window of the plugin in the host's,
    # right when set_parent and show return (not seconds later, when the
    # window's program is up; Bitwig threw 3 of 18 openings away for that).
    at_parent = children(dpy, parent)
    check("the plugin's window is in the host's when set_parent returns", len(at_parent) == 1,
          f"{at_parent} after {1000 * (time.monotonic() - started):.0f} ms")
    check("gui show", gui.show(plugin))
    at_show = children(dpy, parent)
    check("and when show returns", len(at_show) == 1, f"{at_show}")
    container = at_show[0] if at_show else None
    if container:
        check("the plugin's window at the size asked for", size_of(dpy, container) == (1600, 1000), f"{size_of(dpy, container)}")

    # The window's program hangs into the plugin's window, when it is up.
    child_win = until(lambda: (children(dpy, container) or [None])[0], 20) if container else None
    check("the UI hangs in the plugin's window", child_win is not None,
          f"child {child_win} after {time.monotonic() - started:.1f} s")
    if child_win:
        check("at the size the plugin was asked for", until(lambda: size_of(dpy, child_win) == (1600, 1000), 10), f"{size_of(dpy, child_win)}")

    # The window's program and its token (only its user can read its environment).
    pids, env, cmdline, url = window_access(container)
    check("the window's program runs", len(pids) == 1, " ".join(pids))
    check("the token is not on the command line", env.get("WORLDSYNTH_WS_TOKEN", "x") not in " ".join(cmdline))
    port = int(url.rsplit(":", 1)[1]) if url else 0
    os.environ.update({"WORLDSYNTH_WS_HOST": "127.0.0.1", "WORLDSYNTH_WS_PORT": str(port), "WORLDSYNTH_WS_TOKEN": env.get("WORLDSYNTH_WS_TOKEN", "")})

    # The load in the window (#524): the metering frame of the instance's
    # server carries the frames of the last block and the longest block,
    # as the standalone's does; with 0 frames the window said "unknown".
    import struct
    from audio_ears.core.ws import ws_connect
    runtime_at = 4160 + 3 * 128 * 4  # ws_server.zig METERING_RUNTIME_AT
    words, cpu = None, None

    def binary_frame(sock, deadline):
        """The next binary frame (opcode 2) of the server; text frames are passed over."""
        def exactly(n):
            buf = b""
            while len(buf) < n:
                chunk = sock.recv(n - len(buf))
                if not chunk:
                    raise OSError("closed")
                buf += chunk
            return buf
        while time.monotonic() < deadline:
            head = exactly(2)
            length = head[1] & 0x7F
            if length == 126:
                length = struct.unpack(">H", exactly(2))[0]
            elif length == 127:
                length = struct.unpack(">Q", exactly(8))[0]
            data = exactly(length)
            if head[0] & 0x0F == 2:
                return data
        return None

    try:
        sock = ws_connect()
        sock.settimeout(2.0)
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline and words is None:
            data = binary_frame(sock, deadline)
            if data and len(data) >= runtime_at + 32:
                words = struct.unpack_from("<8I", data, runtime_at)
                cpu = struct.unpack_from("<f", data, 4112)[0]
        sock.close()
    except Exception as err:
        print(f"   metering: {err}", flush=True)
    check("the window's metering frame names the host's block (#524)", bool(words) and words[0] == frames and words[1] == 48000,
          f"frames {words[0]}, rate {words[1]}" if words else "no metering frame")
    check("and the longest block, from which the window reckons the load", bool(words) and words[3] > 0 and words[3] >= words[2],
          f"last {words[2]} ns, longest {words[3]} ns" if words else "")
    check("and the load it shows is a figure, not 0", cpu is not None and cpu > 0, f"cpu {cpu:.4f}" if cpu is not None else "")

    client = window_client(port)
    check("the window's UI answers through the instance's server", client is not None, url)
    if client:
        with lock:
            events.clear()
        client.drag("knob-filter-cutoff", "btn-header-init", capture=True)
        time.sleep(0.5)
        with lock:
            seen = list(events)
        mine = [e for e in seen if e[1] == CUTOFF]
        kinds = [e[0] for e in mine]
        check("a drag: GESTURE_BEGIN, values, GESTURE_END (#524 AC-2)",
              len(kinds) >= 3 and kinds[0] == GESTURE_BEGIN and kinds[-1] == GESTURE_END and PARAM_VALUE in kinds,
              " ".join({GESTURE_BEGIN: "begin", GESTURE_END: "end", PARAM_VALUE: "value"}[k] for k in kinds))
        values = [e[2] for e in mine if e[0] == PARAM_VALUE]
        check("the value the host is told is the knob's", bool(values), f"{values[-1]:.1f} Hz" if values else "")
        # The host automates: the window shows it (#442 AC-3).
        host_value[0] = (CUTOFF, 1234.5)
        shown = until(lambda: abs((client.control_state(["knob-filter-cutoff"]).get("knob-filter-cutoff") or {}).get("value", 0) - 1234.5) < 1, 5)
        state = client.control_state(["knob-filter-cutoff"]).get("knob-filter-cutoff")
        check("a value the host sets shows at the window's knob (#442 AC-3)", bool(shown), f"{state}")
        # The buffer is the host's: the row shows its size and takes no press.
        row = {e["testid"]: e for e in client.controls() if (e["testid"] or "").startswith("btn-buffer-")}
        on = [name for name, e in row.items() if e.get("pressed")]
        check("the buffer row shows the host's block", on == [f"btn-buffer-{frames}"], f"{on} of {len(row)}")
        check("and none of its buttons can be pressed", bool(row) and all(e["disabled"] for e in row.values()),
              f"open: {[name for name, e in row.items() if not e['disabled']]}")
        # A host plays any size: none of the buttons is 480, and the number beside them says it.
        now = lambda: (client.control_state(["label-buffer-now"])["label-buffer-now"] or {}).get("text")
        check("the size stands beside it", now() == f"{frames} smp", f"{now()}")
        proc.frames_count = 480
        check("and a size that is none of the buttons as well", bool(until(lambda: now() == "480 smp", 5)), f"{now()}")
        proc.frames_count = frames
        # The output stage is the player's choice here: off at first, the button switches it and the engine holds it.
        from audio_ears.core.ws import engine_param_values, ws_connect, ws_send_text
        for wanted in (1.0, 0.0):
            client.click(testid="btn-output-limit")
            time.sleep(0.5)
            name = (client.control_state(["label-preset-current"])["label-preset-current"] or {}).get("text", "")
            check("and the preset shown does not count as changed", bool(name) and "\u2022" not in name, name)
            if wanted:  # INIT, as a preset that says off, leaves what the player switched on
                engine = ws_connect()
                ws_send_text(engine, '{"cmd":"set_param","id":31,"val":700}')
                ws_send_text(engine, '{"cmd":"preset_load","id":0}')
                time.sleep(0.5)
                engine.close()
                held = engine_param_values([31, 271])
                check("INIT puts the cutoff back and leaves the limiter on", held.get(271) == 1.0 and held.get(31) != 700, f"{held}")
            button = client.control_state(["btn-output-limit"])["btn-output-limit"] or {}
            check(f"LIMITER switches the plugin's output stage {'on' if wanted else 'off'}",
                  engine_param_values([271]).get(271) == wanted and button.get("on") == (wanted == 1.0), f"{button}")
        client.screenshot("plugin-limit")
        host_value[0] = (271, 1.0)
        check("and follows the host's automation", bool(until(lambda: (client.control_state(["btn-output-limit"])["btn-output-limit"] or {}).get("on"), 5)))
        # INIT took the cutoff the host had set: again, as the state saved below has to bring it back.
        host_value[0] = (CUTOFF, 1234.5)
        check("the host's cutoff is there again", bool(until(lambda: abs(engine_param_values([CUTOFF]).get(CUTOFF, 0) - 1234.5) < 1, 5)))

    # A preset of the host's browser: nothing of it comes through the window.
    preset_load = C.cast(plugin.contents.get_extension(plugin, b"clap.preset-load/2"), C.POINTER(PresetLoad)).contents
    state_ext = C.cast(plugin.contents.get_extension(plugin, b"clap.state"), C.POINTER(State)).contents
    saved, before = save_state(plugin, state_ext)
    check("the host saves the state", saved and len(before) > 0, f"{len(before)} bytes")
    recording, name = "host-probe/none.wav", "A preset of the host"
    with tempfile.TemporaryDirectory() as folder:
        file = pathlib.Path(folder) / f"{name}.wsp"
        file.write_text(json.dumps({"worldsynth_preset": 3, "meta": {"name": name}, "layers": [
            {"params": {"osc1_engine": 13, "filter_cutoff": 432.0}, "samples": [recording, None, None]}]}))
        check("the host loads a preset of its browser", preset_load.from_location(plugin, 0, str(file).encode(), None))
    if client:
        check("the window shows its value, its name and the mark", *preset_shown(client, 432.0, name, True))
        check("and the limiter, which the host switched on, is on still", engine_param_values([271]).get(271) == 1.0, f"{engine_param_values([271])}")
        client.close()
    check("the host's log names the recording that is missing", [severity for severity, text in logged if recording in text] == [2], f"{logged}")

    check("gui set_size", gui.set_size(plugin, 1280, 800))
    if container:
        check("the plugin's window takes the size at once", size_of(dpy, container) == (1280, 800), f"{size_of(dpy, container)}")
    if child_win:
        check("the window follows the size", until(lambda: size_of(dpy, child_win) == (1280, 800), 10), f"{size_of(dpy, child_win)}")
    gui.hide(plugin)
    gui.destroy(plugin)
    ended = until(lambda: not window_pids(container), 5)
    check("gui destroy ends the window's program", ended)
    check("and takes the plugin's window out of the host's", until(lambda: not children(dpy, parent), 5), f"{children(dpy, parent)}")

    # A window that opens after the load, and a state the host brings back.
    check("the window opens again", gui.create(plugin, b"x11", False) and gui.set_parent(plugin, C.byref(Window(b"x11", parent))) and gui.show(plugin))
    container = (children(dpy, parent) or [None])[0]
    pids, env, _, url = until(lambda: (lambda got: got if got[3] else None)(window_access(container)), 20) or ([], {}, [], "")
    os.environ["WORLDSYNTH_WS_TOKEN"] = env.get("WORLDSYNTH_WS_TOKEN", "")
    client = window_client(int(url.rsplit(":", 1)[1])) if url else None
    check("its UI answers", client is not None, url)
    if client:
        check("it shows the preset that was loaded before it opened", *preset_shown(client, 432.0, name, True))
        check("the host brings the state from before the preset back", load_state(plugin, state_ext, before))
        check("the window shows its value, calls it a project and shows no mark", *preset_shown(client, 1234.5, "Project", False))
        client.close()
    gui.hide(plugin)
    gui.destroy(plugin)
    check("gui destroy ends this window's program as well", until(lambda: not window_pids(container), 5))

    running[0] = False
    t.join()
    plugin.contents.stop_processing(plugin)
    plugin.contents.deactivate(plugin)
    plugin.contents.destroy(plugin)
    entry.deinit()
    print(f"\n{len(failures)} failed" if failures else "\nall passed", flush=True)
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
