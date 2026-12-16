"""A suite that names a parameter beside its number means that one."""
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
NUMBERS = {name: int(number) for name, number in
           re.findall(r"^\s+([a-z][a-z0-9_]+) = (\d+),", (ROOT / "src/engine/param.zig").read_text(), re.M)}
SET = re.compile(r"\b(?:set_param|sp)\((\d+), [^#\n]*#\s*([a-z][a-z0-9]*_[a-z0-9_]+)")


def named(source: str) -> list[tuple[int, str]]:
    return [(int(number), name) for number, name in SET.findall(source)]


def test_the_number_is_that_of_the_parameter_named_beside_it():
    # scene_morph set the envelope on 52 to 55, the first LFO, under the names of 40 to 43. Two others called the chorus
    # (68 to 70) by names that no parameter has: what is not in param.zig is wrong as well.
    found = {path.name: named(path.read_text()) for path in sorted((ROOT / "audio_ears/suites").glob("*.py"))}
    wrong = [f"{file}: {number} is not {name} ({NUMBERS.get(name, 'no parameter')})" for file, sets in found.items()
             for number, name in sets if NUMBERS.get(name) != number]
    assert wrong == []
    assert len(found["scene_morph.py"]) >= 10  # it does read them


def test_a_wrong_number_is_seen():
    assert named("adapter.set_param(52, 0.005)   # env_attack\nsp(50, 0)  # sine LFO\nsp(68, 0)  # fx_reverb_enabled") == [
        (52, "env_attack"), (68, "fx_reverb_enabled")]
    assert "fx_reverb_enabled" not in NUMBERS
    assert NUMBERS["env_attack"] == 40 and NUMBERS["lfo_depth"] == 52
