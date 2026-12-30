#!/usr/bin/env python3
"""The engine's parameters by name, for the UI.

The UI used to address engine parameters by bare numbers. Some of them had
drifted: the pitch wheel wrote into the phase mode of an oscillator, the
wavetable editor into the EQ, three macros into the second LFO. This script
writes `ui/src/lib/params/engine.ts` from `src/engine/param.zig` (and the list of
what the scenes hold from `src/engine/scenes.zig`), so that the
UI says `P.wt_frame_pos` and a wrong name can be seen for what it is.

  scripts/gen-ui-params.py           write the file
  scripts/gen-ui-params.py --check   fail if the file is out of date, or if
                                     UI code addresses a parameter by a bare
                                     number again
"""
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
PARAM_ZIG = ROOT / "src" / "engine" / "param.zig"
SCENES_ZIG = ROOT / "src" / "engine" / "scenes.zig"
OUT = ROOT / "ui" / "src" / "lib" / "params" / "engine.ts"
UI_SRC = ROOT / "ui" / "src"

# Constants of param.zig the UI needs besides the names.
CONSTANTS = ("PARAM_COUNT", "MOD_MATRIX_BASE", "MOD_MATRIX_SLOT_COUNT", "MOD_MATRIX_SLOT_STRIDE",
             "LFO_STEP_BASE", "LFO_STEP_COUNT", "LFO_DRAW_BASE", "LFO_DRAW_COUNT",
             "WT_USER_BASE", "WT_USER_KEYS", "WT_USER_HARMONICS",
             "MOD_REC_BASE", "MOD_REC_KNOTS", "GENOME_BASE", "GENOME_PARTIALS", "LAYER_COUNT", "LAYER_STRIDE")

# Where a parameter is addressed: the argument of send/stored, a paramId, a constant that holds an id.
BARE_NUMBER = (
    re.compile(r"paramStore\.(?:send|stored)\(\s*\d"),
    re.compile(r"paramId=\{\s*\d"),
    re.compile(r"paramId:\s*\d"),
    re.compile(r"const\s+\w*(?:PARAM|PARAM_ID|PARAM_BASE|_BASE)\w*\s*=\s*\d"),
    re.compile(r"\{ id:\s*\d+, label: '[^']*', group:"),
    re.compile(r"const \w+_IDS\s*=\s*\[[^\]]*\b[1-9]\d*\b"),
)
# The test harness and the generated file speak in numbers by their nature;
# unconnected.ts names what the UI shows and the engine does not have.
EXEMPT = {"lib/components/TestHarness.svelte", "lib/params/engine.ts", "lib/params/unconnected.ts"}


def parse():
    text = PARAM_ZIG.read_text()
    start = text.index("pub const ParamID = enum(u16) {")
    body = text[start: text.index("\n};", start)]
    names = [(m.group(1), int(m.group(2))) for m in re.finditer(r"^\s+([a-z][a-z0-9_]*)\s*=\s*(\d+),", body, re.M)]
    seen = {}
    for name, number in names:
        if number in seen:
            sys.exit(f"param.zig: {name} and {seen[number]} share the number {number}")
        seen[number] = name
    constants = []
    for name in CONSTANTS:
        m = re.search(rf"^pub const {name}: usize = (\d+);", text, re.M)
        if not m:
            sys.exit(f"param.zig: constant {name} not found")
        constants.append((name, int(m.group(1))))
    m = re.search(r"^pub const SHARED_IDS = \[_\]ParamID\{(.*?)\};", text, re.M | re.S)
    if not m:
        sys.exit("param.zig: SHARED_IDS not found")
    shared = re.findall(r"\.([a-z][a-z0-9_]*)", m.group(1))
    m = re.search(r"^pub const OF_THE_PLAYER = \[_\]ParamID\{(.*?)\};", text, re.M | re.S)
    if not m:
        sys.exit("param.zig: OF_THE_PLAYER not found")
    of_the_player = re.findall(r"\.([a-z][a-z0-9_]*)", m.group(1))
    known = {name for name, _ in names}
    for name in shared + of_the_player:
        if name not in known:
            sys.exit(f"param.zig: SHARED_IDS or OF_THE_PLAYER names {name}, which is no parameter")
    specs = parse_specs(text, known)
    return names, constants, shared, of_the_player, specs


def parse_scenes(known: set) -> list[str]:
    """What a scene holds, in the order of the engine's own lists."""
    scenes = SCENES_ZIG.read_text()
    held = []
    for name in ("CONTINUOUS_IDS", "DISCRETE_IDS"):
        m = re.search(rf"^pub const {name} = \[_\]param\.ParamID\{{(.*?)\}};", scenes, re.M | re.S)
        if not m:
            sys.exit(f"scenes.zig: {name} not found")
        held += re.findall(r"^\s*\.([a-z][a-z0-9_]*)|(?<=[ ,])\.([a-z][a-z0-9_]*)", re.sub(r"//.*", "", m.group(1)), re.M)
    held = [first or second for first, second in held]
    if unknown := [name for name in held if name not in known]:
        sys.exit(f"scenes.zig: {unknown} are no parameters")
    return held


