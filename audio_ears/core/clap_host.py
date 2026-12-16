"""A host without a window for the built worldsynth.clap: what a DAW
does with it, in Python through ctypes, so the plugin's own way can be
measured as the engine's is.

  - the preset discovery factory: the file types and locations a provider
    declares, the metadata of a preset file (`discover`);
  - a plugin created and initialised, a preset loaded through
    `clap.preset-load/2`, its parameters read through `clap.params`;
  - activated and played: notes as CLAP note events in blocks, the output
    port's samples back as an array (`Plugin.render`).

The one host of the presets: tools/presets/clap_host_probe.py calls it (the
probe was its first form, without audio), and the preset suite compares a
preset loaded through it with the engine's own render (suites/presets.py,
6-Plugin). Not for the audio of a session: each call runs on the caller's
thread, the main and the audio thread in one.
"""
from __future__ import annotations

import ctypes as C
from dataclasses import dataclass, field

PLUGIN_ID = b"io.worldsynth.worldsynth"
CLAP_VERSION = (1, 2, 7)


class Version(C.Structure):
    _fields_ = [("major", C.c_uint32), ("minor", C.c_uint32), ("revision", C.c_uint32)]


def _version() -> Version:
    return Version(*CLAP_VERSION)


GetFactory = C.CFUNCTYPE(C.c_void_p, C.c_char_p)
Init = C.CFUNCTYPE(C.c_bool, C.c_char_p)
Deinit = C.CFUNCTYPE(None)


class Entry(C.Structure):
    _fields_ = [("version", Version), ("init", Init), ("deinit", Deinit), ("get_factory", GetFactory)]


# ── preset discovery ──────────────────────────────────────────────────────

class ProviderDesc(C.Structure):
    _fields_ = [("version", Version), ("id", C.c_char_p), ("name", C.c_char_p), ("vendor", C.c_char_p)]


class Filetype(C.Structure):
    _fields_ = [("name", C.c_char_p), ("description", C.c_char_p), ("ext", C.c_char_p)]


class Location(C.Structure):
    _fields_ = [("flags", C.c_uint32), ("name", C.c_char_p), ("kind", C.c_uint32), ("location", C.c_char_p)]


class Indexer(C.Structure):
    pass


DeclFiletype = C.CFUNCTYPE(C.c_bool, C.POINTER(Indexer), C.POINTER(Filetype))
DeclLocation = C.CFUNCTYPE(C.c_bool, C.POINTER(Indexer), C.POINTER(Location))
DeclSoundpack = C.CFUNCTYPE(C.c_bool, C.POINTER(Indexer), C.c_void_p)
IdxExt = C.CFUNCTYPE(C.c_void_p, C.POINTER(Indexer), C.c_char_p)
Indexer._fields_ = [("version", Version), ("name", C.c_char_p), ("vendor", C.c_char_p), ("url", C.c_char_p),
                    ("ver", C.c_char_p), ("data", C.c_void_p), ("declare_filetype", DeclFiletype),
                    ("declare_location", DeclLocation), ("declare_soundpack", DeclSoundpack), ("get_extension", IdxExt)]


class Receiver(C.Structure):
    pass


class PluginId(C.Structure):
    _fields_ = [("abi", C.c_char_p), ("id", C.c_char_p)]


_R = C.POINTER(Receiver)
OnError = C.CFUNCTYPE(None, _R, C.c_int32, C.c_char_p)
Begin = C.CFUNCTYPE(C.c_bool, _R, C.c_char_p, C.c_char_p)
AddId = C.CFUNCTYPE(None, _R, C.POINTER(PluginId))
SetStr = C.CFUNCTYPE(None, _R, C.c_char_p)
SetFlags = C.CFUNCTYPE(None, _R, C.c_uint32)
SetTimes = C.CFUNCTYPE(None, _R, C.c_uint64, C.c_uint64)
Extra = C.CFUNCTYPE(None, _R, C.c_char_p, C.c_char_p)
Receiver._fields_ = [("data", C.c_void_p), ("on_error", OnError), ("begin_preset", Begin), ("add_plugin_id", AddId),
                     ("set_soundpack_id", SetStr), ("set_flags", SetFlags), ("add_creator", SetStr),
                     ("set_description", SetStr), ("set_timestamps", SetTimes), ("add_feature", SetStr),
                     ("add_extra_info", Extra)]


