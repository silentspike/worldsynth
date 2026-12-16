"""Distortion test suite — what the shapers add that is not harmonic, and what they do when moved.

  <Shaper>-Alias  a high sine driven hard: what lies between its harmonics
  High-Alias      the same for all seven at once in the tier High
  Ultra-Alias     and in the tier Ultra
  Tier-Promise    what each tier promises at C8, for every shaper
  Clean-Level     nothing shaped, the sound comes through at its level
  Drive-Ride      the drive turned from 0 to 1 and back leaves no steps
  Tone-Ride       the same for the tone
  Shaper-Switch   one shaper put in the place of another does not click

A shaper makes harmonics without end. Those above half the sample rate fold
back and land where no harmonic of the tone is. That is what the first group
measures, for seven shapers (the bitcrusher is a staircase and meant to be
one): a sine at C6, C7 and C8 with the drive at 0.9 (15 times), the effect
alone, the tone control open. Counted is the energy up to 20 kHz that lies
on no harmonic of the tone, against all energy up to 20 kHz. Below 20 Hz
nothing is counted (the effect has a DC blocker); above 20 kHz neither: what
folds from just above half the sample rate to just below it is not heard.
The worst of the three notes stands. 60 dB down is as good as inaudible
under the tone and scores 10; 50 dB scores 9, 40 dB 8. These run in the
tier Eco, which the engine starts in.

High-Alias and Ultra-Alias repeat the measurement at the same three notes
in the two higher tiers; the worst of the 21 recordings of a tier stands.

Each quality tier promises how little folds back at C8 (50, 60 and 75 dB
down), and each shaper runs at the rate it needs for that. Tier-Promise
holds all seven shapers in all three tiers against it; all 21 have to hold. A
path has a floor of its own: what lies off the harmonics of the same tone
without the effect. Against a quiet recording that floor stands higher
(the rectifier puts out a fifth of what goes in), so it is taken against
the level of each recording, and a promise below it, plus 3 dB, counts as
kept at that level.

Clean-Level takes the hard clip with no drive on a tone that stays below
full scale: then the shaper does nothing, and what is left is the path
around it and the tone lowpass, whose response is known. Three high notes
are compared with the same notes without the effect.

The three last tests hold a tone and move a control. A step is everywhere in
the spectrum, a harmonic is not: the energy further than 400 Hz from the
tone and from each of its harmonics (`fx_mix.between_harmonics_db`), up to
20 kHz as above, may not be more with the control moving than with it
steady (3 dB, or stay below -70 dB).

Every quantity is measured twice: on the capture of the engine and on what
came back through the UR22 loopback (`score_ur22_semantic`).
"""
import threading
import time

import numpy as np

from ..core.capture import record_raw, load_capture
from ..core import reference_take
from ..core.transport import TransportAdapter
from ..core.reading import TARGET
from .chorus_flanger_phaser import _note_hz, _steady
from .fx_mix import between_harmonics_db

_RECORDING_MAP: dict[str, list[str]] = {}

SINE = 0
DRIVE, MIX, TONE_CONTROL, MODE, TIER = 71, 72, 73, 82, 195

# name, value of the mode parameter
SHAPERS = (("Tube", 0), ("Tape", 1), ("Fuzz", 2), ("Fold", 3), ("Rectify", 5), ("Diode", 6), ("Clip", 7))
ALIAS_NOTES = (84, 96, 108)  # C6, C7, C8: 1047, 2093 and 4186 Hz
ALIAS_DRIVE = 0.9
TOP_HZ = 20_000.0
# The tone is steady and its harmonics are lines: what is further than this
# from each of them is not theirs.
LINE_HZ = 15.0

# name, value of the tier parameter, what it promises at C8 in dB
TIERS = (("Eco", 0, -50.0), ("High", 1, -60.0), ("Ultra", 2, -75.0))


TIER_NOTE = 108


def _tier_recording(shaper: str, tier: str, note: int) -> str:
    """Eco is the tier the alias tests run in: their recordings are the ones."""
    if tier == "Eco":
        return f"dist_{shaper.lower()}_n{note}"
    return f"dist_{shaper.lower()}_{tier.lower()}_n{note}"


