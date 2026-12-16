"""A host's view of the built worldsynth.clap, without clap-validator: its entry, the
preset discovery factory, a provider that declares file type and locations,
the metadata of preset files; then a plugin created and initialised (no
engine: not activated), each preset loaded through `clap.preset-load/2`
and checked through `clap.params` (the values named by `--expect`).

The host itself is audio_ears/core/clap_host.py (one host: the preset
suite plays presets through it); this probe only reports what it sees.

    python3 tools/presets/clap_host_probe.py zig-out/lib/worldsynth.clap PRESET.wsp... \
        [--expect PRESET.wsp:PARAM_ID=VALUE]...
Exit 1 when a check fails.
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from audio_ears.core.clap_host import ClapError, Library  # noqa: E402


def main(argv: list[str]) -> int:
    args = list(argv)
    expect: dict[str, list[tuple[int, float]]] = {}
    while "--expect" in args:
        i = args.index("--expect")
        path, _, assign = args[i + 1].rpartition(":")
        pid, _, value = assign.partition("=")
        expect.setdefault(path, []).append((int(pid), float(value)))
        del args[i:i + 2]
    clap_path, presets = args[0], args[1:]
    failures = 0
    with Library(clap_path) as lib:
        found = lib.discover(presets)
        for fid, ok in found.factories.items():
            print(f"factory {fid}: {'found' if ok else 'MISSING'}")
        print(f"providers: {found.providers}, id {found.provider_id}, name {found.provider_name}")
        print("provider init:", found.provider_init)
        print("declared file types:", found.filetypes)
        for flags, name, loc in found.locations:
            print(f"declared location: flags {flags} {name}: {loc}")
        for p, (ok, meta) in found.metadata.items():
            label = "not a preset:" if p == "/etc/hostname" else f"{p.split('/')[-1]}:"
            print(label, ok, meta)
        with lib.plugin() as plugin:
            print("plugin init: True")
            for p in presets + ["/no/such/preset.wsp"]:
                try:
                    ok = plugin.load_preset(p)
                except ClapError as e:
                    print(f"preset-load extension: MISSING ({e})")
                    return 1
                line = f"load {p.split('/')[-1]}: {ok} {plugin.loaded}"
                for pid, want in expect.get(p, []):
                    got = plugin.param(pid)
                    good = abs(got - want) < 1e-9
                    failures += 0 if good else 1
                    line += f" | param {pid} = {got:g} (want {want:g}) {'ok' if good else 'WRONG'}"
                if p.startswith("/no/such") and ok:
                    failures += 1
                print(line)
    print(f"probe: {failures} failed checks")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
