"""A host's view of the built worldsynth.clap (#202), without clap-validator: its entry, the
preset discovery factory, a provider that declares file type and locations,
the metadata of preset files; then a plugin created and initialised (no
engine: not activated), each preset loaded through `clap.preset-load/2`
and checked through `clap.params` (the values named by `--expect`).

    python3 -I tools/presets/clap_host_probe.py zig-out/lib/worldsynth.clap PRESET.wsp... \
        [--expect PRESET.wsp:PARAM_ID=VALUE]...
Exit 1 when a check fails.
"""
import ctypes as C
import sys

args = sys.argv[1:]
expect: dict[str, list[tuple[int, float]]] = {}
while "--expect" in args:
    i = args.index("--expect")
    path, _, assign = args[i + 1].rpartition(":")
    pid, _, value = assign.partition("=")
    expect.setdefault(path, []).append((int(pid), float(value)))
    del args[i:i + 2]
clap_path, presets = args[0], args[1:]
failures = 0
lib = C.CDLL(clap_path)

class Version(C.Structure):
    _fields_ = [("major", C.c_uint32), ("minor", C.c_uint32), ("revision", C.c_uint32)]

GetFactory = C.CFUNCTYPE(C.c_void_p, C.c_char_p)
Init = C.CFUNCTYPE(C.c_bool, C.c_char_p)
Deinit = C.CFUNCTYPE(None)

class Entry(C.Structure):
    _fields_ = [("version", Version), ("init", Init), ("deinit", Deinit), ("get_factory", GetFactory)]

entry = Entry.in_dll(lib, "clap_entry")
assert entry.init(clap_path.encode()), "entry.init refused"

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
Indexer._fields_ = [("version", Version), ("name", C.c_char_p), ("vendor", C.c_char_p), ("url", C.c_char_p), ("ver", C.c_char_p),
                    ("data", C.c_void_p), ("declare_filetype", DeclFiletype), ("declare_location", DeclLocation),
                    ("declare_soundpack", DeclSoundpack), ("get_extension", IdxExt)]

declared = {"filetypes": [], "locations": []}

@DeclFiletype
def decl_filetype(_i, f):
    declared["filetypes"].append(f.contents.ext.decode())
    return True

@DeclLocation
def decl_location(_i, l):
    declared["locations"].append((l.contents.flags, l.contents.name.decode(), l.contents.location.decode()))
    return True

@DeclSoundpack
def decl_soundpack(_i, _s):
    return True

@IdxExt
def idx_ext(_i, _id):
    return None

indexer = Indexer(Version(1, 2, 7), b"probe", None, None, None, None, decl_filetype, decl_location, decl_soundpack, idx_ext)

class Receiver(C.Structure):
    pass

class PluginId(C.Structure):
    _fields_ = [("abi", C.c_char_p), ("id", C.c_char_p)]

R = C.POINTER(Receiver)
OnError = C.CFUNCTYPE(None, R, C.c_int32, C.c_char_p)
Begin = C.CFUNCTYPE(C.c_bool, R, C.c_char_p, C.c_char_p)
AddId = C.CFUNCTYPE(None, R, C.POINTER(PluginId))
SetStr = C.CFUNCTYPE(None, R, C.c_char_p)
SetFlags = C.CFUNCTYPE(None, R, C.c_uint32)
SetTimes = C.CFUNCTYPE(None, R, C.c_uint64, C.c_uint64)
Extra = C.CFUNCTYPE(None, R, C.c_char_p, C.c_char_p)
Receiver._fields_ = [("data", C.c_void_p), ("on_error", OnError), ("begin_preset", Begin), ("add_plugin_id", AddId),
                     ("set_soundpack_id", SetStr), ("set_flags", SetFlags), ("add_creator", SetStr),
                     ("set_description", SetStr), ("set_timestamps", SetTimes), ("add_feature", SetStr), ("add_extra_info", Extra)]

meta = {}
def reset():
    meta.clear(); meta["features"] = []

@OnError
def on_error(_r, code, msg): meta["error"] = msg.decode()
@Begin
def begin(_r, name, key):
    meta["name"] = name.decode(); return True
