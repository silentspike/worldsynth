"""WorldSynth QA System v3 — Golden Patch Engine.

Loads patches from golden_patch_pack.yaml, applies synth parameters,
plays MIDI patterns, manages render variants and warmup.
"""
from __future__ import annotations

import time
from pathlib import Path
from typing import Any

import yaml


def load_pack(pack_path: str | Path | None = None) -> dict:
    """Load the golden patch pack YAML."""
    if pack_path is None:
        pack_path = Path(__file__).parent.parent / "data" / "golden_patch_pack.yaml"
    with open(pack_path) as f:
        pack = yaml.safe_load(f)
    unplayed = unplayed_fields(pack)
    if unplayed:
        raise ValueError(f"{pack_path}: nothing plays {', '.join(unplayed)}")
    return pack


def load_manifest(manifest_path: str | Path | None = None) -> dict:
    """Load the execution manifest YAML."""
    if manifest_path is None:
        manifest_path = Path(__file__).parent.parent / "data" / "golden_patch_manifest.yaml"
    with open(manifest_path) as f:
        return yaml.safe_load(f)


# The noise wave of the subtractive oscillator (engine values 0-5 are its waves).
NOISE_WAVE = 4


def hard_reset(adapter: Any, manifest: dict | None = None) -> None:
    """Reset engine to known-good state from manifest engine_defaults.

    Args:
        adapter: TransportAdapter with send_param(param_id, value)
        manifest: Manifest dict (loaded if None)
    """
    if manifest is None:
        manifest = load_manifest()

    defaults = manifest.get("engine_defaults", {})

    # The engine's own reset first: the defaults below are some 27
    # parameters, and the unison, chorus and filter envelope of one patch
    # stayed in the next.
    adapter.reset()

    # Map default names to param IDs (from fixtures.yaml)
    PARAM_MAP = {
        "master_volume": 5,
        "osc1_engine": 10, "osc1_level": 13, "osc1_detune": 11, "osc1_octave": 12,
        "osc2_level": 18, "osc3_level": 23, "osc3_engine": 20,
        "sub_level": 27, "sub_shape": 26, "sub_octave": 194,
        "filter_type": 30, "filter_cutoff": 31, "filter_resonance": 32,
        "filter_drive": 33, "filter_morph": 39, "filter_keytrack": 48,
        "filter2_cutoff": 45, "filter2_resonance": 46,
        "env_attack": 40, "env_decay": 41, "env_sustain": 42, "env_release": 43,
        "lfo_rate": 51, "lfo_depth": 52,
        "fx_reverb_mix": 61, "fx_delay_mix": 65, "fx_distortion_mix": 72,
    }

    for name, value in defaults.items():
        param_id = PARAM_MAP.get(name)
        if param_id is not None:
            adapter.set_param(param_id, value)

    time.sleep(0.05)  # let params settle


# Every field a patch and a note may have. One that is not here is an error
# and not left out in silence: `voices` and `glide_to_next` stood in the pack
# and nothing played them. A mono patch played its notes one over the other,
# and the acid line had no slide.
SYNTH_FIELDS = {
    "voices": None,
    "oscillators": {"id", "engine", "level", "detune", "octave", "unison"},
    "sub": {"level", "shape", "octave"},
    "noise": {"level"},
    "amp_env": {"attack", "decay", "sustain", "release"},
    "filter": {"type", "cutoff", "resonance", "drive", "morph"},
    "filter_env": {"amount", "attack", "decay", "sustain", "release"},
    "fx": {"chorus"},
    "output": {"trim_db"},
}
UNISON_FIELDS = {"count", "detune", "spread", "blend"}
CHORUS_FIELDS = {"mix", "rate", "depth"}
NOTE_FIELDS = {"bar", "beat", "note", "velocity", "length_beats", "glide_to_next"}
# What says something about a patch or a pattern and is not played.
PATCH_FIELDS = {"id", "name", "category", "target_profile", "target_filters", "midi_pattern_id", "test_focus",
                "warmup_ms", "synth", "assertions"}