class Provider(C.Structure):
    pass


PInit = C.CFUNCTYPE(C.c_bool, C.POINTER(Provider))
PDestroy = C.CFUNCTYPE(None, C.POINTER(Provider))
PMeta = C.CFUNCTYPE(C.c_bool, C.POINTER(Provider), C.c_uint32, C.c_char_p, C.POINTER(Receiver))
PExt = C.CFUNCTYPE(C.c_void_p, C.POINTER(Provider), C.c_char_p)
Provider._fields_ = [("desc", C.POINTER(ProviderDesc)), ("data", C.c_void_p), ("init", PInit), ("destroy", PDestroy),
                     ("get_metadata", PMeta), ("get_extension", PExt)]


class DiscoveryFactory(C.Structure):
    pass


FCount = C.CFUNCTYPE(C.c_uint32, C.POINTER(DiscoveryFactory))
FDesc = C.CFUNCTYPE(C.POINTER(ProviderDesc), C.POINTER(DiscoveryFactory), C.c_uint32)
FCreate = C.CFUNCTYPE(C.POINTER(Provider), C.POINTER(DiscoveryFactory), C.POINTER(Indexer), C.c_char_p)
DiscoveryFactory._fields_ = [("count", FCount), ("get_descriptor", FDesc), ("create", FCreate)]

# ── host and plugin ───────────────────────────────────────────────────────


class Host(C.Structure):
    pass


HGetExt = C.CFUNCTYPE(C.c_void_p, C.POINTER(Host), C.c_char_p)
HReq = C.CFUNCTYPE(None, C.POINTER(Host))
Host._fields_ = [("version", Version), ("data", C.c_void_p), ("name", C.c_char_p), ("vendor", C.c_char_p),
                 ("url", C.c_char_p), ("ver", C.c_char_p), ("get_extension", HGetExt), ("request_restart", HReq),
                 ("request_process", HReq), ("request_callback", HReq)]


class HostPresetLoad(C.Structure):
    pass


HPLError = C.CFUNCTYPE(None, C.POINTER(Host), C.c_uint32, C.c_char_p, C.c_char_p, C.c_int32, C.c_char_p)
HPLLoaded = C.CFUNCTYPE(None, C.POINTER(Host), C.c_uint32, C.c_char_p, C.c_char_p)
HostPresetLoad._fields_ = [("on_error", HPLError), ("loaded", HPLLoaded)]


class EventHeader(C.Structure):
    _fields_ = [("size", C.c_uint32), ("time", C.c_uint32), ("space_id", C.c_uint16), ("type", C.c_uint16),
                ("flags", C.c_uint32)]


class NoteEvent(C.Structure):
    _fields_ = [("header", EventHeader), ("note_id", C.c_int32), ("port_index", C.c_int16), ("channel", C.c_int16),
                ("key", C.c_int16), ("velocity", C.c_double)]


class ParamValueEvent(C.Structure):
    _fields_ = [("header", EventHeader), ("param_id", C.c_uint32), ("cookie", C.c_void_p), ("note_id", C.c_int32),
                ("port_index", C.c_int16), ("channel", C.c_int16), ("key", C.c_int16), ("value", C.c_double)]


CORE_EVENT_SPACE = 0
NOTE_ON, NOTE_OFF, PARAM_VALUE = 0, 1, 5


class InputEvents(C.Structure):
    pass


