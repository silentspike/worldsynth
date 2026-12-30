"""What the engine holds after INIT, from the table it is built from (src/engine/param.zig).

INIT is compared with this and not with an earlier INIT: were that one wrong,
the next would be wrong the same way and nobody would see it.
"""
from __future__ import annotations

import functools
import importlib.util
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def _generator():
    """scripts/gen-ui-params.py, the one reader of param.zig."""
    spec = importlib.util.spec_from_file_location("gen_ui_params", ROOT / "scripts" / "gen-ui-params.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _value(expression: str, text: str) -> int:
    """A size in param.zig: numbers and its named constants, multiplied and added."""
    total = 0
    for product in expression.split("+"):
        part = 1
        for factor in (f.strip() for f in product.split("*")):
            if not factor.isdigit():
                factor = _value(re.search(rf"^pub const {factor}: usize = ([^;]+);", text, re.M).group(1), text)
            part *= int(factor)
        total += part
    return total


@functools.cache
def raw_ranges() -> dict[str, tuple[int, int]]:
    """The blocks of parameters without a name, {name of the first number: (first number, how many)}: RAW_STATE_RANGES,
    which is what the engine reports."""
    text = _generator().PARAM_ZIG.read_text()
    block = re.search(r"^pub const RAW_STATE_RANGES = .*?\{\n(.*?)^\};", text, re.M | re.S).group(1)
    return {base: (_value(base, text), _value(count, text)) for base, count in re.findall(r"\.\{ (\w+), ([^}]+) \}", block)}


@functools.cache
def engine_ranges() -> dict[int, tuple[float, float]]:
    """What the engine takes of each parameter, by its number within a layer."""
    names, _constants, _shared, specs = _generator().parse()
    return {number: (float(specs[name]["min"]), float(specs[name]["max"])) for name, number in names}


@functools.cache
def engine_defaults() -> dict[int, float]:
    """Default of every parameter by its number, the layer included (layer * 1000 + number).

    What the layers share has no number in B to D (param.zig, SHARED_IDS)."""
    names, constants, shared, specs = _generator().parse()
    number_of, constant = dict(names), dict(constants)
    layer_a = {number: float(specs[name]["default"]) for name, number in names}
    blocks = raw_ranges()
    for first, count in blocks.values():
        for number in range(first, first + count):
            layer_a.setdefault(number, 0.0)
    # What a sound begins with beside its named parameters (ParamSnapshot.init_defaults). The first route: LFO 1 to the cutoff.
    layer_a[constant["MOD_MATRIX_BASE"] + 2] = 0.65
    # The user's wavetable: key 0 a sine, key 1 a saw of eight harmonics.
    user = constant["WT_USER_BASE"]
    layer_a[user] = 1.0
    for n in range(8):
        layer_a[user + constant["WT_USER_HARMONICS"] + n] = 1.0 / (n + 1)
    # The genome there as well: 32 partials at 1/n, then tilt, odd and even, formant, peak and motion.
    genome, count = blocks["GENOME_BASE"]
    for n in range(count - 5):
        layer_a[genome + n] = 1.0 / (n + 1)
    layer_a.update(zip(range(genome + count - 5, genome + count), (0.0, -0.3, 0.5, 0.5, 0.0)))
    whole = {number_of[name] for name in shared}
    defaults = dict(layer_a)
    for layer in range(1, constant["LAYER_COUNT"]):
        for number, value in layer_a.items():
            if number not in whole:
                defaults[layer * constant["LAYER_STRIDE"] + number] = value
        # Layers B to D are off until they are switched on.
        defaults[layer * constant["LAYER_STRIDE"] + number_of["layer_on"]] = 0.0
    return defaults
