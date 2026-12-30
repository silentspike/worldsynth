#!/usr/bin/env python3
"""Which control of the window sets which engine parameter, read from the window itself.

Walks the views of a running window (its tabs, its drawers, the cards an
engine or a filter type brings) and writes audio_ears/data/ui_controls.json:
for each parameter of a layer the control a suite works on the UI path. The
suites had a table written by hand; it lacked 60 parameters that have a
control, and each of them was sent past the window without a word.

  scripts/ui-controls-table.py            walk and write
  scripts/ui-controls-table.py --check    walk and fail where the file differs

The engine and the window have to run (WORLDSYNTH_WS_HOST, WORLDSYNTH_WS_PORT).
"""
import json
import re
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
from audio_ears.core import matrix  # noqa: E402
from audio_ears.core.engine_defaults import engine_defaults  # noqa: E402
from audio_ears.core.transport import _engine_layer  # noqa: E402

OUT = ROOT / "audio_ears" / "data" / "ui_controls.json"

# Rows of tabs, each with the tabs that show the row: the LFO's two rows stand one in the other.
VIEWS = ((r"tab-filter-\d", []), (r"tab-env-\w+", []), (r"tab-lfo-\w+", []), (r"radio-lfo-\d", ["tab-lfo-lfo"]),
         (r"btn-mseg-tab-\d", []),
         (r"radio-eq-band-\d", []),
         (r"btn-header-(?:keys|seq|arp|chord|voice)", []), (r"btn-header-(?:osc|neural)-view", []))
# What opens over the rest of the window and closes by the same button.
DRAWERS = {f"btn-header-{name}" for name in ("a11y", "input", "macros", "morph", "params", "presets", "rand", "tuning")}
# The handiest of several controls for one parameter.
KINDS = ("value", "select", "toggle", "choice", "surface")


def unsaid(control: dict, before: dict[int, float], after: dict[int, float]) -> list[int]:
    """What moved in the engine with a control that names neither its parameter nor it among what it `moves` or `leads`."""
    named = {*control["params"], *control.get("moves", ()), *control.get("leads", ())}
    return sorted(number for number, value in after.items() if number not in named and value != before.get(number, value))


def engine_values(read=lambda: _engine_layer(0), tries: int = 4) -> dict[int, float]:
    """What the engine holds. Reading changes nothing, so one that a busy machine left without an answer is asked again."""
    for left in reversed(range(tries)):
        try:
            return read()
        except (TimeoutError, OSError) as e:
            if not left:
                raise
            print(f"the engine's values: {e}; once more", flush=True)


def walk(client, read=engine_values) -> list[dict]:
    """Every control of the window once for each set of parameters it serves, with the click that shows it."""
    found: dict[tuple, dict] = {}

    def look(via: list[str]) -> set[tuple]:
        known, entries = len(found), client.controls()
        for entry in entries:
            found.setdefault((entry["testid"], tuple(entry["params"])), {**entry, "via": via})
        new = len(found) - known
        if new or not via:
            print(f"{' > '.join(via) or 'the window as it starts':44} {len(entries):4} controls, {new} new, {len(found)} in all", flush=True)
        return {(entry["testid"], tuple(entry["params"])) for entry in entries}

    def click(testid: str) -> None:
        try:
            client.click(testid=testid, instant=True)
        except TimeoutError as e:
            # A tab may be clicked twice, a switch not.
            if not any(re.fullmatch(group, testid) for group, _before in VIEWS):
                raise
            print(f"{testid}: {e}; once more", flush=True)
            client.click(testid=testid, instant=True)
        time.sleep(0.2)

    def init() -> None:
        try:
            client.init()
        except TimeoutError as e:
            print(f"INIT: {e}; once more", flush=True)
            client.init()

    init()
    # A drawer left open would pass for a part of the window, and the first click on its button would shut it.
    for entry in client.controls():
        if entry["testid"] in DRAWERS and entry.get("pressed"):
            click(entry["testid"])
    start = look([])
    firsts = {}
    for group, before in VIEWS:
        tabs = {entry["testid"]: entry.get("pressed") for entry in found.values() if re.fullmatch(group, entry["testid"])}
        first = next(testid for testid, pressed in tabs.items() if pressed)
        seen = {}
        for tab in [first, *sorted(set(tabs) - {first})]:
            click(tab)
            seen[tab] = look([*before, tab])
        click(first)
        firsts[group] = first
        # What stood there at the start and goes with another tab needs the first one.
        for key in seen[first]:
            if any(key not in there for there in seen.values()):
                found[key]["via"] = [*[tab for tab in found[key]["via"] if tab != first], first]
    for button in sorted(testid for testid, _params in start
                         if testid in DRAWERS):
        click(button)
        look([button])
        click(button)
    # What a choice or a switch brings: an engine its card, a warp its amount, the noise its colour.
    for control in [entry for entry in found.values() if entry["params"] and entry["kind"] in ("select", "toggle", "choice")]:
        testid, via = control["testid"], control["via"]
        if control["disabled"] or any(not step.startswith(("tab-", "radio-", "btn-mseg-tab-", "btn-header-")) for step in via):
            continue
        drawers = [step for step in via if not any(re.fullmatch(group, step) for group, _before in VIEWS)]
        for step in via:
            click(step)
        texts = [option["text"] for option in control["options"] if not option["disabled"]] if control["kind"] == "select" else [None]
        for text in texts:
            before = read()
            if text is None:
                click(testid)
            else:
                client.select(testid=testid, value=text, instant=True)
                time.sleep(0.2)
            if more := unsaid(control, before, read()):
                control.setdefault("unsaid", {}).update({number: text for number in more})
                print(f"{testid}{'' if text is None else '=' + text} moved {more} as well, and does not say so", flush=True)
            look([*via, testid if text is None else f"{testid}={text}"])
        for step in drawers:
            click(step)
        init()
        for group, _before in VIEWS:
            click(firsts[group])
    init()
    return list(found.values())