CLEAN_NOTES = (108, 120, 127)  # 4186, 8372 and 12544 Hz
# The tone lowpass of the effect with the control open: one pole at 20 kHz.
TONE_OPEN_HZ = 20_000.0

HELD = 83  # B5, 987.8 Hz
SWITCHED = (("Tape", 1), ("Tube", 0), ("Diode", 6))

RECORDINGS: dict[str, list[str]] = {}
for _name, _ in SHAPERS:
    RECORDINGS[f"{_name}-Alias"] = [f"dist_{_name.lower()}_n{_note}" for _note in ALIAS_NOTES]
for _tier, _, _ in TIERS[1:]:
    RECORDINGS[f"{_tier}-Alias"] = [_tier_recording(_name, _tier, _note) for _name, _ in SHAPERS for _note in ALIAS_NOTES]
RECORDINGS["Tier-Promise"] = [_tier_recording(_name, _tier, TIER_NOTE) for _name, _ in SHAPERS for _tier, _, _ in TIERS] + [
    f"dist_plain_n{TIER_NOTE}"]
RECORDINGS["Clean-Level"] = [f"dist_{_kind}_n{_note}" for _note in CLEAN_NOTES for _kind in ("plain", "clean")]
RECORDINGS["Drive-Ride"] = ["dist_held_tape", "dist_drive_ride"]
RECORDINGS["Tone-Ride"] = ["dist_held_tape", "dist_tone_ride"]
RECORDINGS["Shaper-Switch"] = [f"dist_held_{_name.lower()}" for _name, _ in SWITCHED] + ["dist_shaper_switch"]


def get_result_recording_map() -> dict[str, list[str]]:
    return dict(_RECORDING_MAP)


def _spectrum(signal: np.ndarray, sr: int):
    """Power spectrum under a Nuttall window (its skirts are far below anything measured here)."""
    x = signal.astype(np.float64)
    turn = 2.0 * np.pi * np.arange(len(x)) / len(x)
    window = 0.355768 - 0.487396 * np.cos(turn) + 0.144232 * np.cos(2 * turn) - 0.012604 * np.cos(3 * turn)
    return np.abs(np.fft.rfft(x * window)) ** 2, np.fft.rfftfreq(len(x), 1.0 / sr)


def off_and_all(signal: np.ndarray, sr: int, f0: float, top_hz: float = TOP_HZ, line_hz: float = LINE_HZ) -> tuple:
    """Energy per sample from 20 Hz to `top_hz` on no harmonic of `f0`, and all of it from 20 Hz to `top_hz`."""
    spectrum, freqs = _spectrum(signal, sr)
    nearest = np.round(freqs / f0) * f0
    on_line = (np.abs(freqs - nearest) <= line_hz) & (nearest >= 0.5 * f0)
    heard = (freqs >= 20.0) & (freqs <= top_hz)
    # Per sample, so that recordings of different lengths compare.
    scale = 1.0 / float(len(signal)) ** 2
    return float(spectrum[heard & ~on_line].sum() * scale), float(spectrum[heard].sum() * scale)


def off_harmonics_db(signal: np.ndarray, sr: int, f0: float, top_hz: float = TOP_HZ, line_hz: float = LINE_HZ) -> float:
    """Energy from 20 Hz to `top_hz` on no harmonic of `f0`, against all energy from 20 Hz to `top_hz`, in dB."""
    off, everything = off_and_all(signal, sr, f0, top_hz, line_hz)
    return float(10.0 * np.log10(off / (everything + 1e-30) + 1e-30))


def tone_level_db(signal: np.ndarray, sr: int, f0: float, line_hz: float = LINE_HZ) -> float:
    """Level of the tone at `f0` alone, in dB (not calibrated: for differences)."""
    spectrum, freqs = _spectrum(signal, sr)
    return float(10.0 * np.log10(spectrum[np.abs(freqs - f0) <= line_hz].sum() + 1e-30))


def tone_open_db(hz: float, sr: int) -> float:
    """What the tone lowpass does at `hz` with the control open: y += a (x - y), a = 1 - exp(-2 pi fc / sr)."""
    a = 1.0 - np.exp(-2.0 * np.pi * TONE_OPEN_HZ / sr)
    return float(20.0 * np.log10(abs(a / (1.0 - (1.0 - a) * np.exp(-2j * np.pi * hz / sr)))))


