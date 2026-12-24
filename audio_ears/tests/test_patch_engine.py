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


def test_the_sub_of_a_bass_is_set():
    adapter = Recorder()
    patch_engine.apply_patch(adapter, patch_named("ladder_mono_bass"))
    assert adapter.sent[27] == 0.3
    # It has no noise: oscillator 3 stays as the reset left it.
    assert 20 not in adapter.sent and 23 not in adapter.sent


def test_noise_plays_on_the_third_oscillator():
    adapter = Recorder()
    patch_engine.apply_patch(adapter, patch_named("comb_pluck"))
    assert adapter.sent[20] == patch_engine.NOISE_WAVE
    assert adapter.sent[23] == 0.3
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
