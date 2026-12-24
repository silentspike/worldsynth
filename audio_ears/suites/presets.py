"""The factory presets: each one sounds, stays clean and dies away.

Every preset must score at least 9 in each test of this suite, the init
presets too; a bank with a preset below 9 is not released. Each
preset of the engine's factory bank (`preset_list`, or those under the
prefixes of `WS_PRESETS`, e.g. `init/`) is loaded by name, as a player
loads it, and played these ways:

  1-Note      one note C3 at velocity 100: loud enough, clean, no offset
  2-Chord     C3 E3 G3 B3 at velocity 100: loud enough, clean
  3-Again     C3, then C3 once more two seconds after it ended: the second
              strike sounds like the first (a spectral engine once played
              only its first note after a reset)
  4-FullChord eight keys C3 to C5 at velocity 127: below -1 dBTP and never
              at the output limiter (a full chord ran into it at master 1.0)
  5-DiesAway  after the key is let go, the sound is gone within the time its
              release, its delay and its reverb ring on by their values
              (core/ringing.py); one that takes more than 30 s fails by that
  8-InTune    D2 D4 F#4 A4 C#5 A5 D6 and the chord of four against C4: what the
              sound has beside the partials of the key is no more than at C4,
              and its partials stand as far from the key as there. In the
              chord each key is asked for the partials the sound has at C4,
              where it stands 20 dB over the other keys; a key without one is
              named as not judged, and a chord without any fails. Detune, drift, LFOs,
              chord memory and the effects that repeat or smear are still for
              these takes (STILL); a preset of one voice plays no chord. And
              C4 held five seconds
              with all of it on: the middle of the sound's power is on the key
  6-Plugin    (offline, with `--clap`) the preset loaded into the plugin
              through CLAP preset-load and played there sounds sample for
              sample as the engine's own render of it: a difference is a
              finding in the plugin's way, not a tolerance
  7-OwnOutput (offline, with `--clap`) granular and spectral with the layer's
              own output as their source: the level does not grow

A test is named `<preset>:<test>`, e.g. `init-fm:3-Again` (the file name,
unique in a bank by its naming scheme), so one can be run again by itself
(`--test init-fm:3-Again`). Every check starts from
the engine's reset state and loads its preset anew.

The limits are those of the sound check (`worldsynth-presets sound`, -1 dBTP)
and of a preset someone can play: a held note at -36 LUFS or more is a 9
(the quietest init preset that sounds, physical, once stood at -41.7 LUFS).
"""
from __future__ import annotations

import json
import os
import threading
import time
from pathlib import Path

import numpy as np

from ..analyzers.objective.echoes import level_db
from ..analyzers.objective.courses import note_hz as key_hz
from ..analyzers.objective.in_tune import FLOOR_DB, beside_keys, has_key, middle_of_power, octaves_down, on_key, on_keys
from ..analyzers.objective.loudness import OFFSET_DB, k_filter
from ..analyzers.objective.peaks import true_peak_dbtp
from ..core.checks import INTERNAL as INTERNAL_PATH, Check, Rig, Takes, recording_map, run_checks
from ..core.reading import NotApplicable, NotMeasured, Reading, at_least, at_most, near
from ..core.ringing import layers_of_engine, layers_of_file, one_voice, ring_s
from ..core.transport import TransportAdapter
from ..core.ws import engine_param_values

WHERE_PRESET = "presets/factory (the preset's values)"
WHERE_ENGINE = "src/engine/engine.zig (the engine of the preset's oscillators)"
WHERE_OUTPUT = "src/engine/output_stage.zig (master volume, limiter at 0.95)"

LIMITER = 0.95
SILENT_FLOOR = -200.0  # a silent take reads this instead of -inf, so the text says how far off

C3 = 48
NOTE = ([C3], 100, 0.1, 1.6)
CHORD = ([C3, 52, 55, 59], 100, 0.1, 2.6, 5.0)
FULL = ([C3, 52, 55, 59, 60, 64, 67, 72], 127, 0.1, 2.6, 5.0)
AGAIN = ([C3], 100, (0.1, 1.1), (3.1, 4.1), 5.5)
LOUD_NINE, LOUD_TEN = -36.0, -30.0  # LUFS of a held note or chord
PEAK_NINE, PEAK_TEN = -1.0, -3.0  # dBTP of a note or chord
FULL_PEAK_TEN = -2.0  # dBTP: a full chord at 127 may come closer
AGAIN_NINE, AGAIN_TEN = 3.0, 1.0  # dB the second strike may differ from the first
TAIL_NINE, TAIL_TEN = -50.0, -70.0  # dB of what rings on against the held note
DC_NINE, DC_TEN = -50.0, -70.0  # dBFS of the mean
# 8-InTune. No C5, no C6: a source transposed twice puts its partials there on partials of the right key (worked out for
# partials at 1/n: all of them), on these keys beside it. A tenth of the power is ten dB under the sound, 4.5 % is 0.2 dB
# of it; 5 cents is about what the ear tells apart in held tones (0.3 %).
HOME = 60
KEYS = (38, 62, 66, 69, 73, 81, 86)  # with the four of KEY_CHORD: a chord is judged against its keys
KEY_CHORD = (62, 66, 69, 73)  # the phrase `chord` from D4
HELD = ([HOME], 100, 0.1, 5.1)  # the phrase `sustain` on C4
KEY_NAMES = {38: "D2", 62: "D4", 66: "F#4", 69: "A4", 73: "C#5", 81: "A5", 86: "D6"}
BESIDE_NINE, BESIDE_TEN = 10.0, 4.5  # % of the power, more than at C4
# % of the power of a chord beside its keys, more than each key has by itself: a key that was not played and stands ten dB
# under one of the four brings 0.1 of 4.1, at 4.5 % of one 0.045 of 4.045.
CHORD_BESIDE_NINE, CHORD_BESIDE_TEN = (100 * x / (len(KEY_CHORD) + x) for x in (BESIDE_NINE / 100, BESIDE_TEN / 100))
TUNE_NINE, TUNE_TEN = 5.0, 2.0  # cents from where the partials stand at C4
# 8-InTune asks two things. Whether every source of the sound goes with the key: what sets sources apart on purpose, or
# smears them, is still for those takes (parameter -> its number, the value that stills it). Two oscillators ten cents
# apart beat for 2.4 s at D2: a take of 1.5 s reads them anywhere between the two, up to 10 cents from its reading at C4,
# and a delay or a reverb splits the partials of a sound that dies away. And whether the sound as it is, nothing stilled,
# stands on the key as a whole: the middle of its power over five seconds of C4, two beats of oscillators 2.7 cents apart.
STILL = {
    "osc1_detune": (11, 0.0), "osc2_detune": (16, 0.0), "osc3_detune": (21, 0.0),
    "osc1_uni_detune": (156, 0.0), "osc2_uni_detune": (162, 0.0), "osc3_uni_detune": (168, 0.0),
    "drift_amount": (152, 0.0), "lfo_depth": (52, 0.0), "lfo2_depth": (132, 0.0), "chord_on": (258, 0.0),
    "fx_reverb_mix": (61, 0.0), "fx_delay_mix": (65, 0.0), "fx_chorus_mix": (68, 0.0), "fx_phaser_mix": (153, 0.0),
}
PITCHED = 0.5  # halfway between noise and a tone (`has_key` at C4): below, a sound has no key to be in tune with
# The sounds that may have none: drums and effects. A sound cannot tell by itself: a sine 60 cents beside C4 and a bell
# whose loudest partial is there look the same. The category is in the name (src/presets/taxonomy.zig).
NO_KEY = ("percussion", "fx")
RING_MAX_S = 30.0  # a preset that rings on longer by its values fails 5-DiesAway
TAIL_END_S = 0.3  # the end of the take, where the sound has to be gone
SILENCE_DB = -100.0  # dBFS RMS of a held note below which nothing sounded