def _alias_score(db: float) -> int:
    if db <= -60.0:
        return 10
    if db <= -50.0:
        return 9
    if db <= -40.0:
        return 8
    if db <= -30.0:
        return 6
    return 3


def _judge(load) -> list[dict]:
    """Measure and score all tests on one path.

    `load(name)` returns (left, right, sample_rate) of a recording, or None
    when that path has no such recording; a test without its recordings is
    left out.
    """
    judged: list[dict] = []

    def mono(name: str):
        recording = load(name)
        if recording is None:
            return None
        left, right, sr = recording
        return _steady(left + right, sr), sr

    for name, _ in SHAPERS:
        found = []
        for note in ALIAS_NOTES:
            recording = mono(f"dist_{name.lower()}_n{note}")
            if recording is None:
                break
            signal, sr = recording
            found.append(off_harmonics_db(signal, sr, _note_hz(note)))
        if len(found) != len(ALIAS_NOTES):
            continue
        worst = max(found)
        score = _alias_score(worst)
        judged.append({
            "name": f"{name}-Alias", "objective_score": score, "passed": score >= TARGET, "gate": "quality",
            "detail": "off the harmonics " + ", ".join(
                f"{db:.1f}dB at {_note_hz(note):.0f}Hz" for db, note in zip(found, ALIAS_NOTES)),
            "alias_db": worst,
        })

    for tier, _, _ in TIERS[1:]:
        found = {}
        for name, _ in SHAPERS:
            for note in ALIAS_NOTES:
                recording = mono(_tier_recording(name, tier, note))
                if recording is not None:
                    found[(name, note)] = off_harmonics_db(recording[0], recording[1], _note_hz(note))
        if len(found) != len(SHAPERS) * len(ALIAS_NOTES):
            continue
        worst = max(found, key=found.get)
        score = _alias_score(found[worst])
        by_shaper = {name: max(db for (shaper, _), db in found.items() if shaper == name) for name, _ in SHAPERS}
        judged.append({
            "name": f"{tier}-Alias", "objective_score": score, "passed": score >= TARGET, "gate": "quality",
            "detail": f"worst of {len(found)}: {worst[0]} {found[worst]:.1f}dB at {_note_hz(worst[1]):.0f}Hz; by shaper "
            + ", ".join(f"{name} {db:.1f}" for name, db in by_shaper.items()),
            "alias_db": found[worst],
        })

    plain = mono(f"dist_plain_n{TIER_NOTE}")
    in_tiers = {(name, tier): mono(_tier_recording(name, tier, TIER_NOTE)) for name, _ in SHAPERS for tier, _, _ in TIERS}
    if plain is not None and all(recording is not None for recording in in_tiers.values()):
        tone_hz = _note_hz(TIER_NOTE)
        floor, _ = off_and_all(plain[0], plain[1], tone_hz)
        broken = []
        parts = []
        worst_margin = None
        highest_floor = None
        for tier, _, promised in TIERS:
            found = {}
            for name, _ in SHAPERS:
                off, everything = off_and_all(*in_tiers[(name, tier)], tone_hz)
                db = float(10.0 * np.log10(off / (everything + 1e-30) + 1e-30))
                # What the path adds on its own, against this recording.
                resolved = float(10.0 * np.log10(floor / (everything + 1e-30) + 1e-30)) + 3.0
                highest_floor = resolved if highest_floor is None else max(highest_floor, resolved)
                held_at = max(promised, resolved)
                found[name] = db
                if db > held_at:
                    broken.append(f"{name} in {tier} {db:.1f}dB (path {resolved:.1f}dB)")
                margin = held_at - db
                worst_margin = margin if worst_margin is None else min(worst_margin, margin)
            worst = max(found, key=found.get)
            parts.append(f"{tier} (promised {promised:.0f}): worst {worst} {found[worst]:.1f}dB")
        total = len(SHAPERS) * len(TIERS)
        score = 10 if not broken else 6 if len(broken) <= 2 else 3
        judged.append({
            "name": "Tier-Promise", "objective_score": score, "passed": score >= TARGET, "gate": "quality",
            "detail": f"{total - len(broken)}/{total} kept at C8; " + "; ".join(parts)
            + (f"; broken: {', '.join(broken)}" if broken else "")
            + f"; the path resolves {highest_floor:.1f}dB for the quietest of them",
            "promises_broken": len(broken), "worst_margin_db": worst_margin,
        })

    off_by = []
    for note in CLEAN_NOTES:
        plain, clean = mono(f"dist_plain_n{note}"), mono(f"dist_clean_n{note}")
        if plain is None or clean is None:
            break
        hz = _note_hz(note)
        change = tone_level_db(clean[0], clean[1], hz) - tone_level_db(plain[0], plain[1], hz)
        off_by.append(change - tone_open_db(hz, clean[1]))
    if len(off_by) == len(CLEAN_NOTES):
        worst = max(abs(value) for value in off_by)
        score = 10 if worst <= 0.1 else 9 if worst <= 0.25 else 8 if worst <= 0.5 else 6 if worst <= 1.0 else 3
        judged.append({
            "name": "Clean-Level", "objective_score": score, "passed": score >= TARGET, "gate": "quality",
            "detail": "off its level by " + ", ".join(
                f"{value:+.2f}dB at {_note_hz(note):.0f}Hz" for value, note in zip(off_by, CLEAN_NOTES)),
            "level_error_db": worst,
        })

    held_hz = _note_hz(HELD)

    def between(name: str):
        recording = mono(name)
        return None if recording is None else between_harmonics_db(recording[0], recording[1], held_hz, top_hz=TOP_HZ)

    for test, steady_names, moved_name in (
        ("Drive-Ride", ["dist_held_tape"], "dist_drive_ride"),
        ("Tone-Ride", ["dist_held_tape"], "dist_tone_ride"),
        ("Shaper-Switch", [f"dist_held_{name.lower()}" for name, _ in SWITCHED], "dist_shaper_switch"),
    ):
        steadies = [between(name) for name in steady_names]
        moved = between(moved_name)
        if moved is None or any(value is None for value in steadies):
            continue
        steady = max(steadies)
        blind = reference_take.blind([mono(name) for name in steady_names], mono(moved_name), held_hz, steady)
        if blind:
            judged.append(reference_take.not_judged(test, blind))
            continue
        score = reference_take.moved_score(moved, steady)
        judged.append({
            "name": test, "objective_score": score, "passed": score >= TARGET, "gate": "quality",
            "detail": f"between the harmonics {moved:.1f}dB (steady {steady:.1f}dB)",
            "between_db": moved, "between_steady_db": steady,
        })
    return judged


