"""How long a preset rings on after its keys are let go, worked out from its values.

The preset suite waits this long before it asks for silence (5-DiesAway), the
same for a take played live and one rendered offline. A wait of its own length
made every reverb a fault: at its default decay the reverb falls 60 dB in
5.1 s, and the offline take ended 1.6 s after the key.

The times are those the engine works with:
- the amplifier release (param.zig env_release, s): three times the release
  and a second, as before;
- the reverb's decay (engine.zig fx_run_reverb): 0.2 s + 9.8 s x the knob, its T60;
- the delay (delay.zig): each pass of the line loses -20 log10 of the feedback,
  cross feedback included, at most 0.95 together; frozen it never ends.
They are added: the delay feeds the reverb, and both are fed until the release
is over. `audio_ears/suites/presets.py` checks the reverb's and the delay's
time against a render before it judges a bank offline (`check_the_times`).
"""
from __future__ import annotations

import math

# Names and numbers of the parameters read (src/engine/param.zig), and what a layer without them has.
PARAMS = {
    "env_release": (43, 0.3), "layer_on": (265, 1.0), "tempo": (126, 120.0),
    "fx_reverb_mix": (61, 0.0), "fx_reverb_decay": (63, 0.5),
    "fx_delay_mix": (65, 0.0), "fx_delay_time_l": (66, 375.0), "fx_delay_time_r": (84, 375.0), "fx_delay_link": (85, 1.0),
    "fx_delay_feedback": (67, 0.4), "fx_delay_cross_fb": (109, 0.0), "fx_delay_freeze": (104, 0.0),
    "fx_delay_sync": (87, 0.0), "fx_delay_note_div": (108, 2.0), "fx_delay_resonator": (111, 0.0),
    "voice_mode": (287, 0.0),  # nothing of the ringing: whether the layer plays one voice (`one_voice`)
}
NOTE_DIVISIONS = (4.0, 2.0, 1.0, 0.5, 0.25, 0.75, 2.0 / 3.0)  # beats, delay.zig NoteDivision
MIX_OFF = 0.001            # engine.zig: an effect mixed in by no more than this is off
FEEDBACK_MOST = 0.95       # delay.zig: of feedback and cross feedback together
RESONATOR_FEEDBACK = 0.999  # delay.zig: the resonator, with a line under 50 ms


def reverb_t60_s(values: dict) -> float:
    if values["fx_reverb_mix"] <= MIX_OFF:
        return 0.0
    return 0.2 + 9.8 * min(1.0, max(0.0, values["fx_reverb_decay"]))


def delay_t60_s(values: dict) -> float:
    """From the last sound into the line until its repeats are 60 dB down; inf if they never are."""
    if values["fx_delay_mix"] <= MIX_OFF:
        return 0.0
    if values["fx_delay_sync"] > 0.5:
        division = NOTE_DIVISIONS[int(min(6.0, max(0.0, values["fx_delay_note_div"])))]
        line = 60.0 / values["tempo"] * division
    else:
        line = values["fx_delay_time_l"] / 1000.0
        if values["fx_delay_link"] <= 0.5:
            line = max(line, values["fx_delay_time_r"] / 1000.0)
    if values["fx_delay_freeze"] > 0.5:
        return math.inf
    if values["fx_delay_resonator"] > 0.5 and line < 0.05:
        loop = RESONATOR_FEEDBACK
    else:
        loop = min(values["fx_delay_feedback"] + values["fx_delay_cross_fb"], FEEDBACK_MOST)
    if loop <= 0.001:  # one repeat, 60 dB down at the next
        return line
    return line * (1.0 + 60.0 / (-20.0 * math.log10(loop)))


def layer_ring_s(values: dict) -> float:
    if values["layer_on"] <= 0.5:
        return 0.0
    return 1.0 + 3.0 * values["env_release"] + delay_t60_s(values) + reverb_t60_s(values)


def one_voice(layers: list[dict]) -> bool:
    """Whether a held chord sounds one key alone: no layer that is on plays polyphonic (voice_mode 0)."""
    return all(layer.get("voice_mode", 0.0) > 0.5 for layer in layers if layer.get("layer_on", 1.0) > 0.5)


def ring_s(layers: list[dict]) -> float:
    """The longest of the layers, each a dict of values by the names in PARAMS (a missing one has its
    default; the tempo is the first layer's, param.zig SHARED_IDS)."""
    tempo = layers[0].get("tempo", PARAMS["tempo"][1])
    return max(layer_ring_s({name: float({**layer, "tempo": tempo}.get(name, default))
                             for name, (_, default) in PARAMS.items()}) for layer in layers)


def layers_of_file(path) -> list[dict]:
    """The layers of a preset file. A layer past the first is off unless the file says it is on."""
    import json
    from pathlib import Path
    doc = json.loads(Path(path).read_text())
    layers = [dict(layer.get("params", {})) for layer in doc["layers"]]
    for later in layers[1:]:
        later.setdefault("layer_on", 0.0)
    return layers


def layers_of_engine(count: int) -> list[dict]:
    """The same values asked of the running engine."""
    from .ws import engine_param_values
    names = {number: name for name, (number, _) in PARAMS.items()}
    layers = []
    for layer in range(count):
        got = engine_param_values(list(names), layer=layer)
        missing = sorted(set(names) - set(got) - ({PARAMS["tempo"][0]} if layer else set()))
        if missing:
            raise RuntimeError(f"the engine did not say parameters {missing} of layer {layer}")
        layers.append({names[number]: value for number, value in got.items()})
    return layers
