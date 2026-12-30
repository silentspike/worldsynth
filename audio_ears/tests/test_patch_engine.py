"""A golden patch reaches the engine whole: its sub and its noise as well."""
from audio_ears.core import patch_engine
from audio_ears.core.engine_defaults import engine_ranges


class Recorder:
    def __init__(self):
        self.sent = {}
        self.sent_before_reset = None

    def reset(self):
        self.sent_before_reset = dict(self.sent)

    def set_param(self, param_id, value):
        self.sent[param_id] = value


def patch_named(name):
    return next(p for p in patch_engine.load_pack()["patches"] if p["id"] == name)


def test_the_sub_of_a_patch_is_set():
    adapter = Recorder()
    patch_engine.apply_patch(adapter, patch_named("abuse_automation"))
    assert adapter.sent[27] == 0.1
    # It has no noise: oscillator 3 stays as the reset left it.
    assert 20 not in adapter.sent and 23 not in adapter.sent


def test_the_basses_play_their_upper_bass_without_a_sub():
    for name in ("ladder_mono_bass", "k35_nasal_bass"):
        adapter = Recorder()
        patch_engine.apply_patch(adapter, patch_named(name))
        assert adapter.sent[27] == 0.0, name                         # no sub
        assert adapter.sent[15] == 1 and adapter.sent[17] == 2 and adapter.sent[18] == 0.75, name  # osc 2: a saw two octaves up
        assert adapter.sent[273] > 0.0, name                         # the filter opens for the punch


def test_noise_plays_on_the_third_oscillator():
    adapter = Recorder()
    patch = patch_named("comb_pluck")
    patch_engine.apply_patch(adapter, patch)
    assert adapter.sent[20] == patch_engine.NOISE_WAVE
    assert patch["synth"]["noise"]["level"] > 0.0
    assert adapter.sent[23] == patch["synth"]["noise"]["level"]
    assert adapter.sent[27] == 0.0


def test_a_reset_takes_the_sub_and_the_noise_back():
    adapter = Recorder()
    patch_engine.hard_reset(adapter)
    assert adapter.sent[27] == 0.0 and adapter.sent[23] == 0.0 and adapter.sent[20] == 1
    assert adapter.sent[26] == 0 and adapter.sent[194] == 0
    # The engine's own reset before them all: it takes back the unison, the
    # chorus and the filter envelope, which the defaults do not name.
    assert adapter.sent_before_reset == {}


def test_every_patch_of_the_pack_applies():
    for patch in patch_engine.load_pack()["patches"]:
        adapter = Recorder()
        patch_engine.apply_patch(adapter, patch)
        assert adapter.sent[27] == patch["synth"]["sub"]["level"], patch["id"]


def test_unison_chorus_and_filter_envelope_reach_the_engine():
    adapter = Recorder()
    patch = {"synth": {
        "oscillators": [{"id": 2, "engine": 1, "level": 0.5, "unison": {"count": 5, "detune": 12, "spread": 1.0, "blend": 0.8}}],
        "fx": {"chorus": {"mix": 0.3, "rate": 0.4, "depth": 0.5}},
        "filter_env": {"amount": 2.0, "attack": 0.001, "decay": 0.12, "sustain": 0.0, "release": 0.1},
    }}
    patch_engine.apply_patch(adapter, patch)
    # Oscillator 2's unison: count 161, detune 162, spread 163, blend 166 (param.zig osc2_uni_*).
    assert (adapter.sent[161], adapter.sent[162], adapter.sent[163], adapter.sent[166]) == (5, 12, 1.0, 0.8)
    assert (adapter.sent[68], adapter.sent[69], adapter.sent[70]) == (0.3, 0.4, 0.5)
    assert [adapter.sent[i] for i in range(273, 278)] == [2.0, 0.001, 0.12, 0.0, 0.1]


def test_the_pads_are_wide():
    for name in ("silky_pad", "phaser_motion_pad"):
        adapter = Recorder()
        patch_engine.apply_patch(adapter, patch_named(name))
        assert adapter.sent[155] >= 3 and adapter.sent[157] == 1.0, name   # unison voices, full spread
        assert adapter.sent[68] > 0.0, name                                  # the chorus on


def test_a_variant_adds_to_the_patch_and_two_macros_on_one_parameter_add_up():
    pack = patch_engine.load_pack()
    adapter = Recorder()
    patch = {"synth": {"filter": {"type": "Ladder", "resonance": 0.6, "drive": 0.2}}}
    patch_engine.apply_variant(adapter, {"macro_states": {"pressure": 0.15, "character": 0.3}}, pack, patch)
    # Drive: 0.2 of the patch + pressure 0.15 x 1.0 + character (Ladder) 0.3 x 0.5.
    assert abs(adapter.sent[33] - (0.2 + 0.15 + 0.15)) < 1e-12
    # Resonance: 0.6 + pressure 0.15 x 0.5 + character 0.3 x 0.3.
    assert abs(adapter.sent[32] - (0.6 + 0.075 + 0.09)) < 1e-12
    # Clamped at 1.
    patch_engine.apply_variant(adapter, {"macro_states": {"pressure": 1.0}}, pack, {"synth": {"filter": {"type": "SVF", "drive": 0.8}}})
    assert adapter.sent[33] == 1.0


def test_every_golden_patch_has_its_oscillators_and_its_envelope():
    # The basses lost their amp envelope in an edit of the pack and
    # played the reset's: a patch without one is not the patch.
    for patch in patch_engine.load_pack()["patches"]:
        synth = patch["synth"]
        assert synth.get("oscillators"), patch["id"]
        assert {"attack", "decay", "sustain", "release"} <= set(synth.get("amp_env", {})), patch["id"]


def test_every_value_of_a_take_is_one_the_engine_takes():
    """The engine holds a value within its range: one beyond it is not what plays, and the take would not be recorded."""
    pack, ranges = patch_engine.load_pack(), engine_ranges()
    for patch in pack["patches"]:
        for name, variant in pack["render_variants"].items():
            adapter = Recorder()
            patch_engine.hard_reset(adapter)
            patch_engine.apply_patch(adapter, patch)
            patch_engine.apply_variant(adapter, variant, pack, patch)
            beyond = {number: value for number, value in adapter.sent.items() if not ranges[number][0] <= value <= ranges[number][1]}
            assert beyond == {}, (patch["id"], name)
