"""The map the quality meter reads its alias risk from, measured, and held against the engine.

The quality meter says how much folds back of what plays. It does
not guess: it looks up what was measured. What a tier changes is two stages
(src/dsp/quality.zig): the wave warps of the oscillators (fold, clip,
bitcrush) and the distortion effect. So each of them is measured here, on a
saw from C1 to C8, at several amounts or drives, in each tier, and the
plain saw beside them: all that lies between the harmonics below 20 kHz,
under the harmonics (`between_harmonics`, as `quality_tiers` measures it).
The UI ships these figures (ui/src/lib/data/alias-map.json) and takes, for
the highest note that sounds, what each active stage folds back.

One tone is measured. Two through a shaper mix into each other, and that is
not in the map. A filter that takes the highs away before the distortion
leaves less to fold back than the map says.

  1-MapHolds  the map the UI ships against what the engine does now:
              every cell within 6 dB, or both under -90 dB; each cell finds a
              line planted into its take 3 dB over it, or has no value; and a
              higher tier folds back no more than the one below (3 dB)
  2-MapBetween  what the meter shows between the cells, for three notes and an
              amount that are not in the map: the engine folds back at most
              6 dB more than shown. (Too much is never shown either: each cell
              holds both ways in 1, and between them it shows no more than the
              loudest cell beside.)
  3-OtherOscillators  the map was measured on oscillator 1 at the pitch of the
              key: what the meter shows for oscillator 2 (a fold as the map
              has it, a bitcrush at 1x in every tier), for a square under a fold and
              a fuzz, and for an oscillator an octave up (the note it sounds
              at), held as in 2

What folds back is a property of the calculation, so the suite can also be played
through the built plugin, without a sound card and faster than it lasts:
`python3 -m audio_ears.suites.alias_map worldsynth.clap`.

With ALIAS_MAP_WRITE=1 (there: --write) the run writes the map it measured over the one the
UI ships; such a run is the making of the map, not a test of it, and 1
says so. FM and the filter's drive run at 1x in every tier and are not in
the map: the meter names them as not measured.
"""
from __future__ import annotations

import json
import math
import os
from pathlib import Path

import numpy as np

from ..analyzers.objective.harmonics import between_harmonics
from ..core.checks import Check, MissingTake, Rig, Takes, run_checks
from ..core.reading import Reading, at_most
from ..core.transport import TransportAdapter
from .quality_tiers import OSC1_ENGINE, TIER, TIERS, WARP_AMOUNT, WARP_MODE, WAVE_SAW, _note_hz, hold, piece, prepare

MAP_PATH = Path(__file__).resolve().parents[2] / "ui" / "src" / "lib" / "data" / "alias-map.json"
OSC1_LEVEL, OSC1_OCTAVE = 13, 12
OSC2_ENGINE, OSC2_LEVEL, OSC2_WARP_MODE, OSC2_WARP_AMOUNT = 15, 18, 142, 143
DIST_DRIVE, DIST_MIX, DIST_TONE, DIST_MODE = 71, 72, 73, 82
# How much folds back goes by where the last harmonic under 24 kHz lies, not by the pitch alone: closer together above C6.
NOTES = (24, 36, 60, 84, 90, 96, 102, 108)  # C1, C2, C4, C6, F#6, C7, F#7, C8
BETWEEN_NOTES = (30, 93, 105)  # F#1, A6, A7: in the middle of two notes of the map
TONE_S = 1.0
# Of a low note the harmonics lie so close that 1 s tells nothing between them: at C1 no line planted 42 dB down was found.
LOW, LOW_TONE_S = 36, 8.0
SEEN = 0.6  # a cell that sees less of the band than this has no value
# And each cell proves itself: a line this far over what it reads is planted into its take, here in the band, halfway between
# two harmonics and a fifth of their distance beside either. One that is not found there, and the cell has no value.
PLANT_OVER_DB, PLANT_HZ, PLANT_BETWEEN = 3.0, (1000.0, 5000.0, 12000.0, 19000.0), (0.2, 0.5, 0.8)
FLOOR_DB = -90.0  # under this a cell is "nothing" and two of them agree