# ── the engine, asked on a connection of its own ─────────────────────────

def _ask(obj: dict, want: tuple[str, ...], timeout: float = 6.0) -> dict:
    from ..core import ws as wsmod
    s = wsmod.ws_connect()
    try:
        wsmod.ws_send_text(s, json.dumps(obj))
        end = time.time() + timeout
        while time.time() < end:
            raw = wsmod.ws_recv(s, timeout=max(0.1, end - time.time()))
            if raw is None:
                continue
            try:
                m = json.loads(raw)
            except ValueError:
                continue
            # A list answers with its type, a command with ok and its action.
            if m.get("type") in want or m.get("action") in want or m.get("ok") is False or m.get("type") == "error":
                return m
    finally:
        s.close()
    raise TimeoutError(f"no {want} for {obj}")


def factory_refs() -> list[str]:
    """The presets of the engine's factory bank (under WS_PRESETS' prefixes, if set)."""
    answer = _ask({"cmd": "preset_list"}, ("preset_list",), timeout=10.0)
    refs = sorted(p["ref"] for p in answer.get("presets", []) if p.get("bank") == "factory")
    prefixes = [p for p in os.environ.get("WS_PRESETS", "").split(",") if p]
    if prefixes:
        refs = [r for r in refs if any(r.startswith(p) for p in prefixes)]
    return refs


def _testid_of(name: str) -> str:
    """The UI's testidOf (PresetBrowser.svelte): lowercase, every run of other characters one hyphen."""
    import re
    return re.sub(r"[^a-z0-9]+", "-", name.lower())


_NAMES: dict[str, str] = {}


def _name_of(ref: str) -> str:
    if not _NAMES:
        answer = _ask({"cmd": "preset_list"}, ("preset_list",), timeout=10.0)
        _NAMES.update({p["ref"]: p.get("name", "") for p in answer.get("presets", []) if p.get("bank") == "factory"})
    return _NAMES.get(ref, "")


def _load_through_ui(client, ref: str) -> None:
    """As a player does: the preset browser opened, the preset chosen, LOAD; the header shows its name."""
    item = f"btn-preset-item-factory-{_testid_of(ref)}"
    if client.find_by_testid(item) is None:
        client.click(testid="btn-header-presets")
    for testid in (item, "btn-preset-load", "btn-preset-close"):
        answer = client.click(testid=testid)
        if isinstance(answer, dict) and answer.get("ok") is False:
            raise RuntimeError(f"UI: {testid}: {answer.get('error') or answer}")
    want, shown = _name_of(ref), ""
    end = time.time() + 5.0
    while time.time() < end:
        state = client.control_state(["label-preset-current"]).get("label-preset-current") or {}
        shown = str(state.get("text", "")).rstrip(" \u2022")
        if want and shown == want:
            return
        time.sleep(0.1)
    raise RuntimeError(f"UI: loaded {ref}, the header shows '{shown}', not '{want}'")


def _told_of(ref: str, loads, timeout: float = 2.0) -> dict | None:
    """What the engine tells every client of `ref` when `loads()` has loaded it (`preset_current`), or None."""
    from ..core import ws as wsmod
    s, said, over = wsmod.ws_connect(), [], threading.Event()

    def listen() -> None:
        while not over.is_set():
            text = wsmod.ws_recv(s, timeout=0.1)
            if text and b'"preset_current"' in text:
                said.append(json.loads(text))
    listener = threading.Thread(target=listen, daemon=True)
    listener.start()
    try:
        loads()
        end = time.time() + timeout
        while not (told := [m for m in said if m.get("name") == ref]) and time.time() < end:
            time.sleep(0.01)
    finally:
        over.set()
        listener.join()
        s.close()
    return told[-1] if told else None


def load(ref: str, rig: Rig | None = None) -> None:
    """The preset into the engine: through the preset browser on the UI path, else by WebSocket. One whose recordings
    are not all there is an error, not a sound to judge: it plays on without them, and only the engine says so."""
    adapter = rig.adapter if rig is not None else None

    def by_command() -> None:
        answer = _ask({"cmd": "preset_load", "bank": "factory", "id_str": ref}, ("preset_loaded",))
        if answer.get("action") != "preset_loaded":
            raise RuntimeError(f"preset_load {ref}: {answer.get('error') or json.dumps(answer)}")
    if adapter is not None and adapter._ui_active():
        adapter.flush_ui()
        told = _told_of(ref, lambda: _load_through_ui(adapter.client, ref))
    else:
        told = _told_of(ref, by_command)
    if told is None:
        raise RuntimeError(f"preset_load {ref}: the engine did not say what it took of it")
    if lacks := sorted({m["name"] for m in told.get("missing_samples", [])}):
        raise RuntimeError(f"preset_load {ref}: the bank has no recording {', '.join(lacks)}; without it this is another sound")


def load_still(ref: str, rig: Rig) -> None:
    """The preset with what STILL names at rest on every layer, read back from the engine."""
    load(ref, rig)
    rig.settle(0.3)
    for layer in range(LAYERS):
        for number, value in STILL.values():
            rig.adapter.set_param(layer * LAYER_STRIDE + number, value)
    rig.adapter.flush_ui()
    rig.settle(0.3)
    numbers = {number: value for number, value in STILL.values()}
    for layer in range(LAYERS):
        got = engine_param_values(list(numbers), layer=layer)
        wrong = sorted(n for n, value in numbers.items() if abs(got.get(n, float("nan")) - value) > 1e-6 or n not in got)
        if wrong:
            raise RuntimeError(f"8-InTune: the engine did not still parameters {wrong} of layer {layer}")


def write_still(file, out: Path) -> Path:
    """A copy of the preset with what STILL names at rest on every layer."""
    doc = json.loads(Path(file).read_text())
    for layer in doc["layers"]:
        layer.setdefault("params", {}).update({name: value for name, (_, value) in STILL.items()})
    out.write_text(json.dumps(doc))
    return out


NOISE_ENGINE = 4  # param.zig OSC_ENGINE_NOISE: no pitch to stand beside