PATTERN_FIELDS = {"id", "bars", "notes"}
PACK_FIELDS = {"version", "macros", "midi_patterns", "render_variants", "patches", "usage_order"}
MACRO_FIELDS = {"id", "name", "description", "targets", "per_filter_targets"}
VARIANT_FIELDS = {"id", "description", "macro_states"}


def unplayed_fields(pack: dict) -> list[str]:
    """The fields of the pack nobody here plays or reads, each with its place."""
    found = []

    def look(where: str, given: dict, known) -> None:
        found.extend(f"{where}.{name}" for name in given if name not in known)

    look("pack", pack, PACK_FIELDS)
    macros = pack.get("macros", {})
    for name, macro in macros.items():
        look(f"macros.{name}", macro, MACRO_FIELDS)
        per_filter = macro.get("per_filter_targets", {})
        look(f"macros.{name}.per_filter_targets", per_filter, FILTER_TYPES)
        for of, targets in [("targets", macro.get("targets", [])), *per_filter.items()]:
            for i, target in enumerate(targets):
                look(f"macros.{name}.{of}[{i}]", target, {"param_id", "amount", "value"})
                # A target names its parameter and either adds an amount to it or sets a value.
                if "param_id" not in target or ("amount" in target) == ("value" in target):
                    found.append(f"macros.{name}.{of}[{i}] {target}")
    for name, variant in pack.get("render_variants", {}).items():
        look(f"render_variants.{name}", variant, VARIANT_FIELDS)
        look(f"render_variants.{name}.macro_states", variant.get("macro_states", {}), macros)
    for name, pattern in pack.get("midi_patterns", {}).items():
        look(name, pattern, PATTERN_FIELDS)
        for i, note in enumerate(pattern.get("notes", [])):
            look(f"{name}.notes[{i}]", note, NOTE_FIELDS)
    for patch in pack.get("patches", []):
        look(patch["id"], patch, PATCH_FIELDS)
        synth = patch.get("synth", {})
        look(f"{patch['id']}.synth", synth, SYNTH_FIELDS)
        for part, known in SYNTH_FIELDS.items():
            if known is None or part not in synth:
                continue
            for one in synth[part] if part == "oscillators" else [synth[part]]:
                look(f"{patch['id']}.synth.{part}", one, known)
                look(f"{patch['id']}.synth.{part}.unison", one.get("unison") or {}, UNISON_FIELDS)
                look(f"{patch['id']}.synth.{part}.chorus", one.get("chorus") or {}, CHORUS_FIELDS)
        if synth.get("filter", {}).get("type", "SVF") not in FILTER_TYPES:
            found.append(f"{patch['id']}.synth.filter.type {synth['filter']['type']}")
    return found


# The voice of a patch (param.zig): voice_mode 287 (0 poly, 1 mono, 2 legato),
# glide_time 289, glide_legato 290, voice_limit 391.
VOICE_MODE, GLIDE_TIME, GLIDE_LEGATO, VOICE_LIMIT = 287, 289, 290, 391
LEGATO = 2
# How long a slide takes: that of the step sequencer (seq_slide_time).
SLIDE_S = 0.05
# A note that slides is held this far into the next one: tied, not struck anew.
SLIDE_TIE_S = 0.02


def timed_notes(pattern: dict, beat_s: float) -> list[dict]:
    """The pattern's notes in seconds, in their order: `start`, `end` (of its
    own sound: a note that slides sounds until the next begins), `off` (when
    its key comes up), `note`, `velocity`, and `slid`, whether the note before
    slides into it."""
    notes = sorted((n for n in pattern.get("notes", []) if "note" in n), key=lambda n: (n["bar"], n["beat"]))
    out: list[dict] = []
    for n in notes:
        start = ((n["bar"] - 1) * 4 + (n["beat"] - 1)) * beat_s
        end = start + n["length_beats"] * beat_s
        out.append({"start": start, "end": end, "off": end, "note": int(n["note"]), "velocity": n.get("velocity", 100), "slid": False})
    for n, here in zip(notes, out):
        if not n.get("glide_to_next"):
            continue
        after = [x for x in out if x["start"] > here["start"]]
        if not after:
            raise ValueError(f"{pattern.get('id')}: note {here['note']} at {here['start']:g} s slides into nothing")
        after[0]["slid"] = True
        here["end"], here["off"] = after[0]["start"], after[0]["start"] + SLIDE_TIE_S
    return out