InSize = C.CFUNCTYPE(C.c_uint32, C.POINTER(InputEvents))
# The event as an address: a ctypes callback cannot return a POINTER.
InGet = C.CFUNCTYPE(C.c_void_p, C.POINTER(InputEvents), C.c_uint32)
InputEvents._fields_ = [("ctx", C.c_void_p), ("size", InSize), ("get", InGet)]


class OutputEvents(C.Structure):
    pass


OutPush = C.CFUNCTYPE(C.c_bool, C.POINTER(OutputEvents), C.POINTER(EventHeader))
OutputEvents._fields_ = [("ctx", C.c_void_p), ("try_push", OutPush)]


class AudioBuffer(C.Structure):
    _fields_ = [("data32", C.POINTER(C.POINTER(C.c_float))), ("data64", C.POINTER(C.POINTER(C.c_double))),
                ("channel_count", C.c_uint32), ("latency", C.c_uint32), ("constant_mask", C.c_uint64)]


class Process(C.Structure):
    _fields_ = [("steady_time", C.c_int64), ("frames_count", C.c_uint32), ("transport", C.c_void_p),
                ("audio_inputs", C.POINTER(AudioBuffer)), ("audio_outputs", C.POINTER(AudioBuffer)),
                ("audio_inputs_count", C.c_uint32), ("audio_outputs_count", C.c_uint32),
                ("in_events", C.POINTER(InputEvents)), ("out_events", C.POINTER(OutputEvents))]


class PluginStruct(C.Structure):
    pass


_P = C.POINTER(PluginStruct)
PluginStruct._fields_ = [
    ("desc", C.c_void_p), ("data", C.c_void_p), ("init", C.CFUNCTYPE(C.c_bool, _P)), ("destroy", C.CFUNCTYPE(None, _P)),
    ("activate", C.CFUNCTYPE(C.c_bool, _P, C.c_double, C.c_uint32, C.c_uint32)), ("deactivate", C.CFUNCTYPE(None, _P)),
    ("start_processing", C.CFUNCTYPE(C.c_bool, _P)), ("stop_processing", C.CFUNCTYPE(None, _P)),
    ("reset", C.CFUNCTYPE(None, _P)), ("process", C.CFUNCTYPE(C.c_int32, _P, C.POINTER(Process))),
    ("get_extension", C.CFUNCTYPE(C.c_void_p, _P, C.c_char_p)), ("on_main_thread", C.CFUNCTYPE(None, _P)),
]


class PluginFactory(C.Structure):
    pass


PluginFactory._fields_ = [("count", C.c_void_p), ("descriptor", C.c_void_p),
                          ("create", C.CFUNCTYPE(_P, C.POINTER(PluginFactory), C.POINTER(Host), C.c_char_p))]


class PresetLoadExt(C.Structure):
    _fields_ = [("from_location", C.CFUNCTYPE(C.c_bool, _P, C.c_uint32, C.c_char_p, C.c_char_p))]


class ParamsExt(C.Structure):
    _fields_ = [("count", C.c_void_p), ("get_info", C.c_void_p),
                ("get_value", C.CFUNCTYPE(C.c_bool, _P, C.c_uint32, C.POINTER(C.c_double))),
                ("value_to_text", C.c_void_p), ("text_to_value", C.c_void_p), ("flush", C.c_void_p)]


class AudioPortInfo(C.Structure):
    _fields_ = [("id", C.c_uint32), ("name", C.c_char * 256), ("flags", C.c_uint32), ("channel_count", C.c_uint32),
                ("port_type", C.c_char_p), ("in_place_pair", C.c_uint32)]


class AudioPortsExt(C.Structure):
    _fields_ = [("count", C.CFUNCTYPE(C.c_uint32, _P, C.c_bool)),
                ("get", C.CFUNCTYPE(C.c_bool, _P, C.c_uint32, C.c_bool, C.POINTER(AudioPortInfo)))]