SPEC_LINE = re.compile(r"^\s+\.([a-z][a-z0-9_]*) => \.\{ (.*) \},$", re.M)
SPEC_FIELD = re.compile(r'\.([a-z]+) = ("[^"]*"|[^,]+)')
# What a value of the spec may be: a number, or numbers divided (1.0 / 3.0).
SPEC_NUMBER = re.compile(r"^-?[0-9.]+(?: / -?[0-9.]+)?$")


def spec_value(text: str):
    if text.startswith('"'):
        return text[1:-1]
    if text in ("true", "false"):
        return text == "true"
    if not SPEC_NUMBER.match(text):
        sys.exit(f"param.zig: spec value {text!r} is no number")
    if "/" in text:
        top, bottom = text.split("/")
        return float(top) / float(bottom)
    return float(text)


def parse_specs(text: str, known: set) -> dict:
    """param.spec(): range, default, step and unit of every parameter (#539 A20)."""
    start = text.index("pub fn spec(id: ParamID) Spec {")
    body = text[start: text.index("\n}\n", start)]
    specs = {}
    for m in SPEC_LINE.finditer(body):
        fields = {k: spec_value(v.strip()) for k, v in SPEC_FIELD.findall(m.group(2))}
        specs[m.group(1)] = {
            "min": fields["min"], "max": fields["max"], "default": fields["default"],
            "step": 1.0 if fields.get("whole") else fields.get("step", 0.0),
            "unit": fields.get("unit", ""), "unread": fields.get("unread", False),
        }
    if set(specs) != known:
        sys.exit(f"param.zig: spec() and ParamID differ: {sorted(set(specs) ^ known)}")
    return specs


def js_number(value: float) -> str:
    return str(int(value)) if value == int(value) else repr(value)


def render(names, constants, shared, of_the_player, specs, held) -> str:
    lines = [
        "// Generated by scripts/gen-ui-params.py from src/engine/param.zig.",
        "// Do not edit: change param.zig and run the script.",
        "",
        "/** The engine's parameters by the name they have in the engine. */",
        "export const P = {",
    ]
    lines += [f"  {name}: {number}," for name, number in sorted(names, key=lambda pair: pair[1])]
    lines += ["} as const;", "", "export type EngineParamName = keyof typeof P;", ""]
    lines += [f"export const {name} = {number};" for name, number in constants]
    lines += [
        "",
        "/** The parameters of the engine as a whole: they have no number in layers B to D. */",
        "export const SHARED_PARAMS: readonly number[] = [" + ", ".join(f"P.{name}" for name in shared) + "];",
        "",
        "/** What the player sets for the instrument and not for a sound: a preset and INIT leave it as it is. */",
        "export const OF_THE_PLAYER: readonly number[] = [" + ", ".join(f"P.{name}" for name in of_the_player) + "];",
        "",
        "/** What a scene holds, and so what the morph leads while it is on (scenes.zig). */",
        "export const SCENE_PARAMS: readonly number[] = [" + ", ".join(f"P.{name}" for name in held) + "];",
    ]
    lines += [
        "",
        "/** What a parameter takes, as the engine's spec says (param.spec, #539 A20):",
        " *  `step` 1 for whole values, a fraction the engine reads in steps, 0 continuous;",
        " *  `unread`: the engine keeps the value, no sound depends on it yet. */",
        "export interface ParamSpec {",
        "  readonly min: number;",
        "  readonly max: number;",
        "  readonly default: number;",
        "  readonly step: number;",
        "  readonly unit: string;",
        "  readonly unread: boolean;",
        "}",
        "",
        "export const SPEC: Readonly<Record<number, ParamSpec>> = {",
    ]
    for name, number in sorted(names, key=lambda pair: pair[1]):
        sp = specs[name]
        lines.append(
            f"  [P.{name}]: {{ min: {js_number(sp['min'])}, max: {js_number(sp['max'])}, default: {js_number(sp['default'])}, "
            f"step: {js_number(sp['step'])}, unit: '{sp['unit']}', unread: {'true' if sp['unread'] else 'false'} }},")
    lines += [
        "};",
        "",
        "/** The name of a parameter number, for messages and tests. */",
        "export function engineParamName(id: number): EngineParamName | undefined {",
        "  return (Object.keys(P) as EngineParamName[]).find((name) => P[name] === id);",
        "}",
        "",
    ]
    return "\n".join(lines)


def bare_numbers() -> list[str]:
    found = []
    for path in sorted(UI_SRC.rglob("*")):
        if path.suffix not in (".svelte", ".ts") or str(path.relative_to(UI_SRC)) in EXEMPT:
            continue
        for number, line in enumerate(path.read_text().splitlines(), start=1):
            if any(pattern.search(line) for pattern in BARE_NUMBER):
                found.append(f"{path.relative_to(ROOT)}:{number}: {line.strip()[:110]}")
    return found