def oscillators_of(layers: list[dict]) -> list[tuple[int, int]]:
    """(layer, oscillator) of each oscillator with a pitch that is turned up, layers that are off left out."""
    return [(k, n) for k, layer in enumerate(layers) if layer.get("layer_on", 1.0) > 0.5 for n in (1, 2, 3)
            if layer.get(f"osc{n}_level", 1.0 if n == 1 else 0.0) > 0.0 and layer.get(f"osc{n}_engine", 0.0) != NOISE_ENGINE]


OWN_PLACE = ("_detune",)  # what sets an oscillator beside the key by itself: left as it is when the rest is stilled


def write_alone(file, out: Path, layer: int, oscillator: int) -> Path:
    """A copy of the preset in which this oscillator sounds alone, at its own detune and unison: the others, the subs and
    the other layers are silent, and what moves or doubles all of them alike (a chord, LFOs, drift, effects) is still."""
    doc = json.loads(Path(file).read_text())
    still = {name: value for name, (_, value) in STILL.items() if not name.endswith(OWN_PLACE)}
    for k, one in enumerate(doc["layers"]):
        params = one.setdefault("params", {})
        params.update(still | {f"osc{n}_level": 0.0 for n in (1, 2, 3) if (k, n) != (layer, oscillator)} | {"sub_level": 0.0})
        if k != layer:
            params["layer_on"] = 0.0
    out.write_text(json.dumps(doc))
    return out


def stands_of(alone: dict[tuple[int, int], tuple[np.ndarray, int]]) -> list[dict]:
    """Where each oscillator stands when it is heard alone on C4 (cents beside the key, the middle of its power) and how
    far it lies under the loudest (dB), loudest first. `alone`: (layer, oscillator) -> (mono, rate) of the held note.

    8-InTune judges the whole sound: an oscillator 30 cents off that lies far enough under the others moves the middle
    by less than its limit. Its own number says it. What lies more than 50 dB under the loudest is not heard beside it."""
    powers = {which: float(np.mean(np.asarray(x, dtype=np.float64) ** 2)) for which, (x, _) in alone.items()}
    loudest = max(powers.values(), default=0.0)
    stands = []
    for (layer, oscillator), power in sorted(powers.items(), key=lambda item: -item[1]):
        under = 10 * np.log10(power / loudest) if power > 0 and loudest > 0 else float("-inf")
        if under < FLOOR_DB:
            continue
        x, sr = alone[(layer, oscillator)]
        cents = middle_of_power(x, sr, key_hz(HOME), octaves_down(x, sr, key_hz(HOME)))
        stands.append({"layer": "ABCD"[layer], "oscillator": oscillator, "under_db": round(float(under), 1), "cents": round(cents, 1)})
    return stands


def stands_text(stands: list[dict]) -> str:
    layers = {s["layer"] for s in stands}
    return "each alone on C4: " + ", ".join(
        f"{s['layer'] + ' ' if len(layers) > 1 else ''}oscillator {s['oscillator']} {s['cents']:+.1f} cents"
        + (f" ({s['under_db']:.1f} dB)" if s["under_db"] < 0 else "") for s in stands)


# ── playing ──────────────────────────────────────────────────────────────

def _notes(rig: Rig, keys: list[int], velocity: int, on: float, off: float, started: float) -> None:
    # Through the adapter: straight to the engine in one message (notes_on),
    # or on the UI path through the UI's keys.
    rig.at(started, on)
    rig.adapter.note_on_many(keys, velocity)
    rig.at(started, off)
    rig.adapter.note_off_many(keys)


def _slug(ref: str) -> str:
    return ref.removesuffix(".wsp").replace("/", "_")


def _lufs(left: np.ndarray, right: np.ndarray, sr: int, span: slice) -> float:
    """The highest momentary loudness (BS.1770-4: 400 ms, every 100 ms) within `span`:
    how loud the sound is heard, a plucked note at its strike as a pad at its
    swell (the mean over a held note let a pluck's decay count against it).
    The K-weighting runs over the whole take, so the window starts settled."""
    from scipy.signal import lfilter
    (sb, sa), (hb, ha) = k_filter(sr)
    power = sum(lfilter(hb, ha, lfilter(sb, sa, np.asarray(c, dtype=np.float64))) ** 2 for c in (left, right))
    power = power[span]
    win, hop = int(0.4 * sr), int(0.1 * sr)
    if len(power) < win:
        raise ValueError(f"too short for a momentary loudness: {len(power)} samples")
    sums = np.concatenate([[0.0], np.cumsum(power)])
    means = (sums[win::hop][:len(range(0, len(power) - win + 1, hop))] - sums[0:len(power) - win + 1:hop]) / win
    value = OFFSET_DB + 10.0 * np.log10(max(float(np.max(means)), 1e-300))
    return max(value, SILENT_FLOOR)


def _tp(left: np.ndarray, right: np.ndarray) -> float:
    value = max(true_peak_dbtp(left), true_peak_dbtp(right))
    return value if np.isfinite(value) else SILENT_FLOOR


def _span(sr: int, a: float, b: float) -> slice:
    return slice(int(a * sr), int(b * sr))


def tail_s(ring: float) -> float:
    """How long a take goes on after its key: the ringing (no more than RING_MAX_S of it) and the end that is judged."""
    return min(ring, RING_MAX_S) + TAIL_END_S