@AddId
def add_id(_r, pid): meta["plugin"] = pid.contents.id.decode()
@SetStr
def soundpack(_r, s): pass
@SetFlags
def flags(_r, f): meta["flags"] = f
@SetStr
def creator(_r, s): meta["creator"] = s.decode()
@SetStr
def description(_r, s): meta["description"] = s.decode()[:40]
@SetTimes
def times(_r, c, m): meta["times"] = (c, m)
@SetStr
def feature(_r, s): meta["features"].append(s.decode())
@Extra
def extra(_r, k, v): pass

receiver = Receiver(None, on_error, begin, add_id, soundpack, flags, creator, description, times, feature, extra)

class Provider(C.Structure):
    pass
PInit = C.CFUNCTYPE(C.c_bool, C.POINTER(Provider))
PDestroy = C.CFUNCTYPE(None, C.POINTER(Provider))
PMeta = C.CFUNCTYPE(C.c_bool, C.POINTER(Provider), C.c_uint32, C.c_char_p, C.POINTER(Receiver))
PExt = C.CFUNCTYPE(C.c_void_p, C.POINTER(Provider), C.c_char_p)
Provider._fields_ = [("desc", C.POINTER(ProviderDesc)), ("data", C.c_void_p), ("init", PInit), ("destroy", PDestroy),
                     ("get_metadata", PMeta), ("get_extension", PExt)]

class Factory(C.Structure):
    pass
FCount = C.CFUNCTYPE(C.c_uint32, C.POINTER(Factory))
FDesc = C.CFUNCTYPE(C.POINTER(ProviderDesc), C.POINTER(Factory), C.c_uint32)
FCreate = C.CFUNCTYPE(C.POINTER(Provider), C.POINTER(Factory), C.POINTER(Indexer), C.c_char_p)
Factory._fields_ = [("count", FCount), ("get_descriptor", FDesc), ("create", FCreate)]

for fid in (b"clap.preset-discovery-factory/2", b"clap.preset-discovery-factory/draft-2"):
    ptr = entry.get_factory(fid)
    print(f"factory {fid.decode()}: {'found' if ptr else 'MISSING'}")
factory = C.cast(entry.get_factory(b"clap.preset-discovery-factory/2"), C.POINTER(Factory)).contents
n = factory.count(C.byref(factory))
desc = factory.get_descriptor(C.byref(factory), 0).contents
print(f"providers: {n}, id {desc.id.decode()}, name {desc.name.decode()}")
prov = factory.create(C.byref(factory), C.byref(indexer), desc.id).contents
print("provider init:", prov.init(C.byref(prov)))
print("declared file types:", declared["filetypes"])
for flags_, name, loc in declared["locations"]:
    print(f"declared location: flags {flags_} {name}: {loc}")
for p in presets:
    reset()
    ok = prov.get_metadata(C.byref(prov), 0, p.encode(), C.byref(receiver))
    print(f"{p.split('/')[-1]}: {ok} {meta}")
reset()
print("not a preset:", prov.get_metadata(C.byref(prov), 0, b"/etc/hostname", C.byref(receiver)), meta)
prov.destroy(C.byref(prov))

# A plugin as a host makes one: created, initialised, not activated.
class Host(C.Structure):
    pass
HGetExt = C.CFUNCTYPE(C.c_void_p, C.POINTER(Host), C.c_char_p)
HReq = C.CFUNCTYPE(None, C.POINTER(Host))
Host._fields_ = [("version", Version), ("data", C.c_void_p), ("name", C.c_char_p), ("vendor", C.c_char_p), ("url", C.c_char_p),
                 ("ver", C.c_char_p), ("get_extension", HGetExt), ("request_restart", HReq), ("request_process", HReq),
                 ("request_callback", HReq)]
loaded_seen = []

class HostPresetLoad(C.Structure):
    pass
HPLError = C.CFUNCTYPE(None, C.POINTER(Host), C.c_uint32, C.c_char_p, C.c_char_p, C.c_int32, C.c_char_p)
HPLLoaded = C.CFUNCTYPE(None, C.POINTER(Host), C.c_uint32, C.c_char_p, C.c_char_p)
HostPresetLoad._fields_ = [("on_error", HPLError), ("loaded", HPLLoaded)]