# stage name, its parameter writes for an amount, the amounts measured
WARPS = (("fold", 7), ("clip", 8), ("bitcrush", 9))
# The fold is without a step at its seam at 0 and at 1 and loudest between: more amounts than a warp that only grows.
WARP_AMOUNTS = {"fold": (0.25, 0.5, 0.7, 0.85, 1.0), "clip": (0.5, 1.0), "bitcrush": (0.5, 1.0)}
SHAPERS = (("tube", 0), ("tape", 1), ("fuzz", 2), ("fold", 3), ("rectify", 5), ("diode", 6), ("clip", 7))
DRIVES = (0.5, 0.9)
BETWEEN_AMOUNTS = {"warp_fold": 0.6, "warp_clip": 0.75, "warp_bitcrush": 0.75}  # a shaper: the drive below
BETWEEN_DRIVE = 0.7


def stages() -> list[tuple[str, float, list[tuple[int, float]]]]:
    """Every cell of the map but tier and note: (stage, amount, writes)."""
    out: list[tuple[str, float, list[tuple[int, float]]]] = [("saw", 0.0, [])]
    out += [_warp(name, mode, amount) for name, mode in WARPS for amount in WARP_AMOUNTS[name]]
    out += [_shaper(name, mode, drive) for name, mode in SHAPERS for drive in DRIVES]
    return out


def between() -> list[tuple[str, float, list[tuple[int, float]]]]:
    """Every stage once, at an amount that lies between two of the map."""
    return ([_warp(name, mode, BETWEEN_AMOUNTS[f"warp_{name}"]) for name, mode in WARPS]
            + [_shaper(name, mode, BETWEEN_DRIVE) for name, mode in SHAPERS])


def _warp(name: str, mode: int, amount: float):
    return f"warp_{name}", amount, [(WARP_MODE, mode), (WARP_AMOUNT, amount)]


def _shaper(name: str, mode: int, drive: float):
    # The tone open: the most a shaper can fold back; the map holds for every tone setting.
    return f"dist_{name}", drive, [(DIST_MODE, mode), (DIST_DRIVE, drive), (DIST_MIX, 1.0), (DIST_TONE, 1.0)]


# (what plays, the writes that set it, the cell of the map the meter goes by: stage, amount, the tier it reads or the one
# that is set, semitones above the key)
OTHERS = (
    ("osc2_fold", [(OSC1_LEVEL, 0.0), (OSC2_ENGINE, 1), (OSC2_LEVEL, 1.0), (OSC2_WARP_MODE, 7), (OSC2_WARP_AMOUNT, 0.7)], ("warp_fold", 0.7, None, 0)),
    ("osc2_bitcrush", [(OSC1_LEVEL, 0.0), (OSC2_ENGINE, 1), (OSC2_LEVEL, 1.0), (OSC2_WARP_MODE, 9), (OSC2_WARP_AMOUNT, 1.0)], ("warp_bitcrush", 1.0, "eco", 0)),
    # The saw stands for the other basic waves: the square is the one with the harder edges.
    ("square_fold", [(OSC1_ENGINE, 2), (WARP_MODE, 7), (WARP_AMOUNT, 0.7)], ("warp_fold", 0.7, None, 0)),
    ("square_fuzz", [(OSC1_ENGINE, 2), (DIST_MODE, 2), (DIST_DRIVE, 0.9), (DIST_MIX, 1.0), (DIST_TONE, 1.0)], ("dist_fuzz", 0.9, None, 0)),
    ("octave_up_fold", [(OSC1_OCTAVE, 1), (WARP_MODE, 7), (WARP_AMOUNT, 0.7)], ("warp_fold", 0.7, None, 12)),
)
OTHER_NOTES = (60, 96)
OTHER_TAKES = tuple(f"am_{name}_{tier}_n{note}" for name, _w, _c in OTHERS for tier in TIERS for note in OTHER_NOTES)