def checks_of(ref: str, ring: float | None = None, mono: bool = False) -> list[Check]:
    """The tests of a preset. `ring`: how long it rings on by its values (s), `mono`: whether it plays one
    voice, for takes already there; played live, the engine is asked."""
    slug = _slug(ref)
    # The file name alone: a test's name is also the name of its report file.
    stem = ref.removesuffix(".wsp").rsplit("/", 1)[-1]
    tail: dict[str, float] = {} if ring is None else {"ring": ring}
    voices = {"mono": mono}

    def play_note(rig: Rig) -> None:
        load(ref, rig)
        rig.settle(0.6)
        keys, vel, on, off = NOTE
        tail["ring"] = ring_s(layers_of_engine(LAYERS))
        rig.record(f"pre_{slug}_note", off + tail_s(tail["ring"]), during=lambda started: _notes(rig, keys, vel, on, off, started))

    def judge_note(takes: Takes) -> list[Reading]:
        left, right, sr = takes.stereo(f"pre_{slug}_note")
        held = _span(sr, NOTE[2], NOTE[3] + 0.1)
        mono = (left + right) * 0.5
        dc = 20 * np.log10(abs(float(np.mean(mono[held]))) + 1e-12)
        return [
            at_least("loudness of one held note C3 (momentary maximum)", _lufs(left, right, sr, held), nine=LOUD_NINE, ten=LOUD_TEN,
                     unit="LUFS", where=WHERE_ENGINE, hint="a preset someone plays must be heard"),
            at_most("true peak of the note", _tp(left, right), nine=PEAK_NINE, ten=PEAK_TEN, unit="dBTP",
                    where=WHERE_OUTPUT),
            at_most("offset (mean) of the held note", dc, nine=DC_NINE, ten=DC_TEN, unit="dBFS", where=WHERE_ENGINE),
        ]

    def play_chord(rig: Rig) -> None:
        load(ref, rig)
        rig.settle(0.6)
        keys, vel, on, off, length = CHORD
        rig.record(f"pre_{slug}_chord", length, during=lambda started: _notes(rig, keys, vel, on, off, started))

    def judge_chord(takes: Takes) -> list[Reading]:
        left, right, sr = takes.stereo(f"pre_{slug}_chord")
        held = _span(sr, CHORD[2], CHORD[3] + 0.1)
        return [
            at_least("loudness of a held chord of four (momentary maximum)", _lufs(left, right, sr, held), nine=LOUD_NINE,
                     ten=LOUD_TEN, unit="LUFS", where=WHERE_ENGINE),
            at_most("true peak of the chord", _tp(left, right), nine=PEAK_NINE, ten=PEAK_TEN, unit="dBTP",
                    where=WHERE_OUTPUT, hint="four voices add up: the master volume of the preset"),
        ]

    def play_again(rig: Rig) -> None:
        load(ref, rig)
        rig.settle(0.6)
        keys, vel, first, second, length = AGAIN

        def both(started: float) -> None:
            _notes(rig, keys, vel, first[0], first[1], started)
            _notes(rig, keys, vel, second[0], second[1], started)
        rig.record(f"pre_{slug}_again", length, during=both)

    def judge_again(takes: Takes) -> list[Reading]:
        left, right, sr = takes.stereo(f"pre_{slug}_again")
        _, _, first, second, _ = AGAIN
        a = _span(sr, first[0], first[1] + 0.1)
        b = _span(sr, second[0], second[1] + 0.1)
        one, two = _lufs(left, right, sr, a), _lufs(left, right, sr, b)
        return [
            at_least("loudness of the second strike", two, nine=LOUD_NINE, ten=LOUD_TEN, unit="LUFS",
                     where=WHERE_ENGINE, hint="the engine plays again after its first note"),
            near("second strike against the first", two - one, 0.0, nine=AGAIN_NINE, ten=AGAIN_TEN, unit="dB",
                 where=WHERE_ENGINE, hint="what a voice keeps from its last note"),
        ]

    def play_full(rig: Rig) -> None:
        load(ref, rig)
        rig.settle(0.6)
        keys, vel, on, off, length = FULL
        rig.record(f"pre_{slug}_full", length, during=lambda started: _notes(rig, keys, vel, on, off, started))

    def judge_full(takes: Takes) -> list[Reading]:
        left, right, sr = takes.stereo(f"pre_{slug}_full")
        at_limit = int(np.sum(np.abs(left) >= LIMITER) + np.sum(np.abs(right) >= LIMITER))
        held = _span(sr, FULL[2], FULL[3] + 0.1)
        return [
            # Clean says nothing of a chord that does not sound.
            at_least("loudness of the full chord (momentary maximum)", _lufs(left, right, sr, held), nine=LOUD_NINE,
                     ten=LOUD_TEN, unit="LUFS", where=WHERE_ENGINE),
            at_most("true peak of eight keys at velocity 127", _tp(left, right), nine=PEAK_NINE, ten=FULL_PEAK_TEN,
                    unit="dBTP", where=WHERE_OUTPUT, hint="the master volume of the preset (init: 0.7)"),
            at_most("samples at the output limiter (0.95 or above)", at_limit, nine=0.5, ten=0.0, unit="samples",
                    where=WHERE_OUTPUT, hint="the standalone's limiter holds such a sample; on the plugin's default "
                                             "way (offline) it passes unheld: the preset's level, not the limiter's"),
        ]

    def judge_tail(takes: Takes) -> list[Reading]:
        ring = tail["ring"]
        if ring > RING_MAX_S:
            return [at_most("rings on too long by its values: release, delay and reverb to 60 dB down", min(ring, 9999.0),
                            nine=RING_MAX_S, ten=RING_MAX_S / 2, unit="s", where=WHERE_PRESET,
                            hint="the delay's feedback and time, its freeze, the reverb's decay, the release")]
        left, right, sr = takes.stereo(f"pre_{slug}_note")
        mono = (left + right) * 0.5
        after = len(mono) / sr - NOTE[3] - TAIL_END_S
        if after < ring - 0.01:
            raise ValueError(f"the take ends {after:.1f} s after the key, the preset rings on for {ring:.1f} s")
        held = level_db(mono[_span(sr, NOTE[2] + 0.2, NOTE[3])])
        end = mono[-int(TAIL_END_S * sr):]
        # Nothing sounded: nothing to die away, and no number (1-Note says why).
        rings = level_db(end) - held if held > SILENCE_DB else float("nan")
        return [
            at_most(f"what rings on {after:.1f} s after the key, against the held note",
                    rings, nine=TAIL_NINE, ten=TAIL_TEN, unit="dB", where=WHERE_PRESET,
                    hint="a voice or an effect that does not end (release, feedback, a stuck note)"),
        ]

    def play_keys(rig: Rig) -> None:
        rig.adapter.reset()
        load(ref, rig)
        rig.settle(0.6)
        voices["mono"] = one_voice(layers_of_engine(LAYERS))
        keys, vel, on, off = HELD
        rig.record(f"pre_{slug}_keyheld", off + 0.2, during=lambda started: _notes(rig, keys, vel, on, off, started))
        for key in (HOME, *KEYS):
            # Each on a fresh engine: what rings on from the last key would stand beside this one.
            rig.adapter.reset()
            load_still(ref, rig)
            _, vel, on, off = NOTE
            rig.record(f"pre_{slug}_key{key}", off + 0.2, during=lambda started, key=key: _notes(rig, [key], vel, on, off, started))
        if voices["mono"]:
            return
        rig.adapter.reset()
        load_still(ref, rig)
        _, vel, on, off, _ = CHORD
        rig.record(f"pre_{slug}_keychord", off + 0.2, during=lambda started: _notes(rig, list(KEY_CHORD), vel, on, off, started))

    def judge_keys(takes: Takes) -> list[Reading | NotMeasured]:
        def held(take: str, until: float) -> tuple[np.ndarray, int]:
            left, right, sr = takes.stereo(f"pre_{slug}_{take}")
            return ((left + right) * 0.5)[_span(sr, NOTE[2], until)], sr

        home, sr = held(f"key{HOME}", NOTE[3])
        home_hz = key_hz(HOME)
        down = octaves_down(home, sr, home_hz)
        at_home = on_key(home, sr, home_hz, down)
        keyed = has_key(home, sr, home_hz, down)
        if keyed < PITCHED:
            if stem.split("-")[1:2] in [[category] for category in NO_KEY]:
                raise NotApplicable(f"{keyed:.2f} at C4, where a tone has 1 and noise 0: the sound has no key")
            return [at_least("C4 on its own partials, beyond chance", keyed, nine=PITCHED, ten=1.0, unit="of 1", where=WHERE_ENGINE,
                             hint=f"another pitch than the key's; a sound without one is of the category {' or '.join(NO_KEY)}")]
        whole, sr = held("keyheld", HELD[3])
        readings = [near("the middle of the whole sound around C4", middle_of_power(whole, sr, home_hz, down), 0.0, nine=TUNE_NINE, ten=TUNE_TEN,
                         unit="cents", where=WHERE_PRESET, hint="an oscillator beside the key, or a bend or an LFO that pulls to one side")]
        if stem.startswith("init-"):
            readings.append(near("C4 itself", at_home["cents_off"], 0.0, nine=TUNE_NINE, ten=TUNE_TEN, unit="cents", where=WHERE_ENGINE))
        for key in KEYS:
            sound, sr = held(f"key{key}", NOTE[3])
            got = on_key(sound, sr, key_hz(key), down)
            readings += [
                at_most(f"beside the partials of {KEY_NAMES[key]}, more than at C4", 100 * (at_home["share"] - got["share"]),
                        nine=BESIDE_NINE, ten=BESIDE_TEN, unit="%", where=WHERE_ENGINE, hint="another pitch sounds in it (a source transposed twice)"),
                near(f"{KEY_NAMES[key]} against C4", got["cents_off"] - at_home["cents_off"], 0.0, nine=TUNE_NINE, ten=TUNE_TEN,
                     unit="cents", where=WHERE_ENGINE),
            ]
        if voices["mono"]:
            return readings
        chord, sr = held("keychord", CHORD[3])
        keys_hz, alone = [key_hz(k) for k in KEY_CHORD], [held(f"key{k}", NOTE[3])[0] for k in KEY_CHORD]
        stands = on_keys(chord, sr, keys_hz, home, home_hz, alone)
        nothing = not any(got["asked"] for got in stands)  # silent, or every key beside its pitch by itself: no pass
        for key, got in zip(KEY_CHORD, stands, strict=True):
            if got["asked"] or nothing:
                cents = float("nan") if nothing else got["cents"]
                readings.append(near(f"{KEY_NAMES[key]} in the chord against C4 (by {got['asked']} partials)", cents, 0.0,
                                     nine=TUNE_NINE, ten=TUNE_TEN, unit="cents", where=WHERE_ENGINE,
                                     hint="the key is missing in the chord, or beside its pitch"))
            else:
                readings.append(NotMeasured(f"{KEY_NAMES[key]} in the chord", "each of its partials lies beside one of another key"))
        readings.append(at_most("in the chord and in none of its keys alone",
                                100 * beside_keys(chord, sr, alone), nine=CHORD_BESIDE_NINE, ten=CHORD_BESIDE_TEN,
                                unit="%", where=WHERE_ENGINE, hint="a key that was not played, or one an octave down"))
        return readings

    return [
        Check(f"{stem}:1-Note", "hard", play_note, judge_note, (f"pre_{slug}_note",),
              about="one note C3: loud enough, clean, no offset"),
        Check(f"{stem}:2-Chord", "hard", play_chord, judge_chord, (f"pre_{slug}_chord",),
              about="a chord of four: loud enough, clean"),
        Check(f"{stem}:3-Again", "hard", play_again, judge_again, (f"pre_{slug}_again",),
              about="the second strike sounds like the first"),
        Check(f"{stem}:4-FullChord", "hard", play_full, judge_full, (f"pre_{slug}_full",),
              about="eight keys at 127: below -1 dBTP, never at the limiter"),
        # Judged on the take of 1-Note: played with it, so it is played again.
        Check(f"{stem}:5-DiesAway", "hard", play_note, judge_tail, (f"pre_{slug}_note",),
              about="after the key the sound ends"),
        Check(f"{stem}:8-InTune", "hard", play_keys, judge_keys, tuple(f"pre_{slug}_key{k}" for k in ("held", HOME, *KEYS, "chord")),
              about="seven keys and a chord stand where their keys are"),
    ]