@HPLError
def hpl_error(_h, kind, loc, key, code, msg):
    loaded_seen.append(("error", msg.decode()))
@HPLLoaded
def hpl_loaded(_h, kind, loc, key):
    loaded_seen.append(("loaded", loc.decode()))
host_preset_load = HostPresetLoad(hpl_error, hpl_loaded)

@HGetExt
def host_ext(_h, ext_id):
    if ext_id in (b"clap.preset-load/2", b"clap.preset-load.draft/2"):
        return C.cast(C.pointer(host_preset_load), C.c_void_p).value
    return None
@HReq
def host_req(_h):
    pass
host = Host(Version(1, 2, 7), None, b"probe", b"WorldSynth", b"", b"1", host_ext, host_req, host_req, host_req)

class Plugin(C.Structure):
    pass
PBool = C.CFUNCTYPE(C.c_bool, C.POINTER(Plugin))
PVoid = C.CFUNCTYPE(None, C.POINTER(Plugin))
Plugin._fields_ = [("desc", C.c_void_p), ("data", C.c_void_p), ("init", PBool), ("destroy", PVoid),
                   ("activate", C.c_void_p), ("deactivate", C.c_void_p), ("start_processing", C.c_void_p),
                   ("stop_processing", C.c_void_p), ("reset", C.c_void_p), ("process", C.c_void_p),
                   ("get_extension", C.CFUNCTYPE(C.c_void_p, C.POINTER(Plugin), C.c_char_p)), ("on_main_thread", C.c_void_p)]

class PluginFactory(C.Structure):
    pass
PluginFactory._fields_ = [("count", C.c_void_p), ("descriptor", C.c_void_p),
                          ("create", C.CFUNCTYPE(C.POINTER(Plugin), C.POINTER(PluginFactory), C.POINTER(Host), C.c_char_p))]
pfactory = C.cast(entry.get_factory(b"clap.plugin-factory"), C.POINTER(PluginFactory)).contents
plugin = pfactory.create(C.byref(pfactory), C.byref(host), b"io.worldsynth.worldsynth").contents
print("plugin init:", plugin.init(C.byref(plugin)))

class PresetLoad(C.Structure):
    _fields_ = [("from_location", C.CFUNCTYPE(C.c_bool, C.POINTER(Plugin), C.c_uint32, C.c_char_p, C.c_char_p))]
class Params(C.Structure):
    _fields_ = [("count", C.c_void_p), ("get_info", C.c_void_p),
                ("get_value", C.CFUNCTYPE(C.c_bool, C.POINTER(Plugin), C.c_uint32, C.POINTER(C.c_double))),
                ("value_to_text", C.c_void_p), ("text_to_value", C.c_void_p), ("flush", C.c_void_p)]
pl_ptr = plugin.get_extension(C.byref(plugin), b"clap.preset-load/2")
params = C.cast(plugin.get_extension(C.byref(plugin), b"clap.params"), C.POINTER(Params)).contents
print("preset-load extension:", "found" if pl_ptr else "MISSING")
preset_load = C.cast(pl_ptr, C.POINTER(PresetLoad)).contents
for p in presets + ["/no/such/preset.wsp"]:
    loaded_seen.clear()
    ok = preset_load.from_location(C.byref(plugin), 0, p.encode(), None)
    line = f"load {p.split('/')[-1]}: {ok} {loaded_seen}"
    for pid, want in expect.get(p, []):
        got = C.c_double()
        params.get_value(C.byref(plugin), pid, C.byref(got))
        good = abs(got.value - want) < 1e-9
        failures += 0 if good else 1
        line += f" | param {pid} = {got.value:g} (want {want:g}) {'ok' if good else 'WRONG'}"
    if p.startswith("/no/such") and ok:
        failures += 1
    print(line)
plugin.destroy(C.byref(plugin))
entry.deinit()
print(f"probe: {failures} failed checks")
sys.exit(1 if failures else 0)
