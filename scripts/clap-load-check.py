#!/usr/bin/env python3
"""Load a CLAP plugin as a host does and say whether it would run here (#546).

    scripts/clap-load-check.py zig-out/lib/worldsynth.clap [--expect load|refuse]

Opens the library, takes `clap_entry` and calls its `init` with the path,
as a host does; on success `get_factory` and `deinit` as well. The plugin is
built for x86-64-v3: on a CPU without it `init` must say no (and the reason
must be on stderr) instead of the host dying of SIGILL. With --expect the
exit code says whether that is what happened: 0 yes, 1 no.
"""
import argparse
import ctypes
import os
import sys


class ClapVersion(ctypes.Structure):
    _fields_ = [("major", ctypes.c_uint32), ("minor", ctypes.c_uint32), ("revision", ctypes.c_uint32)]


INIT = ctypes.CFUNCTYPE(ctypes.c_bool, ctypes.c_char_p)
DEINIT = ctypes.CFUNCTYPE(None)
GET_FACTORY = ctypes.CFUNCTYPE(ctypes.c_void_p, ctypes.c_char_p)


class ClapPluginEntry(ctypes.Structure):
    _fields_ = [("clap_version", ClapVersion), ("init", INIT), ("deinit", DEINIT), ("get_factory", GET_FACTORY)]


def has_x86_64_v3() -> bool:
    """What the guard asks, read from /proc/cpuinfo (the flags Linux reports)."""
    with open("/proc/cpuinfo", encoding="utf-8") as cpuinfo:
        for line in cpuinfo:
            if line.startswith("flags"):
                flags = set(line.split(":", 1)[1].split())
                return {"avx", "avx2", "fma", "bmi1", "bmi2", "f16c", "movbe", "abm"} <= flags
    return False


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("plugin", help="the .clap file")
    parser.add_argument("--expect", choices=["load", "refuse", "cpu"], default=None,
                        help="what must happen; 'cpu': load where the CPU has x86-64-v3, refuse where not")
    args = parser.parse_args()

    path = os.path.abspath(args.plugin)
    library = ctypes.CDLL(path)
    entry = ClapPluginEntry.in_dll(library, "clap_entry")
    version = entry.clap_version
    print(f"clap_entry: CLAP {version.major}.{version.minor}.{version.revision}")
    sys.stdout.flush()

    loaded = bool(entry.init(path.encode()))
    if loaded:
        factory = entry.get_factory(b"clap.plugin-factory")
        print(f"init: true, plugin factory {'found' if factory else 'MISSING'}")
        entry.deinit()
    else:
        print("init: false (the host does not load the plugin)")
    sys.stdout.flush()

    if args.expect is None:
        return 0
    expected = args.expect
    if expected == "cpu":
        expected = "load" if has_x86_64_v3() else "refuse"
        print(f"this CPU {'has' if expected == 'load' else 'lacks'} x86-64-v3: the plugin must {expected}")
    ok = loaded if expected == "load" else not loaded
    if expected == "load" and loaded and not factory:
        ok = False
    print("as expected" if ok else f"NOT as expected: the plugin should {expected}")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