def bank_on_disk() -> list[str]:
    """The refs of the bank's files: `$WORLDSYNTH_FACTORY_PRESETS`, where the engine looks first, else this tree's.

    For the names of the tests alone: a run asks the engine which presets it has (`factory_refs`).
    """
    folders = [Path(d) for d in os.environ.get("WORLDSYNTH_FACTORY_PRESETS", "").split(":") if d]
    folders = [d for d in folders if d.is_dir()] or [Path(__file__).resolve().parents[2] / "presets" / "factory"]
    return sorted({f.relative_to(d).as_posix() for d in folders for f in d.rglob("*.wsp")})


# The tests by name, known without an engine (suites/test_names.py refuses a run whose names are not all here).
CHECKS = [c for ref in bank_on_disk() for c in checks_of(ref)]


def get_result_recording_map() -> dict[str, list[str]]:
    try:
        return recording_map([c for ref in factory_refs() for c in checks_of(ref)])
    except (OSError, TimeoutError, RuntimeError):
        return {}


def run_presets_suite(adapter: TransportAdapter, calibration: dict, test_filter: set[str] | None = None) -> list[dict]:
    """Every preset of the engine's factory bank, each test (all, or those named in `test_filter`)."""
    refs = factory_refs()
    if not refs:
        raise RuntimeError("no factory presets in the engine (WORLDSYNTH_FACTORY_PRESETS, WS_PRESETS)")
    print(f"  {len(refs)} factory presets: {', '.join(refs)}", flush=True)
    checks = [c for ref in refs for c in checks_of(ref)]
    names = [c.name for c in checks]
    twice = sorted({n for n in names if names.count(n) > 1})
    if twice:
        raise RuntimeError(f"two presets of the same file name: {', '.join(twice)}")
    return run_checks(adapter, calibration, checks, test_filter=test_filter)


# ── offline: the same judgement on the takes of the offline renderer ─────
#
# The CI has no engine to play live; `worldsynth-presets render` plays a
# preset into a WAV with the same notes at the same times (src/presets/
# render.zig: note, chord, again, full), and every test above is judged on
# those files. A fresh engine for each take, at 44.1 kHz.

OFFLINE_PHRASES = {"note": "note", "chord": "chord", "again": "again", "full": "full"}
PLUGIN_TEST = "6-Plugin"
WHERE_PLUGIN = "src/io/clap_process.zig, src/io/clap_presets.zig (the plugin's way to the engine)"
# Two ways to the output: the standalone plays through
# Engine.process, which always ends in the output stage (a limiter with a
# 32-sample line); the plugin plays process_multi, where the stage is the
# parameter output_stage, off by default, as a host
# plays it unless its user turns it on. The offline renderer plays either
# (`--output-stage on|off`). Tests 1 to 5 are judged offline on the plugin's
# default way, without the limiter: the full chord has to stay below
# -1 dBTP by the preset's level, not by the limiter. 6-Plugin compares the plugin with the renderer in both
# states: its default against `off`, the stage turned on (a param event in
# the first block, as a host sets it) against `on`.
OUTPUT_STAGE_PARAM = 271  # ParamID output_stage
STATES = (("off", "output stage off, the plugin's default", {}),
          ("on", "output stage on", {OUTPUT_STAGE_PARAM: 1.0}))