def shared_with_layer(shared) -> list[str]:
    """A parameter of the engine as a whole that a component moves into a layer
    (P.<shared> + an offset): the engine refuses that number (WP-499, AC-4)."""
    pattern = re.compile(r"P\.(" + "|".join(shared) + r")\b\s*\+")
    found = []
    for path in sorted(UI_SRC.rglob("*")):
        if path.suffix not in (".svelte", ".ts") or str(path.relative_to(UI_SRC)) in EXEMPT:
            continue
        for number, line in enumerate(path.read_text().splitlines(), start=1):
            if pattern.search(line):
                found.append(f"{path.relative_to(ROOT)}:{number}: {line.strip()[:110]}")
    return found


REGISTRY = ROOT / "ui" / "src" / "lib" / "params" / "registry.ts"


def registry_off(specs) -> list[str]:
    """The registry against the engine's spec (#539 A20): no entry with numbers
    of its own (`entry` takes them from SPEC), and every parameter the engine
    reads in it. It held its own: 100 of 232 were missing, 8 ranges and 16
    defaults were off."""
    found = []
    text = REGISTRY.read_text()
    for number, line in enumerate(text.splitlines(), start=1):
        if re.search(r"\{ id: P\.[a-z0-9_]+,", line):
            found.append(f"{REGISTRY.relative_to(ROOT)}:{number}: an entry with numbers of its own; use entry(P.<name>, ...)")
    entries = re.findall(r"entry\(P\.([a-z0-9_]+),", text)
    listed = set(entries)
    # A parameter listed twice: two branches each added it (the sample
    # engine's 18), and the randomizer and the table saw it
    # twice. The check only asked for one at least.
    for name in sorted({n for n in entries if entries.count(n) > 1}):
        found.append(f"{REGISTRY.relative_to(ROOT)}: {name} is listed {entries.count(name)} times")
    for name in sorted(specs):
        if not specs[name]["unread"] and name not in listed:
            found.append(f"{REGISTRY.relative_to(ROOT)}: {name} is read by the engine and missing")
    return found


CONTROL = re.compile(r"<(?:Knob|NumberField|Slider)\b(.*?)/>", re.S)
OWN_PARAM = re.compile(r"\bparamId=\{P\.([a-z0-9_]+)(?:\s*\+[^}]*)?\}")
OWN_BOUND = re.compile(r"\b(min|max)=\{(-?[0-9.]+)\}")


def controls_off(specs) -> list[str]:
    """A control with a range of its own that is not the engine's (#539 A20):
    the LFO rate went to 20 Hz on its knob and to 20000 in the registry. Knobs,
    number fields and sliders, whole elements: some are written over lines. A
    parameter that only the drawn control names is ui/tests/ranges.test.ts'."""
    found = []
    for path in sorted(UI_SRC.rglob("*.svelte")):
        text = path.read_text()
        for m in CONTROL.finditer(text):
            param = OWN_PARAM.search(m.group(1))
            sp = specs.get(param.group(1)) if param else None
            for which, bound in OWN_BOUND.findall(m.group(1)) if sp else []:
                if float(bound) != sp[which]:
                    number = text.count("\n", 0, m.start()) + 1
                    found.append(f"{path.relative_to(ROOT)}:{number}: {param.group(1)} {which} {float(bound):g}, the engine's {sp[which]:g}")
    return found


def main() -> int:
    names, constants, shared, of_the_player, specs = parse()
    held = parse_scenes({name for name, _ in names})
    text = render(names, constants, shared, of_the_player, specs, held)
    if "--check" not in sys.argv:
        OUT.write_text(text)
        print(f"{OUT.relative_to(ROOT)}: {len(names)} parameters")
        return 0
    status = 0
    if not OUT.exists() or OUT.read_text() != text:
        print(f"{OUT.relative_to(ROOT)} is out of date: run scripts/gen-ui-params.py")
        status = 1
    bare = bare_numbers()
    if bare:
        print("Engine parameters addressed by a bare number (use P.<name> from $lib/params/engine):")
        print("\n".join("  " + line for line in bare))
        status = 1
    moved = shared_with_layer(shared)
    if moved:
        print("Parameters of the engine as a whole given a layer's number (they have none in B to D):")
        print("\n".join("  " + line for line in moved))
        status = 1
    off = registry_off(specs)
    if off:
        print("The registry otherwise than the engine's spec:")
        print("\n".join("  " + line for line in off))
        status = 1
    ranges = controls_off(specs)
    if ranges:
        print("Controls with a range other than the engine's:")
        print("\n".join("  " + line for line in ranges))
        status = 1
    if status == 0:
        print(f"UI parameters: {len(names)} names and specs in step with param.zig, none addressed by a bare number, none shared given a layer, the registry and the controls' ranges the engine's")
    return status


if __name__ == "__main__":
    sys.exit(main())