LOCATION_FILE = 0
PROCESS_ERROR = 0


class ClapError(RuntimeError):
    """The plugin refused what a host asked of it."""


@dataclass
class Discovery:
    """What the preset discovery factory says."""
    factories: dict[str, bool] = field(default_factory=dict)
    providers: int = 0
    provider_id: str = ""
    provider_name: str = ""
    provider_init: bool = False
    filetypes: list[str] = field(default_factory=list)
    locations: list[tuple[int, str, str]] = field(default_factory=list)
    metadata: dict[str, tuple[bool, dict]] = field(default_factory=dict)


class Library:
    """The .clap file, its entry initialised until `close`."""

    def __init__(self, path: str):
        self.path = path
        self.lib = C.CDLL(path)
        self.entry = Entry.in_dll(self.lib, "clap_entry")
        if not self.entry.init(path.encode()):
            raise ClapError("clap_entry.init refused")
        self._open = True

    def close(self) -> None:
        if self._open:
            self.entry.deinit()
            self._open = False

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()

    def build_info(self) -> dict | None:
        """How the plugin was built (`worldsynth_build_info`: build mode, CPU model, commit), or None
        for a plugin without it."""
        import json
        try:
            fn = self.lib.worldsynth_build_info
        except AttributeError:
            return None
        fn.restype = C.c_char_p
        fn.argtypes = []
        return json.loads(fn().decode())

    def discover(self, presets: list[str]) -> Discovery:
        """The preset discovery factory, its provider and the metadata of `presets` (and of a file that is none)."""
        out = Discovery()
        for fid in (b"clap.preset-discovery-factory/2", b"clap.preset-discovery-factory/draft-2"):
            out.factories[fid.decode()] = bool(self.entry.get_factory(fid))
        ptr = self.entry.get_factory(b"clap.preset-discovery-factory/2")
        if not ptr:
            return out
        factory = C.cast(ptr, C.POINTER(DiscoveryFactory)).contents
        out.providers = factory.count(C.byref(factory))
        desc = factory.get_descriptor(C.byref(factory), 0).contents
        out.provider_id, out.provider_name = desc.id.decode(), desc.name.decode()

        @DeclFiletype
        def filetype(_i, f):
            out.filetypes.append(f.contents.ext.decode())
            return True

        @DeclLocation
        def location(_i, loc):
            out.locations.append((loc.contents.flags, loc.contents.name.decode(), loc.contents.location.decode()))
            return True

        @DeclSoundpack
        def soundpack(_i, _s):
            return True

        @IdxExt
        def no_ext(_i, _id):
            return None
        indexer = Indexer(_version(), b"worldsynth host", None, None, None, None, filetype, location, soundpack, no_ext)
        provider = factory.create(C.byref(factory), C.byref(indexer), desc.id).contents
        out.provider_init = bool(provider.init(C.byref(provider)))
        meta: dict = {}

        @OnError
        def on_error(_r, _code, msg): meta["error"] = msg.decode()

        @Begin
        def begin(_r, name, _key):
            meta["name"] = name.decode()
            return True

        @AddId
        def add_id(_r, pid): meta["plugin"] = pid.contents.id.decode()

        @SetStr
        def ignore(_r, _s): pass

        @SetFlags
        def set_flags(_r, f): meta["flags"] = f

        @SetStr
        def creator(_r, s): meta["creator"] = s.decode()

        @SetStr
        def description(_r, s): meta["description"] = s.decode()[:40]

        @SetTimes
        def times(_r, c, m): meta["times"] = (c, m)

        @SetStr
        def feature(_r, s): meta.setdefault("features", []).append(s.decode())

        @Extra
        def extra(_r, _k, _v): pass
        receiver = Receiver(None, on_error, begin, add_id, ignore, set_flags, creator, description, times, feature, extra)
        for p in list(presets) + ["/etc/hostname"]:
            meta.clear()
            ok = bool(provider.get_metadata(C.byref(provider), LOCATION_FILE, p.encode(), C.byref(receiver)))
            out.metadata[p] = (ok, dict(meta))
        provider.destroy(C.byref(provider))
        return out

    def plugin(self) -> "Plugin":
        return Plugin(self)