def table(controls: list[dict]) -> dict[str, dict]:
    """Parameter (within its layer) → the control to work it by."""
    held = engine_defaults()
    best: dict[int, tuple] = {}
    rows: dict[tuple, dict[float, str]] = {}
    less = {}  # the button beside a row that takes one away
    for order, control in enumerate(controls):
        params = control["params"]
        if not params or params[0] >= 1000:
            continue
        single, kind = len(params) == 1, control["kind"]
        if kind == "set" and single and control["sets"][0] == held.get(params[0], 0) - 1:
            less[params[0]] = control["testid"]
        if kind == "choice" and single:
            rows.setdefault((params[0], *control["via"]), {})[float(control["sets"][0])] = control["testid"]
        for number in params:
            if number not in held:  # shown, and marked as not connected
                continue
            way = kind if single and kind in KINDS else "surface"
            if way == "toggle" and not isinstance(control["sets"][0], (int, float)):
                way = "surface"
            rank = (KINDS.index(way), len(control["via"]), order)
            if number not in best or rank < best[number][0]:
                best[number] = (rank, way, control)
    # The cells of the matrix: any slot's route is made by them, whichever slot they stood for during the walk.
    cells = {matrix.key_of(*control["sets"][:2]): control["testid"] for control in controls
             if control["kind"] == "route" and control["params"][:1] == [matrix.BASE]}
    out = {}
    if cells:
        for number in matrix.NUMBERS:
            out[str(number)] = {"testid": next(iter(cells.values())), "kind": "route", "via": [matrix.VIEW]}
            best.pop(number, None)
        out[str(matrix.BASE)]["cells"] = cells
    for number, (_rank, way, control) in sorted(best.items()):
        entry = {"testid": control["testid"], "kind": "knob" if way == "value" else way}
        if way == "choice":
            entry["testid"] = rows[(number, *control["via"])][min(rows[(number, *control["via"])])]
        # A card that an engine brings is there while the suite has that engine on: nothing to click.
        clicks = [step for step in control["via"] if any(re.fullmatch(group, step) for group, _before in VIEWS) or step in DRAWERS]
        if clicks:
            entry["via"] = clicks
        if len(clicks) < len(control["via"]):
            entry["with"] = control["via"][-1]
        if control.get("moves"):
            entry["moves"] = control["moves"]
        if control.get("leads"):
            entry["leads"] = control["leads"]
        if way == "select":
            choices: dict[str, str] = {}
            for option in control["options"]:
                if option["sets"] and not option["disabled"]:
                    choices.setdefault(f"{option['sets'][0]:g}", option["text"])
            entry["choices"] = choices
        elif way == "choice":
            entry["choices"] = {f"{value:g}": testid for value, testid in sorted(rows[(number, *control["via"])].items())}
            if number in less:
                entry["less"] = less[number]
        elif way == "toggle":
            entry |= {"on": control["sets"][0], "off": control["off"][0]}
        out[str(number)] = entry
    return dict(sorted(out.items(), key=lambda row: int(row[0])))


def main() -> int:
    from ui_test import UITestClient
    client = UITestClient()
    try:
        controls = walk(client)
    finally:
        client.close()
    made, silent = table(controls), [control for control in controls if control.get("unsaid")]
    print(f"{len(silent)} choices and switches move a parameter they do not name" + "".join(
        f"\n  {control['testid']}: {sorted(control['unsaid'])}" for control in silent))
    text = "{\n" + ",\n".join(f'  "{number}": {json.dumps(entry, ensure_ascii=False)}' for number, entry in made.items()) + "\n}\n"
    if "--check" in sys.argv[1:]:
        held = json.loads(OUT.read_text()) if OUT.exists() else {}
        off = sorted({*held, *made}, key=int)
        off = [number for number in off if held.get(number) != made.get(number)]
        for number in off:
            print(f"{number}: the file has {held.get(number)}, the window {made.get(number)}")
        print(f"{len(made)} parameters with a control, {len(off)} otherwise than in {OUT.relative_to(ROOT)}")
        return 1 if off or silent else 0
    OUT.write_text(text)
    print(f"{OUT.relative_to(ROOT)}: {len(made)} parameters with a control")
    return 1 if silent else 0


if __name__ == "__main__":
    sys.exit(main())