# The plugin plays the engine's own code: the same samples. f32 resolves
# 2^-24 (-144 dBFS) at full scale; a difference above -140 dBFS is more than
# rounding, and a 10 is bit for bit.
PLUGIN_DIFF_NINE = -140.0
PLUGIN_DIFF_TEN = SILENT_FLOOR + 1.0


class BuildMismatch(RuntimeError):
    """The tool and the plugin are not one build: their renders cannot be compared sample for sample."""


def _same(a: np.ndarray, b: np.ndarray, sr: int, state: str) -> list[Reading]:
    n = min(len(a), len(b))
    readings = [near(f"length of the plugin's take against the engine's ({state})", len(b) - len(a), 0.0,
                     nine=0.5, ten=0.0, unit="frames", where=WHERE_PLUGIN)]
    diff = float(np.max(np.abs(a[:n] - b[:n]))) if n else 1.0
    if not np.isfinite(diff):
        diff = 1.0
    diff_db = max(SILENT_FLOOR, 20 * np.log10(diff)) if diff > 0 else SILENT_FLOOR
    where = 0 if diff == 0 or not n else int(np.argmax(np.max(np.abs(a[:n] - b[:n]), axis=1)))
    readings.append(at_most(f"largest difference between plugin and engine ({state})", diff_db,
                            nine=PLUGIN_DIFF_NINE, ten=PLUGIN_DIFF_TEN, unit="dBFS", where=WHERE_PLUGIN,
                            hint=f"first at {where / sr:.4f} s" if diff > 0 else ""))
    return readings


def plugin_readings(pairs: dict[str, tuple[np.ndarray, np.ndarray]], sr: int, loaded: bool) -> list[Reading]:
    """Engine render against plugin render (frames x 2 each) of one note in each state of the output
    stage (`pairs`: state -> (engine, plugin)): equal in every state, and audible in both takes of each."""
    readings = [at_least("the plugin said the preset loaded (clap.preset-load)", 1.0 if loaded else 0.0,
                         nine=0.5, ten=1.0, unit="", where=WHERE_PLUGIN)]
    _, _, on, off = NOTE
    for state, (engine, plugin) in pairs.items():
        readings += _same(engine, plugin, sr, state)
        # Equal and silent proves nothing: both takes must sound (a held note's loudness).
        for label, take in (("engine", engine), ("plugin", plugin)):
            readings.append(at_least(f"loudness of the {label}'s note (momentary maximum, {state})",
                                     _lufs(take[:, 0], take[:, 1], sr, _span(sr, on, off)),
                                     nine=LOUD_NINE, ten=LOUD_TEN, unit="LUFS", where=WHERE_PLUGIN))
    return readings


def tool_build(tool: str) -> dict:
    """`worldsynth-presets info`: how the tool was built."""
    import json
    import subprocess
    out = subprocess.run([tool, "info"], check=True, capture_output=True, text=True).stdout
    return json.loads(out.strip().splitlines()[-1])


def same_build(tool: str, clap: str) -> dict:
    """The tool's and the plugin's build (mode, CPU, commit), raising BuildMismatch unless they are one:
    a ReleaseSafe tool against the ReleaseFast plugin differed by -116.8 dBFS on init-spectral."""
    from ..core.clap_host import Library
    mine = tool_build(tool)
    with Library(str(clap)) as lib:
        theirs = lib.build_info()
    if theirs is None:
        raise BuildMismatch(f"{clap} says nothing of its build (no worldsynth_build_info)")
    differ = {k: (mine.get(k), theirs.get(k)) for k in ("build", "cpu", "commit") if mine.get(k) != theirs.get(k)}
    if differ:
        raise BuildMismatch("tool and plugin are not one build: " +
                            ", ".join(f"{k} {a} (tool) against {b} (plugin)" for k, (a, b) in differ.items()) +
                            "; build both in one step (zig build presets-tool shipped -Doptimize=... )")
    return mine


def judge_plugin(clap: str, file, engine_takes: dict, load=None) -> dict:
    """6-Plugin of one preset: `load` (default the preset itself) through the plugin in each state of
    the output stage, against the engine's renders of the preset's note in that state (`engine_takes`:
    "off"/"on" -> WAV). A fresh plugin for each state. `load` other than the preset is the
    counter-proof: it must fail."""
    import soundfile as sf
    from ..core.clap_host import ClapError, Library
    from ..core.reading import judge
    name = f"{Path(file).stem}:{PLUGIN_TEST}"
    keys, velocity, on, off = NOTE
    pairs, loaded_all, sr = {}, True, 44100
    try:
        with Library(str(clap)) as lib:
            for state, _, params in STATES:
                engine, sr = sf.read(str(engine_takes[state]), always_2d=True, dtype="float64")
                with lib.plugin() as plugin:
                    plugin.activate(sr)
                    loaded = plugin.load_preset(str(Path(load or file).resolve()))
                    loaded_all &= loaded and any(kind == "loaded" for kind, _ in plugin.loaded) and \
                        not any(kind == "error" for kind, _ in plugin.loaded)
                    take = plugin.render([(k, on, off) for k in keys], len(engine) / sr, velocity / 127.0,
                                         params=params)
                pairs[state] = (engine, take)
    except ClapError as error:
        return {"name": name, "gate": "plugin", "objective_score": 0.0, "passed": False,
                "detail": f"ClapError: {error}"}
    return judge(name, "plugin", plugin_readings(pairs, sr, loaded_all))


# 7-OwnOutput: granular and spectral can take the
# layer's own output as their source (ParamID 209, grain_source: 1 is the own output). Through the
# plugin, without the output stage, spectral fed its own result back and
# rose by +86 dB in 4 s to +133 dBTP (init-spectral, before the granular and spectral sources were reworked).
# The test plays the full chord
# through the plugin twice, the source set as a host sets it on every layer: the own
# output (1) against the file or the built-in material (0). Its peak per
# 0.5 s, against the other take's, must not grow while the keys are held
# (a slow attack rises in both and is no finding), and it stays below
# -1 dBTP. A preset without granular or spectral plays the same twice.
OWN_TEST = "7-OwnOutput"
SOURCE_PARAM = 209
# The host numbers a layer's parameter layer * 1000 + its number
# (param.numbered): the source is set on all four layers.
LAYER_STRIDE, LAYERS = 1000, 4
OWN, MATERIAL = 1.0, 0.0
OWN_WINDOW = 0.5  # s
OWN_GROWTH_NINE, OWN_GROWTH_TEN = 1.0, 0.5  # dB the own take may gain on the other while held
WHERE_OWN = "src/engine/grain_source.zig (the own output as the source of granular and spectral)"