class Plugin:
    """One instance of the plugin, created and initialised; `close` destroys it."""

    def __init__(self, library: Library):
        self.library = library
        self.loaded: list[tuple[str, str]] = []

        @HPLError
        def hpl_error(_h, _kind, _loc, _key, _code, msg):
            self.loaded.append(("error", msg.decode() if msg else ""))

        @HPLLoaded
        def hpl_loaded(_h, _kind, loc, _key):
            self.loaded.append(("loaded", loc.decode() if loc else ""))
        self._host_preset_load = HostPresetLoad(hpl_error, hpl_loaded)

        @HGetExt
        def host_ext(_h, ext_id):
            if ext_id in (b"clap.preset-load/2", b"clap.preset-load.draft/2"):
                return C.cast(C.pointer(self._host_preset_load), C.c_void_p).value
            return None

        @HReq
        def host_req(_h):
            pass
        self._callbacks = (hpl_error, hpl_loaded, host_ext, host_req)
        self.host = Host(_version(), None, b"worldsynth host", b"WorldSynth", b"", b"1", host_ext, host_req, host_req,
                         host_req)
        ptr = library.entry.get_factory(b"clap.plugin-factory")
        if not ptr:
            raise ClapError("no clap.plugin-factory")
        factory = C.cast(ptr, C.POINTER(PluginFactory)).contents
        made = factory.create(C.byref(factory), C.byref(self.host), PLUGIN_ID)
        if not made:
            raise ClapError(f"the factory made no {PLUGIN_ID.decode()}")
        self.p = made
        if not self.p.contents.init(self.p):
            raise ClapError("plugin.init refused")
        self.active, self.rate, self.block = False, 0.0, 128

    def _ext(self, name: bytes, kind):
        ptr = self.p.contents.get_extension(self.p, name)
        return C.cast(ptr, C.POINTER(kind)).contents if ptr else None

    def load_preset(self, path: str) -> bool:
        """`clap.preset-load/2` from a file; what the host was told lands in `loaded`."""
        ext = self._ext(b"clap.preset-load/2", PresetLoadExt)
        if ext is None:
            raise ClapError("no clap.preset-load/2")
        self.loaded.clear()
        return bool(ext.from_location(self.p, LOCATION_FILE, path.encode(), None))

    def param(self, pid: int) -> float:
        ext = self._ext(b"clap.params", ParamsExt)
        if ext is None:
            raise ClapError("no clap.params")
        value = C.c_double()
        if not ext.get_value(self.p, pid, C.byref(value)):
            raise ClapError(f"clap.params refused parameter {pid}")
        return value.value

    def ports(self, inputs: bool) -> list[int]:
        """The channel count of each audio port (inputs or outputs)."""
        ext = self._ext(b"clap.audio-ports", AudioPortsExt)
        if ext is None:
            return [] if inputs else [2]
        out = []
        for i in range(ext.count(self.p, inputs)):
            info = AudioPortInfo()
            if ext.get(self.p, i, inputs, C.byref(info)):
                out.append(int(info.channel_count))
        return out

    def activate(self, rate: float, block: int = 128) -> None:
        """Activate at `rate` for blocks of up to `block` frames and start processing (a DAW's play)."""
        p = self.p.contents
        if not p.activate(self.p, float(rate), 1, block):
            raise ClapError("plugin.activate refused")
        self.active, self.rate, self.block = True, float(rate), block
        if not p.start_processing(self.p):
            raise ClapError("plugin.start_processing refused")

    def deactivate(self) -> None:
        if self.active:
            self.p.contents.stop_processing(self.p)
            self.p.contents.deactivate(self.p)
            self.active = False

    def render(self, notes: list[tuple[int, float, float]], length_s: float, velocity: float,
               params: dict[int, float] | None = None):
        """Play `notes` ((key, on_s, off_s)) at `velocity` (0..1) for `length_s` on the active plugin;
        the first output port's samples, frames x channels. A note falls on the start of the block
        it begins in, as the offline renderer of the presets plays it (src/presets/render.zig).
        `params` (id: value) go in as the host's values in the first block, before any note."""
        if not self.active:
            raise ClapError("render needs an active plugin (activate)")
        return self._play(notes, length_s, self.rate, velocity, self.block, params or {})

    def _play(self, notes, length_s, rate, velocity, block, params):
        import numpy as np  # only here: the probe runs without it
        frames = -(-int(round(length_s * rate)) // block) * block  # whole blocks, as the offline renderer
        timeline = []
        for key, on_s, off_s in notes:
            timeline.append((int(round(on_s * rate)), NOTE_ON, key))
            timeline.append((int(round(off_s * rate)), NOTE_OFF, key))
        # Within a block the offs before the ons, as the offline renderer has them.
        timeline.sort(key=lambda e: (e[0] // block, -e[1], e[0]))

        def bufs(counts):
            chans, ptrs, arr = [], [], (AudioBuffer * max(1, len(counts)))()
            for i, n in enumerate(counts):
                data = [np.zeros(block, dtype=np.float32) for _ in range(n)]
                table = (C.POINTER(C.c_float) * n)(*[d.ctypes.data_as(C.POINTER(C.c_float)) for d in data])
                arr[i].data32 = table
                arr[i].channel_count = n
                chans.append(data)
                ptrs.append(table)
            return arr, chans, ptrs
        in_counts, out_counts = self.ports(True), self.ports(False)
        ins, in_data, in_ptrs = bufs(in_counts)
        outs, out_data, out_ptrs = bufs(out_counts)
        pending: list = []  # NoteEvent and ParamValueEvent, each starting with its header

        @InSize
        def size(_l):
            return len(pending)

        @InGet
        def get(_l, i):
            return C.addressof(pending[i])

        @OutPush
        def push(_l, _e):
            return True
        in_events, out_events = InputEvents(None, size, get), OutputEvents(None, push)
        result = np.zeros((frames, out_counts[0] if out_counts else 2), dtype=np.float64)
        proc = Process(0, 0, None, ins, outs, len(in_counts), len(out_counts), C.pointer(in_events),
                       C.pointer(out_events))
        at, t = 0, 0
        while at < frames:
            n = min(block, frames - at)
            pending.clear()
            if at == 0:
                for pid, value in params.items():
                    header = EventHeader(C.sizeof(ParamValueEvent), 0, CORE_EVENT_SPACE, PARAM_VALUE, 0)
                    pending.append(ParamValueEvent(header, pid, None, -1, -1, -1, -1, float(value)))
            while t < len(timeline) and timeline[t][0] < at + n:
                _, kind, key = timeline[t]
                header = EventHeader(C.sizeof(NoteEvent), 0, CORE_EVENT_SPACE, kind, 0)
                pending.append(NoteEvent(header, -1, 0, 0, key, velocity))
                t += 1
            for data in out_data:
                for d in data:
                    d[:] = 0.0
            proc.steady_time, proc.frames_count = at, n
            status = self.p.contents.process(self.p, C.byref(proc))
            if status == PROCESS_ERROR:
                raise ClapError(f"plugin.process returned an error at frame {at}")
            if out_data:
                for c, d in enumerate(out_data[0]):
                    result[at:at + n, c] = d[:n]
            at += n
        del in_ptrs, out_ptrs, in_data  # held until here: the plugin read through them
        return result

    def close(self) -> None:
        if getattr(self, "p", None):
            self.deactivate()
            self.p.contents.destroy(self.p)
            self.p = None

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()