# param.zig: osc1_uni_count = 155, six parameters an oscillator; fx_chorus_mix = 68, rate, depth.
UNISON_BASE, UNISON_STRIDE = 155, 6
FX_CHORUS_MIX = 68
FENV_AMOUNT = 273
FILTER_TYPES = {
    "SVF": 0, "Ladder": 1, "Comb": 2, "Formant": 3,
    "Phaser": 4, "Diode": 5, "K35": 6, "SallenKey": 7,
}


def apply_patch(adapter: Any, patch: dict, fixture: dict | None = None) -> None:
    """Apply a golden patch to the engine.

    Args:
        adapter: TransportAdapter
        patch: Patch definition from golden_patch_pack.yaml
        fixture: Fixture data for param mapping
    """
    synth = patch.get("synth", {})

    # Oscillators
    for osc in synth.get("oscillators", []):
        osc_id = osc.get("id", 1)
        base = {1: 10, 2: 15, 3: 20}.get(osc_id, 10)  # engine param offset
        level_id = {1: 13, 2: 18, 3: 23}.get(osc_id, 13)
        detune_id = {1: 11, 2: 16, 3: 21}.get(osc_id, 11)
        octave_id = {1: 12, 2: 17, 3: 22}.get(osc_id, 12)

        if "engine" in osc:
            adapter.set_param(base, osc["engine"])
        if "level" in osc:
            adapter.set_param(level_id, osc["level"])
        if "detune" in osc:
            adapter.set_param(detune_id, osc["detune"])
        if "octave" in osc:
            adapter.set_param(octave_id, osc["octave"])

    # Unison of each oscillator (param.zig osc1_uni_count..osc3_uni_blend, six
    # in a row from 155): voices, detune in cents, stereo spread, blend.
    for osc in synth.get("oscillators", []):
        uni = osc.get("unison")
        if not uni:
            continue
        base = UNISON_BASE + (osc.get("id", 1) - 1) * UNISON_STRIDE
        for offset, key in ((0, "count"), (1, "detune"), (2, "spread"), (5, "blend")):
            if key in uni:
                adapter.set_param(base + offset, uni[key])

    # Sub oscillator and noise. Every patch of the pack names both, and
    # neither reached the engine: the ladder bass, drawn with a sub at 0.3,
    # played without one, and its fundamental sat 23.7 dB under its target
    # profile (daily chain 2026-11-26). The engine has no noise source of
    # its own: noise is a wave of an oscillator, here the third, which no
    # patch of the pack takes.
    sub = synth.get("sub", {})
    if "level" in sub:
        adapter.set_param(27, sub["level"])
    if "shape" in sub:
        adapter.set_param(26, sub["shape"])
    if "octave" in sub:
        adapter.set_param(194, sub["octave"])
    noise = synth.get("noise", {})
    if noise.get("level", 0.0) > 0.0:
        if any(osc.get("id") == 3 for osc in synth.get("oscillators", [])):
            raise ValueError(f"{patch.get('id')}: oscillator 3 carries the noise and is taken")
        adapter.set_param(20, NOISE_WAVE)
        adapter.set_param(23, noise["level"])

    # One voice is a mono synth's: notes that are tied go on in it and slide,
    # others are struck anew. More are as many notes as may sound at a time.
    if synth.get("voices") == 1:
        adapter.set_param(VOICE_MODE, LEGATO)
        adapter.set_param(GLIDE_LEGATO, 1)
        adapter.set_param(GLIDE_TIME, SLIDE_S)
    elif "voices" in synth:
        adapter.set_param(VOICE_LIMIT, synth["voices"])

    # Filter
    filt = synth.get("filter", {})
    if "type" in filt:
        adapter.set_param(30, FILTER_TYPES[filt["type"]])
    if "cutoff" in filt:
        adapter.set_param(31, filt["cutoff"])
    if "resonance" in filt:
        adapter.set_param(32, filt["resonance"])
    if "drive" in filt:
        adapter.set_param(33, filt["drive"])
    if "morph" in filt:
        adapter.set_param(39, filt["morph"])

    # Effects: the chorus is on while its mix is away from zero.
    chorus = synth.get("fx", {}).get("chorus", {})
    for key, pid in (("mix", FX_CHORUS_MIX), ("rate", FX_CHORUS_MIX + 1), ("depth", FX_CHORUS_MIX + 2)):
        if key in chorus:
            adapter.set_param(pid, chorus[key])

    # Filter envelope (param.zig fenv_amount = 273, in octaves; attack, decay, sustain, release).
    fenv = synth.get("filter_env", {})
    for key, pid in (("amount", FENV_AMOUNT), ("attack", FENV_AMOUNT + 1), ("decay", FENV_AMOUNT + 2),
                     ("sustain", FENV_AMOUNT + 3), ("release", FENV_AMOUNT + 4)):
        if key in fenv:
            adapter.set_param(pid, fenv[key])

    # Amp envelope
    env = synth.get("amp_env", {})
    if "attack" in env:
        adapter.set_param(40, env["attack"])
    if "decay" in env:
        adapter.set_param(41, env["decay"])
    if "sustain" in env:
        adapter.set_param(42, env["sustain"])
    if "release" in env:
        adapter.set_param(43, env["release"])

    # Master volume / output trim
    output = synth.get("output", {})
    if "trim_db" in output:
        # Convert dB trim to linear (approximate for small values)
        import math
        linear = math.pow(10, output["trim_db"] / 20.0)
        adapter.set_param(5, min(1.0, linear * 0.8))  # scale relative to default 0.8

    time.sleep(0.05)


