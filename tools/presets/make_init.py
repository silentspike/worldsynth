#!/usr/bin/env python3
"""The init presets of the factory bank, made anew from the build's defaults
(#202): one per engine family, every value the default of param.zig, as the
INIT button sets it, oscillator 1 on that engine (the subtractive one is the
defaults alone). Run after the defaults change (a merge that changes
param.zig), then checked and measured:

    python3 -I tools/presets/make_init.py --tool zig-out/bin/worldsynth-presets

Writes presets/factory/init/init-<family>.wsp (the neural one to
presets/held_back until its engine ships), then `check --factory` (the
loudness per engine is the engines' matter: a failure is reported, not
hidden) and `analyse --write` (their character for the browser).
"""

from __future__ import annotations

import argparse
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
INIT = ROOT / "presets" / "factory" / "init"
# Made like the others and kept out of the bank, so that no build ships them:
# without a model the neural oscillator is silent.
HELD_BACK = {"neural": ROOT / "presets" / "held_back"}

# The engine value of oscillator 1 for each family (param.zig OSC_ENGINE_*);
# None: the defaults alone.
FAMILIES = {
    "subtractive": None, "fm": 6, "wavetable": 7, "granular": 8, "spectral": 9, "physical": 10,
    "phase-distortion": 11, "formant": 12, "sample": 13, "neural": 14, "genetic": 15,
}
LABELS = {"fm": "FM", "phase-distortion": "Phase Distortion"}


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--tool", required=True)
    args = ap.parse_args(argv)
    for folder in (INIT, *HELD_BACK.values()):
        folder.mkdir(parents=True, exist_ok=True)
    for family, engine in FAMILIES.items():
        label = LABELS.get(family, family.capitalize())
        if engine is None:
            description = "The init sound of WorldSynth: every value at its default, as the INIT button sets it."
            sets: list[str] = []
        else:
            description = f"The init sound with the {label} engine on oscillator 1: every other value at its default, as the INIT button sets it."
            sets = ["--set", f"osc1_engine={engine}"]
        subprocess.run([args.tool, "new", "--name", f"Init {label}", "--category", "init", "--tags", f"{family},clean",
                        "--author", "WorldSynth", "--description", description, *sets,
                        "--out", str(HELD_BACK.get(family, INIT) / f"init-{family}.wsp")], check=True, capture_output=True)
    print(f"make_init: {len(FAMILIES) - len(HELD_BACK)} init presets in {INIT.relative_to(ROOT)}, {len(HELD_BACK)} held back")
    check = subprocess.run([args.tool, "check", "--factory", str(INIT)], capture_output=True, text=True)
    print(check.stdout.strip())
    analyse = subprocess.run([args.tool, "analyse", "--write", str(INIT)], capture_output=True, text=True)
    print("\n".join(line for line in analyse.stdout.splitlines() if line.strip()))
    return 0


if __name__ == "__main__":
    sys.exit(main())