def _window_peaks(take: np.ndarray, sr: int, a: float, b: float) -> list[float]:
    peaks = np.max(np.abs(take), axis=1)
    out, t = [], a
    while t + OWN_WINDOW <= b + 1e-9:
        out.append(float(peaks[int(t * sr):int((t + OWN_WINDOW) * sr)].max()))
        t += OWN_WINDOW
    return out


def _growth(material: np.ndarray, own: np.ndarray, sr: int, on: float, off: float) -> tuple[float, str]:
    """How far the own take's peak per OWN_WINDOW gains on the material's while held (dB, from the
    first window after the attack), and where, with both rows of peaks."""
    floor = 10 ** (SILENT_FLOOR / 20)
    mine = _window_peaks(own, sr, on + OWN_WINDOW, off)
    theirs = _window_peaks(material, sr, on + OWN_WINDOW, off)
    gap = [20 * np.log10(max(a, floor) / max(b, floor)) for a, b in zip(mine, theirs)]
    if not gap:
        return 0.0, ""
    rise = [g - gap[0] for g in gap]
    at = int(np.argmax(rise))
    return float(max(rise)), (f"most at {on + OWN_WINDOW * (at + 1):.1f} s; peaks per {OWN_WINDOW} s own "
                              + " ".join(f"{x:.3g}" for x in mine) + " against " + " ".join(f"{x:.3g}" for x in theirs))


def own_output_readings(takes: dict, sr: int, loaded: bool) -> list[Reading]:
    """`takes`: (what, source) -> frames x 2, through the plugin without the output stage, for what in
    "full" (the full chord), "note" (one held note) and "layers" (the full chord on four layers
    alike, each at its own level: the sum may exceed full scale, only its growth is read)."""
    readings = [at_least("the plugin said the preset loaded (clap.preset-load)", 1.0 if loaded else 0.0,
                         nine=0.5, ten=1.0, unit="", where=WHERE_PLUGIN)]
    spans = {"full": (FULL[2], FULL[3], "the full chord"), "note": (NOTE[2], NOTE[3], "one held note"),
             "layers": (FULL[2], FULL[3], "the full chord on four layers")}
    for what, (on, off, label) in spans.items():
        if (what, OWN) not in takes:
            continue
        own, material = takes[(what, OWN)], takes[(what, MATERIAL)]
        growth, hint = _growth(material, own, sr, on, off)
        readings.append(at_most(f"growth of the own output's peak against the material's, {label}, keys held",
                                growth, nine=OWN_GROWTH_NINE, ten=OWN_GROWTH_TEN, unit="dB", where=WHERE_OWN,
                                hint=hint))
        if what != "layers":
            readings.append(at_most(f"true peak of {label} with the own output as source, without the output stage",
                                    _tp(own[:, 0], own[:, 1]), nine=PEAK_NINE,
                                    ten=FULL_PEAK_TEN if what == "full" else PEAK_TEN, unit="dBTP", where=WHERE_OWN))
    return readings


def four_layers(file, out) -> None:
    """The preset with its layer A on all four layers, each on and at its own level, as a file `out`."""
    import copy
    import json
    doc = json.loads(Path(file).read_text())
    first = doc["layers"][0]
    doc["layers"] = [first] + [copy.deepcopy(first) for _ in range(LAYERS - 1)]
    for layer in doc["layers"]:
        layer.setdefault("params", {})["layer_on"] = 1
    Path(out).write_text(json.dumps(doc, indent=1))


def judge_own_output(clap: str, file, folder) -> dict:
    """7-OwnOutput of one preset through the plugin `clap` (its default: output stage off): the full
    chord and one note as the preset is, and the full chord on four layers (written into `folder`),
    each with the source on every layer set to the own output and to the material."""
    from ..core.clap_host import ClapError, Library
    from ..core.reading import judge
    name = f"{Path(file).stem}:{OWN_TEST}"
    layered = Path(folder) / f"own_{Path(file).stem}_layers.wsp"
    four_layers(file, layered)
    plays = {"full": (Path(file), FULL), "note": (Path(file), NOTE + (FULL[4],)), "layers": (layered, FULL)}
    sr, takes, loaded_all = 44100, {}, True
    try:
        with Library(str(clap)) as lib:
            for what, (path, (keys, velocity, on, off, length)) in plays.items():
                for source in (MATERIAL, OWN):
                    with lib.plugin() as plugin:
                        plugin.activate(sr)
                        loaded = plugin.load_preset(str(path.resolve()))
                        loaded_all &= loaded and any(kind == "loaded" for kind, _ in plugin.loaded) and \
                            not any(kind == "error" for kind, _ in plugin.loaded)
                        takes[(what, source)] = plugin.render(
                            [(k, on, off) for k in keys], length, velocity / 127.0,
                            params={SOURCE_PARAM + LAYER_STRIDE * layer: source for layer in range(LAYERS)})
    except ClapError as error:
        return {"name": name, "gate": "plugin", "objective_score": 0.0, "passed": False,
                "detail": f"ClapError: {error}"}
    return judge(name, "plugin", own_output_readings(takes, sr, loaded_all))


class RenderedTakes(Takes):
    """Takes read from the WAV files of a folder, at their own rate."""

    def __init__(self, folder):
        super().__init__(INTERNAL_PATH)
        self.folder = folder

    def stereo(self, name: str):
        import soundfile as sf
        from ..core.checks import MissingTake
        file = self.folder / f"{name}.wav"
        if not file.exists():
            raise MissingTake(f"no render '{file}'")
        data, sr = sf.read(str(file), always_2d=True, dtype="float64")
        left, right = data[:, 0], data[:, min(1, data.shape[1] - 1)]
        self._health(name, (left + right) * 0.5, sr)
        return left, right, sr


TIMES_WITHIN = 0.10  # a rendered reverb or delay falls 60 dB in its time, give or take this share


def _falls_60_db_in(left: np.ndarray, right: np.ndarray, sr: int, start: float, block: float) -> dict:
    """The T60 of what is left from `start` (s) on, by a straight line through its backward integral (room.decay_time)."""
    from ..analyzers.objective.room import decay_time
    return decay_time(left * left + right * right, sr, int(start * sr), block_s=block)