# What the patch itself sets of the parameters a macro moves (param.zig:
# filter_resonance 32, filter_drive 33, filter_morph 39).
_PATCH_FILTER_FIELDS = {32: "resonance", 33: "drive", 39: "morph"}


def _patch_value(patch: dict, param_id: int):
    field = _PATCH_FILTER_FIELDS.get(param_id)
    if field is None:
        return None
    return patch.get("synth", {}).get("filter", {}).get(field)


def apply_variant(adapter: Any, variant: dict, pack: dict, patch: dict) -> None:
    """Apply a render variant's macro states.

    Args:
        adapter: TransportAdapter
        variant: Variant definition (dry/slow_mod/extreme_mod)
        pack: Full pack for macro definitions
        patch: Current patch for per-filter targets
    """
    macros = pack.get("macros", {})
    macro_states = variant.get("macro_states", {})
    filter_type = patch.get("synth", {}).get("filter", {}).get("type")

    # What every macro adds to each parameter, gathered first: two macros
    # may move one (pressure and character both the drive of a ladder), and
    # the last to write won.
    added: dict[int, float] = {}
    fixed: dict[int, float] = {}
    for macro_name, intensity in macro_states.items():
        if intensity == 0:
            continue
        macro = macros[macro_name]
        per_filter = macro.get("per_filter_targets", {})
        targets = per_filter[filter_type] if filter_type and filter_type in per_filter else macro.get("targets", [])
        for target in targets:
            param_id = target["param_id"]
            # A fixed setting the macro needs (a mode), not scaled by its intensity.
            if "value" in target:
                fixed[param_id] = target["value"]
            else:
                added[param_id] = added.get(param_id, 0.0) + intensity * target["amount"]

    for param_id, value in fixed.items():
        adapter.set_param(param_id, value)
    for param_id, amount in added.items():
        # On what the patch sets, the macros add: a variant is the patch with
        # more drive and resonance, not another patch. (They set the value
        # outright: "slow_mod" gave the ladder bass less drive than the
        # patch, 0.15 for 0.2, and the comb pluck a resonance of 0.09 for
        # 0.75, the ring that makes it a pluck.) Where the patch sets
        # nothing (the LFO's rate and depth), the macros' sum is the value.
        base = _patch_value(patch, param_id)
        adapter.set_param(param_id, amount if base is None else min(1.0, max(0.0, base + amount)))

    time.sleep(0.02)
