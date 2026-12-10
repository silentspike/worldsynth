#!/usr/bin/env python3
"""The genetic breeder on the running UI (#510, AC-4).

Seeds the breeder, breeds a generation, plays variants, and checks what the
UI sent to the engine: every value within the range of its parameter and on
its steps (ui/src/lib/params/registry.ts), nothing of the master, the layer
strip, the arpeggiator or the macros, and only numbers of the layer shown.

Needs the engine and the UI running (UITestClient). Run from the repository
root: python3 scripts/check-breeder.py [--layer b]
"""
import argparse
import re
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

from ui_test import UITestClient  # noqa: E402

LAYER_STRIDE = 1000
LEFT_ALONE = {"Master", "Layer", "Arp", "Macros"}
# States of playing, not of the sound (a frozen delay holds what it has).
STATES = {"fx_delay_freeze"}


def numbers() -> dict[str, int]:
    text = (ROOT / "ui/src/lib/params/engine.ts").read_text()
    block = text[text.index("export const P = {"):]
    block = block[: block.index("}")]
    return {name: int(value) for name, value in re.findall(r"^\s+(\w+): (\d+),", block, re.M)}


def registry(by_name: dict[str, int]) -> dict[int, dict]:
    text = (ROOT / "ui/src/lib/params/registry.ts").read_text()
    entries = {}
    for line in text.splitlines():
        m = re.search(r"\{ id: P\.(\w+), label: '([^']*)', group: '(\w+)', min: (-?[\d.]+), max: (-?[\d.]+), "
                      r"step: ([\d.]+),.*perLayer: (true|false)", line)
        if not m:
            continue
        name, label, group, low, high, step, per_layer = m.groups()
        entries[by_name[name]] = dict(name=name, label=label, group=group, min=float(low), max=float(high),
                                      step=float(step), per_layer=per_layer == "true")
    return entries


def on_step(value: float, meta: dict) -> bool:
    if meta["step"] <= 0:
        return True
    steps = (value - meta["min"]) / meta["step"]
    return abs(steps - round(steps)) < 1e-6


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--layer", default="a", choices="abcd")
    args = parser.parse_args()
    layer = "abcd".index(args.layer)
    meta_of = registry(numbers())

    c = UITestClient()
    sent: list[tuple[int, float]] = []
    try:
        c.click(testid=f"radio-layer-{args.layer}")
        time.sleep(0.3)
        # The breeder stands behind the mod matrix.
        if c.find_by_testid("btn-mod-breed") is not None:
            c.click(testid="btn-mod-breed")
            time.sleep(0.3)
        for mode in ("quick", "deep"):
            c.click(testid=f"radio-breed-mode-{mode}")
            c.ws_log_start("set_param")
            c.click(testid="btn-breed-seed") if c.find_by_testid("btn-breed-seed") else None
            seeded = c.ws_log_stop().get("log", [])
            if seeded:
                print(f"FAIL {mode}: seeding sent {len(seeded)} values (it may only prepare the variants)")
                return 1
            c.ws_log_start("set_param")
            c.click(testid="btn-breed-play-0")
            time.sleep(0.3)
            c.click(testid="btn-breed-select-0")
            c.click(testid="btn-breed-select-3")
            c.click(testid="btn-breed-go")
            time.sleep(0.3)
            c.click(testid="btn-breed-play-5")
            time.sleep(0.3)
            sent += [(int(e["id"]), float(e["value"])) for e in c.ws_log_stop().get("log", [])]
            print(f"{mode}: {len(sent)} values sent so far")
        shot = c.screenshot(name="wp510-breeder")
        print("screenshot", shot)
    finally:
        c.close()

    bad = []
    for number, value in sent:
        if number // LAYER_STRIDE != layer:
            bad.append(f"{number}: not a number of layer {args.layer.upper()}")
            continue
        meta = meta_of.get(number % LAYER_STRIDE)
        if meta is None:
            bad.append(f"{number}: no entry in the registry")
        elif meta["name"] in STATES:
            bad.append(f"{number} ({meta['name']}): a state of playing, to be left alone")
        elif meta["group"] in LEFT_ALONE or not meta["per_layer"]:
            bad.append(f"{number} ({meta['name']}): {meta['group']}, to be left alone")
        elif not (meta["min"] <= value <= meta["max"]):
            bad.append(f"{number} ({meta['name']}): {value} outside {meta['min']}..{meta['max']}")
        elif not on_step(value, meta):
            bad.append(f"{number} ({meta['name']}): {value} not on a step of {meta['step']}")
    groups = sorted({meta_of[n % LAYER_STRIDE]["group"] for n, _ in sent if n % LAYER_STRIDE in meta_of})
    print(f"sent {len(sent)} values of {len({n for n, _ in sent})} parameters, groups {groups}")
    for line in bad[:20]:
        print("  BAD", line)
    print("PASS" if sent and not bad else "FAIL")
    return 0 if sent and not bad else 1


if __name__ == "__main__":
    sys.exit(main())