def score_ur22_semantic(results: list[dict], calibration: dict) -> None:
    """Judge the loopback recordings by the same measurements as the captures.

    The runner has already checked that each loopback recording is the
    capture (level, position, added clicks). The lower of the two scores
    stands.
    """
    from ..core.capture import load_ur22_segment

    def load(name: str):
        return load_ur22_segment(name, calibration=calibration)

    by_name = {result.get("name"): result for result in results}
    for judged in _judge(load):
        result = by_name.get(judged["name"])
        if result is None:
            continue
        verify = result.get("ur22_verify_score")
        score = float(judged["objective_score"])
        if verify is not None:
            score = min(score, float(verify))
        result["ur22_score"] = round(score, 1)
        result["ur22_detail"] = judged["detail"] + (
            f" | capture match {float(verify):.1f}" if verify is not None else "")
        result["ur22_semantic"] = True


def recordings_for(test_filter: set[str] | None) -> set[str] | None:
    """The recordings the chosen tests need (None: all), or a ValueError naming the unknown ones."""
    if not test_filter:
        return None
    unknown = sorted(set(test_filter) - set(RECORDINGS))
    if unknown:
        raise ValueError(f"fx_distortion has no test {', '.join(unknown)}; its tests: {', '.join(RECORDINGS)}")
    return {name for test in test_filter for name in RECORDINGS[test]}