def tone_s(note: int) -> float:
    return LOW_TONE_S if note <= LOW else TONE_S


def folded_db(mono, sr: int, sounds: int) -> float:
    """All that lies between the harmonics of the note that `sounds`, under them, in dB; ValueError where that cannot be seen."""
    held = piece(mono, sr, tone_s(sounds))
    lines = between_harmonics(held, sr, _note_hz(sounds), max_size=1 << 18)
    if lines["seen"] < SEEN:
        raise ValueError(f"only {100 * lines['seen']:.0f} % of the band lies between the harmonics of note {sounds}")
    if (hidden := _hidden_at(held, sr, sounds, lines)) is not None:
        raise ValueError(f"note {sounds}: a line {PLANT_OVER_DB:g} dB over the {lines['sum_db']:.1f} dB read is not found at {hidden:.0f} Hz")
    return float(lines["sum_db"])


def _hidden_at(held: np.ndarray, sr: int, sounds: int, lines: dict) -> float | None:
    """Where a line just over what was read is not found, or None. Under FLOOR_DB nothing is shown, so no line under it has to be."""
    line_db = max(lines["sum_db"], FLOOR_DB) + PLANT_OVER_DB
    # A line adds its power; 1 dB less than that may be found of it.
    enough = 10.0 * math.log10(10.0 ** (lines["sum_db"] / 10.0) + 10.0 ** (line_db / 10.0)) - 1.0
    turn = 2.0 * np.pi * np.arange(len(held)) / sr
    for near_hz in PLANT_HZ:
        for beside in PLANT_BETWEEN:
            hz = (near_hz // lines["f0_hz"] + beside) * lines["f0_hz"]
            if hz > 19900.0:
                continue
            line = 10.0 ** ((lines["harmonics_db"] + line_db) / 20.0) * np.sin(hz * turn)
            # Turned over as well: on a line that is there already it may cancel, but not both ways.
            if not any(between_harmonics(held + way * line, sr, _note_hz(sounds), max_size=1 << 18)["sum_db"] >= enough for way in (1.0, -1.0)):
                return hz
    return None


def take_name(stage: str, amount: float, tier: str, note: int) -> str:
    return f"am_{stage}_{int(round(amount * 100))}_{tier}_n{note}"


ALL_TAKES = tuple(take_name(stage, amount, tier, note)
                  for stage, amount, _ in stages() for tier in TIERS for note in NOTES)
BETWEEN_TAKES = tuple(take_name(stage, amount, tier, note)
                      for stage, amount, _ in between() for tier in TIERS for note in BETWEEN_NOTES)


def _neutral(rig: Rig) -> None:
    rig.set(WARP_MODE, 0)
    rig.set(WARP_AMOUNT, 0.0)
    rig.set(DIST_MIX, 0.0)


def play_map(rig: Rig) -> None:
    _play(rig, stages(), NOTES)


def play_between(rig: Rig) -> None:
    _play(rig, between(), BETWEEN_NOTES)


def _play(rig: Rig, what, notes) -> None:
    for stage, amount, writes in what:
        _neutral(rig)
        for pid, value in writes:
            rig.set(pid, value)
        for tier, (value, _promise) in TIERS.items():
            rig.set(TIER, value)  # before the key: a note keeps the tier it starts with
            rig.settle(0.1)
            for note in notes:
                hold(rig, take_name(stage, amount, tier, note), tone_s(note), note)
    _neutral(rig)


def play_others(rig: Rig) -> None:
    for name, writes, _cell in OTHERS:
        _neutral(rig)
        for pid, value in writes:
            rig.set(pid, value)
        for tier, (value, _promise) in TIERS.items():
            rig.set(TIER, value)
            rig.settle(0.1)
            for note in OTHER_NOTES:
                hold(rig, f"am_{name}_{tier}_n{note}", TONE_S, note)
        for pid, value in ((OSC1_ENGINE, WAVE_SAW), (OSC1_LEVEL, 1.0), (OSC1_OCTAVE, 0), (OSC2_LEVEL, 0.0), (OSC2_WARP_MODE, 0), (OSC2_WARP_AMOUNT, 0.0)):
            rig.set(pid, value)
    _neutral(rig)


def judge_others(takes: Takes) -> list[Reading]:
    where = "ui/src/lib/utils/aliasRisk.ts (oscillatorStages), src/engine/engine.zig (edges2_may, needs_os), src/dsp/warp_edges.zig (wave_of)"
    shipped = (_shipped() or {}).get("map")
    if not shipped:
        return [at_most("the UI ships a map", math.nan, nine=0.0, ten=-1.0, unit="", where=where, hint=f"{MAP_PATH} missing")]
    readings = []
    for name, _writes, (stage, amount, read_at, up) in OTHERS:
        worst, at, under, under_at = -math.inf, "", -math.inf, ""
        for tier in TIERS:
            for note in OTHER_NOTES:
                mono, sr = takes.mono(f"am_{name}_{tier}_n{note}")
                db = folded_db(mono, sr, note + up)
                shown = shown_db(shipped, stage, amount, read_at or tier, note + up)
                if shown is None or not math.isfinite(db):
                    return [at_most(f"{name}: a cell without a value", math.nan, nine=0.0, ten=-1.0, unit="", where=where, hint=f"{tier} note {note}")]
                over = max(db, FLOOR_DB) - max(shown, FLOOR_DB)
                here = f"{tier} key {note}: measured {db:.1f}, shown {shown:.1f}"
                if over > worst:
                    worst, at = over, here
                if (bad := max(shown, FLOOR_DB) - max(db, FLOOR_DB)) > under:
                    under, under_at = bad, here
        # Not judged: a figure too bad is no danger, but a large one says that the map does not fit what plays.
        print(f"    {name}: the meter over the engine by at most {under:.1f} dB ({under_at})", flush=True)
        readings.append(at_most(f"{name}: the engine over what the meter shows, the worst", worst, nine=6.0, ten=3.0, unit="dB", where=where, hint=at))
    return readings


def measure(takes: Takes, what=None, notes=NOTES) -> dict:
    """The map as the UI reads it: {stage: {amount: {tier: {note: dB}}}}; None for a take not measured."""
    cells: dict = {}
    for stage, amount, _ in what or stages():
        for tier in TIERS:
            for note in notes:
                try:
                    mono, sr = takes.mono(take_name(stage, amount, tier, note))
                    db = folded_db(mono, sr, note)
                except (ValueError, KeyError, FileNotFoundError, MissingTake):
                    db = None
                cells.setdefault(stage, {}).setdefault(f"{amount:g}", {}).setdefault(tier, {})[str(note)] = (
                    None if db is None or not math.isfinite(db) else round(max(db, FLOOR_DB - 10.0), 1))
    return cells


# What the plugin says of its build, where it is what plays the takes (main).
_plugin: dict | None = None


def _shipped() -> dict | None:
    try:
        return json.loads(MAP_PATH.read_text())
    except (OSError, ValueError):
        return None


def write_map(cells: dict, engine: dict | None = None) -> None:
    MAP_PATH.parent.mkdir(parents=True, exist_ok=True)
    doc = {"about": "Measured by audio_ears/suites/alias_map.py: all between the harmonics below 20 kHz, "
                    "under the harmonics, in dB, of a saw at each note through each stage.",
           "notes": list(NOTES), "tiers": list(TIERS), "engine": engine or {}, "map": cells}
    MAP_PATH.write_text(json.dumps(doc, indent=1) + "\n")


def judge_map(takes: Takes) -> list[Reading]:
    cells = measure(takes)
    return _against_shipped(cells) + _tier_order(cells)


def shown_db(cells: dict, stage: str, amount: float, tier: str, note: int) -> float | None:
    """What the meter shows there (ui/src/lib/utils/aliasRisk.ts): the louder of the two notes beside it, and a line between two amounts."""
    def at(row: dict) -> float | None:
        notes = sorted(int(n) for n in row)
        if not notes[0] <= note <= notes[-1]:
            return None
        beside = {max((n for n in notes if n <= note), default=notes[0]), min((n for n in notes if n >= note), default=notes[-1])}
        values = [row[str(n)] for n in beside]
        return None if None in values else max(values)
    points = [(0.0, at(cells["saw"]["0"][tier]))] + sorted((float(a), at(tiers[tier])) for a, tiers in cells[stage].items())
    for (x0, y0), (x1, y1) in zip(points, points[1:]):
        if amount <= x1:
            return None if y0 is None or y1 is None else y0 + (y1 - y0) * (amount - x0) / (x1 - x0)
    return points[-1][1]


def judge_between(takes: Takes) -> list[Reading]:
    where = "ui/src/lib/utils/aliasRisk.ts (stageDb), ui/src/lib/data/alias-map.json"
    shipped = (_shipped() or {}).get("map")
    if not shipped:
        return [at_most("the UI ships a map", math.nan, nine=0.0, ten=-1.0, unit="", where=where, hint=f"{MAP_PATH} missing")]
    return _between(measure(takes, between(), BETWEEN_NOTES), shipped, where)


def _between(cells: dict, shipped: dict, where: str) -> list[Reading]:
    worst, at, missing = -math.inf, "", 0
    for stage, amounts in cells.items():
        for amount, tiers in amounts.items():
            for tier, notes in tiers.items():
                for note, db in notes.items():
                    shown = shown_db(shipped, stage, float(amount), tier, int(note))
                    if db is None or shown is None:
                        missing += 1
                        continue
                    # Under the floor it is nothing, whatever is shown.
                    over = max(db, FLOOR_DB) - max(shown, FLOOR_DB)
                    if over > worst:
                        worst, at = over, f"{stage} {amount} {tier} note {note}: measured {db:.1f}, shown {shown:.1f}"
    readings = [at_most("between the cells: the engine over what the meter shows, the worst", worst if math.isfinite(worst) else math.nan,
                        nine=6.0, ten=3.0, unit="dB", where=where, hint=at or "no cell to compare")]
    if missing:
        readings.append(at_most("cells without a value", float(missing), nine=0.0, ten=-1.0, unit="", where=where,
                                hint="a take that could not be measured, or a cell the map lacks"))
    return readings


def _against_shipped(cells: dict) -> list[Reading]:
    where = "ui/src/lib/data/alias-map.json against the engine; src/dsp/quality.zig (what a tier oversamples)"
    if os.environ.get("ALIAS_MAP_WRITE") == "1":
        # Which engine measured it: build and commit, of the plugin (main) or of the engine that runs.
        from ..core.engine_info import engine_info
        write_map(cells, _plugin or engine_info())
        return [at_most("the map was written by this run, not held against one", math.nan, nine=0.0, ten=-1.0,
                        unit="", where=where, hint="run again without ALIAS_MAP_WRITE to test it")]
    shipped = (_shipped() or {}).get("map")
    if not shipped:
        return [at_most("the UI ships a map", math.nan, nine=0.0, ten=-1.0, unit="", where=where,
                        hint=f"{MAP_PATH} missing: make it with ALIAS_MAP_WRITE=1")]
    worst, at = 0.0, ""
    missing = 0
    for stage, amounts in cells.items():
        for amount, tiers in amounts.items():
            for tier, notes in tiers.items():
                for note, db in notes.items():
                    ship = shipped.get(stage, {}).get(amount, {}).get(tier, {}).get(note)
                    if db is None or ship is None:
                        missing += 1
                        continue
                    if db < FLOOR_DB and ship < FLOOR_DB:
                        continue
                    if abs(db - ship) > worst:
                        worst, at = abs(db - ship), f"{stage} {amount} {tier} note {note}: measured {db:.1f}, shipped {ship:.1f}"
    readings = [at_most("the shipped map against the engine, the worst cell", worst, nine=6.0, ten=3.0, unit="dB",
                        where=where, hint=at or "every cell agrees")]
    if missing:
        readings.append(at_most("cells without a value", float(missing), nine=0.0, ten=-1.0, unit="",
                                where=where, hint="a take that could not be measured, or a cell the map lacks"))
    return readings


def _tier_order(cells: dict) -> list[Reading]:
    worst, at = -math.inf, ""
    order = list(TIERS)
    for stage, amounts in cells.items():
        for amount, tiers in amounts.items():
            for note in map(str, NOTES):
                for lower, upper in zip(order, order[1:]):
                    lo, up = tiers.get(lower, {}).get(note), tiers.get(upper, {}).get(note)
                    if lo is None or up is None or (lo < FLOOR_DB and up < FLOOR_DB):
                        continue
                    if up - lo > worst:
                        worst, at = up - lo, f"{stage} {amount} note {note}: {upper} {up:.1f} dB against {lower} {lo:.1f} dB"
    return [at_most("a higher tier against the one below, the worst", worst if math.isfinite(worst) else math.nan,
                    nine=3.0, ten=0.0, unit="dB", where="src/dsp/quality.zig, src/engine/engine.zig (os_latency_of)",
                    hint=at or "no cell to compare")]


NOT_OVER_THE_LOOP = "the loop's own floor lies far above what is measured here, and a run that writes the map would write it from the loop"

CHECKS = [
    Check("1-MapHolds", "quality", play_map, judge_map, ALL_TAKES, not_over_the_loop=NOT_OVER_THE_LOOP,
          about="the alias map of the quality meter against the engine, and the order of the tiers"),
    Check("2-MapBetween", "quality", play_between, judge_between, BETWEEN_TAKES, not_over_the_loop=NOT_OVER_THE_LOOP,
          about="what the quality meter shows between the notes and amounts of its map, against the engine"),
    Check("3-OtherOscillators", "quality", play_others, judge_others, OTHER_TAKES, not_over_the_loop=NOT_OVER_THE_LOOP,
          about="what the quality meter shows for oscillator 2 and for an oscillator an octave up, against the engine"),
]


def run_alias_map_suite(adapter: TransportAdapter, calibration: dict, test_filter: set[str] | None = None) -> list[dict]:
    """Measure the map and hold the UI's against it (all checks, or those named in `test_filter`)."""
    return run_checks(adapter, calibration, CHECKS, test_filter=test_filter, prepare=prepare)


def main(argv: list[str] | None = None) -> int:
    """The suite without a sound card: `python3 -m audio_ears.suites.alias_map worldsynth.clap [--write] [test ...]`."""
    import argparse
    from ..core.clap_host import Library
    from ..core.offline import run_offline
    ap = argparse.ArgumentParser(prog="python3 -m audio_ears.suites.alias_map", description=main.__doc__)
    ap.add_argument("clap", help="the built worldsynth.clap")
    ap.add_argument("--write", action="store_true", help="write the map measured, as ALIAS_MAP_WRITE=1 does")
    ap.add_argument("tests", nargs="*", help=", ".join(check.name for check in CHECKS))
    args = ap.parse_args(argv)
    if unknown := set(args.tests) - {check.name for check in CHECKS}:
        ap.error(f"no such test: {', '.join(sorted(unknown))}")
    if args.write:
        global _plugin
        with Library(args.clap) as library:
            _plugin = library.build_info()
        os.environ["ALIAS_MAP_WRITE"] = "1"
    results = run_offline(args.clap, CHECKS, prepare, set(args.tests))
    return 0 if results and all(result["passed"] for result in results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