def check_the_times(tool: str, folder) -> dict[str, tuple[float, float]]:
    """core/ringing.py against the engine: noise through a reverb and through a delay, rendered, falls
    60 dB in the time worked out from the values (within TIMES_WITHIN), else RuntimeError. Returns each
    (worked out, measured) in s. Without it a formula that no longer is the engine's would go unseen."""
    import subprocess
    from ..core import ringing
    noise = {"osc1_engine": 4, "filter_bypass": 1, "env_attack": 0.001, "env_release": 0.001, "env_sustain": 1}
    cases = {
        "reverb": ({"fx_reverb_mix": 1, "fx_reverb_decay": 0.3, "fx_reverb_damp": 0}, 0.01),
        "delay": ({"fx_delay_mix": 1, "fx_delay_time_l": 100, "fx_delay_feedback": 0.6, "fx_delay_filter_lp": 20000}, 0.1),
    }
    got = {}
    for name, (values, block) in cases.items():
        preset, take = Path(folder) / f"times_{name}.wsp", Path(folder) / f"times_{name}.wav"
        sets = [part for key, value in {**noise, **values}.items() for part in ("--set", f"{key}={value}")]
        subprocess.run([tool, "new", "--name", f"Times {name}", "--out", str(preset), *sets], check=True, capture_output=True)
        layer = {**{n: default for n, (_, default) in ringing.PARAMS.items()}, **layers_of_file(preset)[0]}
        # The line's own length is the delay's first repeat, not its fall.
        said = ringing.reverb_t60_s(layer) if name == "reverb" else ringing.delay_t60_s(layer) - layer["fx_delay_time_l"] / 1000.0
        subprocess.run([tool, "render", str(preset), "--phrase", "note", "--output-stage", "off", "--tail", f"{said + 1.0:.3f}",
                        "--out", str(take)], check=True, capture_output=True)
        import soundfile as sf
        data, sr = sf.read(str(take), always_2d=True, dtype="float64")
        fall = _falls_60_db_in(data[:, 0], data[:, 1], sr, NOTE[3] + 0.02, block)
        if fall["reason"] or not abs(fall["t60_s"] / said - 1.0) <= TIMES_WITHIN:
            raise RuntimeError(f"the {name} falls 60 dB in {fall['t60_s']:.2f} s, worked out from its values {said:.2f} s "
                               f"(core/ringing.py against src/engine/engine.zig, src/dsp/effects): {fall['reason'] or 'not the same'}")
        got[name] = (said, fall["t60_s"])
    return got


def judge_offline(tool: str, files: list, root, folder, clap: str | None = None) -> list[dict]:
    """Render every preset of `files` (paths under `root`) into `folder` and judge each test on the
    plugin's default way (output stage off); with `clap` (the built worldsynth.clap, of the tool's
    build, else BuildMismatch) also 6-Plugin in both states."""
    import subprocess
    from ..core.reading import judge, not_applicable
    folder = Path(folder)
    folder.mkdir(parents=True, exist_ok=True)
    if clap:
        same_build(tool, clap)
    for name, (said, fell) in check_the_times(tool, folder).items():
        print(f"{name}: 60 dB in {said:.2f} s by its values, {fell:.2f} s rendered")
    results = []
    for file in files:
        ref = Path(file).resolve().relative_to(Path(root).resolve()).as_posix()
        slug = _slug(ref)
        layers = layers_of_file(file)
        ring = ring_s(layers)
        still = write_still(file, folder / f"pre_{slug}_still.wsp")
        for take, phrase in OFFLINE_PHRASES.items():
            out = folder / f"pre_{slug}_{take}.wav"
            tail = ["--tail", f"{tail_s(ring):.3f}"] if take == "note" else []
            subprocess.run([tool, "render", str(file), "--phrase", phrase, "--output-stage", "off", *tail,
                            "--out", str(out)], check=True, capture_output=True)
        for take, phrase, key, of in [("keyheld", "sustain", HOME, file), *((f"key{k}", "note", k, still) for k in (HOME, *KEYS)),
                                      ("keychord", "chord", KEY_CHORD[0], still)]:
            subprocess.run([tool, "render", str(of), "--phrase", phrase, "--key", str(key), "--output-stage", "off",
                            "--out", str(folder / f"pre_{slug}_{take}.wav")], check=True, capture_output=True)
        alone = {}
        for layer, oscillator in oscillators_of(layers):
            name = f"pre_{slug}_alone{layer}{oscillator}"
            subprocess.run([tool, "render", str(write_alone(file, folder / f"{name}.wsp", layer, oscillator)), "--phrase", "sustain",
                            "--key", str(HOME), "--output-stage", "off", "--out", str(folder / f"{name}.wav")], check=True, capture_output=True)
            left, right, sr = RenderedTakes(folder).stereo(name)
            alone[(layer, oscillator)] = (((left + right) * 0.5)[_span(sr, HELD[2], HELD[3])], sr)
        stands = stands_of(alone)
        for check in checks_of(ref, ring, one_voice(layers)):
            takes = RenderedTakes(folder)
            try:
                result = judge(check.name, check.gate, check.judge(takes), health_issues=takes.health_issues)
            except NotApplicable as why:
                result = not_applicable(check.name, check.gate, str(why))
            except Exception as error:  # a take that is not there or not a sound: the test fails, said why
                result = {"name": check.name, "gate": check.gate, "objective_score": 0.0, "passed": False,
                          "detail": f"{type(error).__name__}: {error}"}
            if check.name.endswith(":8-InTune") and stands:
                result["oscillators"] = stands
                result["detail"] += f" | {stands_text(stands)}"
            result["preset"] = ref
            results.append(result)
        if clap:
            staged = folder / f"pre_{slug}_note_stage.wav"
            subprocess.run([tool, "render", str(file), "--phrase", "note", "--output-stage", "on",
                            "--out", str(staged)], check=True, capture_output=True)
            result = judge_plugin(clap, file, {"off": folder / f"pre_{slug}_note.wav", "on": staged})
            result["preset"] = ref
            results.append(result)
            result = judge_own_output(clap, file, folder)
            result["preset"] = ref
            results.append(result)
    return results


def main(argv: list[str] | None = None) -> int:
    import argparse
    ap = argparse.ArgumentParser(
        description="The preset suite on the offline renderer: every test of every preset at least 9.")
    ap.add_argument("--tool", required=True, help="worldsynth-presets")
    ap.add_argument("--root", required=True, help="the bank's root (presets/factory): names its presets")
    ap.add_argument("--out", required=True, help="a folder for the renders")
    ap.add_argument("--json", help="write the results here")
    ap.add_argument("--clap", help="the built worldsynth.clap: adds 6-Plugin, each preset through the plugin")
    ap.add_argument("paths", nargs="+", help="presets (.wsp) or folders of them")
    args = ap.parse_args(argv)
    files = []
    for p in map(Path, args.paths):
        files += sorted(p.rglob("*.wsp")) if p.is_dir() else [p]
    try:
        results = judge_offline(args.tool, files, args.root, args.out, args.clap)
    except BuildMismatch as error:
        import sys
        print(f"presets: {error}", file=sys.stderr)
        return 2
    # `passed` is judged on the score before rounding: 8.98 shows as 9.0 and fails.
    no_question = [r for r in results if "not_run" in r]
    below = [r for r in results if not r["passed"] and "not_run" not in r]
    for r in results:
        print(f"{'PASS' if r['passed'] else 'n/a ' if 'not_run' in r else 'FAIL'}  {r['objective_score']:4.1f}  {r['name']}  {r['detail']}")
    print(f"{len(files)} presets, {len(results)} tests, {len(results) - len(below) - len(no_question)} at 9 or more, {len(below)} below 9, "
          f"{len(no_question)} not applicable")
    if args.json:
        import json as _json
        Path(args.json).write_text(_json.dumps(results, indent=1, default=float))
    return 1 if below else 0


if __name__ == "__main__":
    raise SystemExit(main())