def run_fx_distortion_suite(adapter: TransportAdapter, calibration: dict, test_filter: set[str] | None = None) -> list[dict]:
    """Run the tests of the distortion; with `test_filter`, only those tests' recordings."""
    needed = recordings_for(test_filter)
    fixture = adapter.fixture
    ws_send = adapter.ws_send
    _RECORDING_MAP.clear()
    _RECORDING_MAP.update(RECORDINGS)
    captures: dict[str, tuple] = {}

    def sp(param_id, value):
        adapter.set_param(param_id, value)

    def flush():
        flush_ui = getattr(adapter, "flush_ui", None)
        if callable(flush_ui):
            flush_ui()
        time.sleep(0.05)

    def record(name: str, note: int, duration_s: float = 3.0, during=None):
        """Hold `note` and record it in stereo. `during(t0)` runs meanwhile."""
        if needed is not None and name not in needed:
            return
        flush()
        adapter.note_on(note, 100)
        time.sleep(0.8)  # attack, and the effect has settled
        box: dict = {}
        thread = threading.Thread(target=lambda: box.update(path=record_raw(ws_send, name, duration_s)))
        started = time.time()
        thread.start()
        if during is not None:
            during(started)
        thread.join()
        adapter.note_off(note)
        time.sleep(0.6)
        captures[name] = load_capture(box["path"])

    adapter.reset()
    sp(fixture.get("osc_engine", 10), SINE)
    sp(fixture.get("osc_level", 13), 1.0)
    sp(28, 1.0)  # filter_bypass: the plain oscillator
    sp(TONE_CONTROL, 1.0)

    print(f"\n  [1/3] {len(SHAPERS)} shapers driven hard at {len(ALIAS_NOTES)} notes, in every tier...")
    sp(TIER, 0)
    sp(DRIVE, ALIAS_DRIVE)
    sp(MIX, 1.0)
    for name, mode in SHAPERS:
        sp(MODE, mode)
        for note in ALIAS_NOTES:
            record(f"dist_{name.lower()}_n{note}", note)
    for tier_name, tier, _ in TIERS[1:]:
        sp(TIER, tier)
        for name, mode in SHAPERS:
            sp(MODE, mode)
            for note in ALIAS_NOTES:
                record(_tier_recording(name, tier_name, note), note)
    sp(TIER, 0)

    print("  [2/3] Nothing shaped: the level of three high notes...")
    sp(MODE, 7)  # clip
    sp(DRIVE, 0.0)
    for note in CLEAN_NOTES:
        sp(MIX, 0.0)
        record(f"dist_plain_n{note}", note)
        sp(MIX, 1.0)
        record(f"dist_clean_n{note}", note)


    print("  [3/3] Drive, tone and shaper moved under a held note...")
    sp(DRIVE, 0.5)
    for name, mode in SWITCHED:
        sp(MODE, mode)
        record(f"dist_held_{name.lower()}", HELD, 4.0)
    sp(MODE, SWITCHED[0][1])

    def ride(param_id: int):
        def turn(started: float, duration_s: float = 4.0, steps: int = 160):
            for step in range(steps + 1):
                t = step / steps
                sp(param_id, 1.0 - abs(2.0 * t - 1.0))  # 0 -> 1 -> 0
                wait = started + t * duration_s - time.time()
                if wait > 0:
                    time.sleep(wait)
        return turn

    sp(DRIVE, 0.0)
    record("dist_drive_ride", HELD, 4.0, during=ride(DRIVE))
    sp(DRIVE, 0.5)
    sp(TONE_CONTROL, 0.0)
    record("dist_tone_ride", HELD, 4.0, during=ride(TONE_CONTROL))
    sp(TONE_CONTROL, 1.0)

    def switch(started: float):
        for at, (_, mode) in zip((1.0, 2.0, 3.0), SWITCHED[1:] + SWITCHED[:1]):
            wait = started + at - time.time()
            if wait > 0:
                time.sleep(wait)
            sp(MODE, mode)

    record("dist_shaper_switch", HELD, 4.0, during=switch)

    sp(MIX, 0.0)
    sp(28, 0.0)
    flush()

    results = _judge(captures.get)
    if test_filter:
        results = [result for result in results if result["name"] in test_filter]
    for result in results:
        print(f"    {result['name']:<15} {result['objective_score']:>4.1f}  {result['detail']}")
    total = sum(r["objective_score"] for r in results)
    print(f"\n  FX Distortion Suite: {total:.1f}/{len(test_filter or RECORDINGS) * 10}")
    return results
