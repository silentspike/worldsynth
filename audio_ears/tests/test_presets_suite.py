"""The judgement of the preset suite (suites/presets.py) on takes made here:
a clean preset scores at least 9 in every test, and each fault it is there
to find (silence, a second strike that does not sound, the output limiter,
a sound that does not end) takes its test below 9."""
import json
import socket
import struct

import numpy as np
import pytest

from audio_ears.core import capture, ringing as ringing_times
from audio_ears.core.checks import INTERNAL, Takes
from audio_ears.core.reading import judge
from audio_ears.suites import presets

SR = 48000
RING = 1.9  # s: what a preset without delay and reverb rings on with the default release of 0.3 s


def tone(seconds, spans, amp=0.1, hz=220.0):
    """A sine of `amp` where (start, end) of `spans` hold a key, nothing elsewhere."""
    t = np.arange(int(seconds * SR)) / SR
    x = np.zeros_like(t)
    for a, b in spans:
        on = (t >= a) & (t < b)
        x[on] = amp * np.sin(2 * np.pi * hz * t[on])
    return x


def write(tmp, name, left, right=None):
    right = left if right is None else right
    data = np.empty(2 * len(left), dtype=np.float32)
    data[0::2], data[1::2] = left, right
    data.tofile(tmp / f"{name}.f32raw")


@pytest.fixture
def wav(tmp_path, monkeypatch):
    monkeypatch.setattr(capture, "WAV_DIR", tmp_path)
    return tmp_path


def key_tones(rate=SR, plays=lambda key: key, cents=0.0):
    """The takes of 8-InTune, a sine on each key: `plays` says which key really sounds, `cents` how far D4 stands off."""
    def sine(key, seconds):
        t = np.arange(int(seconds * rate)) / rate
        hz = presets.key_hz(plays(key)) * 2 ** ((cents if key == 62 else 0.0) / 1200)
        return np.where((t >= 0.1) & (t < seconds - 0.2), 0.1 * np.sin(2 * np.pi * hz * t), 0.0)
    found = {f"key{key}": sine(key, 1.8) for key in (presets.HOME, *presets.KEYS)}
    return found | {"keyheld": sine(presets.HOME, 5.3), "keychord": sum(sine(key, 2.8) for key in presets.KEY_CHORD)}


def takes_of(wav, note=None, chord=None, again=None, full=None, keys=None):
    slug = "init_init-x"
    for name, x in (key_tones() if keys is None else keys).items():
        write(wav, f"pre_{slug}_{name}", x)
    _, _, on, off = presets.NOTE
    write(wav, f"pre_{slug}_note", tone(off + presets.tail_s(RING), [(on, off)]) if note is None else note)
    write(wav, f"pre_{slug}_chord", tone(5.0, [(0.1, 2.6)], amp=0.3) if chord is None else chord)
    write(wav, f"pre_{slug}_again", tone(5.5, [(0.1, 1.1), (3.1, 4.1)]) if again is None else again)
    write(wav, f"pre_{slug}_full", tone(5.0, [(0.1, 2.6)], amp=0.6) if full is None else full)


def scores(wav, ring=RING):
    out = {}
    for check in presets.checks_of("init/init-x.wsp", ring):
        takes = Takes(INTERNAL, None, SR)
        out[check.name.split(":")[1]] = judge(check.name, check.gate, check.judge(takes),
                                              health_issues=takes.health_issues)["objective_score"]
    return out


def test_a_clean_preset_scores_at_least_nine_in_every_test(wav):
    takes_of(wav)
    got = scores(wav)
    assert set(got) == {"1-Note", "2-Chord", "3-Again", "4-FullChord", "5-DiesAway", "8-InTune"}
    assert all(s >= 9 for s in got.values()), got


def test_a_silent_preset_fails_what_it_should_sound_in(wav):
    silent = np.zeros(int(3.9 * SR))
    takes_of(wav, note=silent, chord=np.zeros(5 * SR), again=np.zeros(int(5.5 * SR)), full=np.zeros(5 * SR),
             keys={name: np.zeros_like(x) for name, x in key_tones().items()})
    got = scores(wav)
    # Every test: a silent chord is no clean one, and nothing that sounded
    # cannot have died away.
    assert all(s < 9 for s in got.values()), got


def test_a_sound_transposed_twice_is_not_in_tune(wav):
    takes_of(wav, keys=key_tones(plays=lambda key: 60 + 2 * (key - 60)))
    assert scores(wav)["8-InTune"] < 9


@pytest.mark.parametrize("cents, passes", [(4.0, True), (6.0, False)])
def test_a_key_beside_its_pitch_is_not_in_tune(wav, cents, passes):
    takes_of(wav, keys=key_tones(cents=cents))
    assert (scores(wav)["8-InTune"] >= 9) is passes


def in_tune(mono=False):
    check = [c for c in presets.checks_of("init/init-x.wsp", RING, mono=mono) if c.name.endswith("8-InTune")][0]
    return judge(check.name, check.gate, check.judge(Takes(INTERNAL, None, SR)))


def test_one_voice_plays_the_keys_of_the_chord_one_by_one(wav):
    def score(**changed):
        t = np.arange(int(1.8 * SR)) / SR
        alone = {name: np.where((t >= 0.1) & (t < 1.6), 0.1 * np.sin(2 * np.pi * hz * t), 0.0) for name, hz in changed.items()}
        takes_of(wav, keys={name: x for name, x in key_tones().items() if name != "keychord"} | alone)
        return in_tune(mono=True)["objective_score"]
    assert set(presets.KEYS) >= set(presets.KEY_CHORD)
    assert score() == 10
    assert score(key73=presets.key_hz(73) * 2 ** (6 / 1200)) < 9  # beside its key
    assert score(key66=presets.key_hz(64)) < 9  # another key


def test_a_key_of_the_chord_says_by_how_many_partials(wav):
    takes_of(wav)
    said = [r["what"] for r in in_tune()["readings"] if "in the chord against" in r["what"]]
    assert len(said) == len(presets.KEY_CHORD) and all("by 1 partials" in what for what in said), said


def test_a_key_that_is_not_judged_in_the_chord_is_named_and_one_without_any_is_no_pass(wav, monkeypatch):
    takes_of(wav)
    heard = presets.on_keys

    def without(left_out):
        return lambda *a: [one if i not in left_out else {"cents": None, "asked": 0} for i, one in enumerate(heard(*a))]
    monkeypatch.setattr(presets, "on_keys", without({2}))
    result = in_tune()
    said = [r["what"] for r in result["readings"] if "in the chord against" in r["what"]]
    assert len(said) == 3 and not any("A4" in what for what in said), said
    assert result["not_measured"] == ["A4 in the chord"] and "NOT MEASURED: A4 in the chord" in result["detail"]
    monkeypatch.setattr(presets, "on_keys", without({0, 1, 2, 3}))
    assert in_tune()["objective_score"] < 9


def held_key(spread=(0.0,), rate=0.0, depth=0.0, up=False):
    """C4 for five seconds: oscillators `spread` cents beside it, an LFO of `rate` Hz that bends by `depth` cents (`up`: up alone)."""
    t = np.arange(int(5.3 * SR)) / SR
    lfo = np.sin(2 * np.pi * rate * t)
    bend = depth * (0.5 + 0.5 * lfo if up else lfo)
    x = sum(0.05 * np.sin(2 * np.pi * np.cumsum(n * presets.key_hz(60) * 2 ** ((c + bend) / 1200)) / SR) / n for c in spread for n in (1, 2, 3))
    return np.where((t >= 0.1) & (t < 5.1), x, 0.0)


@pytest.mark.parametrize("sound, passes", [
    (dict(spread=(-10, 10)), True), (dict(spread=(-20, -7, 7, 20)), True), (dict(rate=5.0, depth=25.0), True), (dict(spread=(0, 8)), True),
    (dict(spread=(30,)), False), (dict(spread=(0, 30)), False), (dict(rate=5.0, depth=30.0, up=True), False), (dict(spread=(-60,)), False),
])
def test_the_whole_sound_stands_on_the_key_however_wide_it_is(wav, sound, passes):
    takes_of(wav, keys=key_tones() | {"keyheld": held_key(**sound)})
    assert (scores(wav)["8-InTune"] >= 9) is passes


def test_the_takes_of_the_keys_are_still(tmp_path):
    import json
    from audio_ears.core.ringing import one_voice
    file = tmp_path / "a.wsp"
    file.write_text(json.dumps({"layers": [{"params": {"osc2_detune": 7.0, "osc2_octave": 1, "voice_mode": 2}, "mod_matrix": [1, 2, 0.1]}, {}]}))
    doc = json.loads(presets.write_still(file, tmp_path / "b.wsp").read_text())
    for layer in doc["layers"]:
        assert {k: layer["params"][k] for k in presets.STILL} == {k: v for k, (_, v) in presets.STILL.items()}
    assert doc["layers"][0]["params"]["osc2_octave"] == 1 and doc["layers"][0]["mod_matrix"] == [1, 2, 0.1]
    assert one_voice([{"voice_mode": 2.0}, {"voice_mode": 0.0, "layer_on": 0.0}])
    assert not one_voice([{"voice_mode": 2.0}, {"voice_mode": 0.0, "layer_on": 1.0}]) and not one_voice([{}])


def of_c4(wav, stem, sound):
    """8-InTune of a preset of the name `stem` whose C4 is `sound`."""
    takes_of(wav, keys=key_tones() | {"key60": sound})
    check = [c for c in presets.checks_of(f"bank/{stem}.wsp", RING) if c.name.endswith("8-InTune")][0]
    for file in wav.glob("pre_init_init-x_*"):
        file.rename(wav / file.name.replace("init_init-x", presets._slug(f"bank/{stem}.wsp")))
    return judge(check.name, check.gate, check.judge(Takes(INTERNAL, None, SR)))


NOISE = np.random.default_rng(1).standard_normal(int(1.8 * SR)) * 0.1


@pytest.mark.parametrize("stem", ["fm-percussion-hit-001", "sub-fx-rise-002"])
def test_a_drum_or_an_effect_without_a_key_is_named_and_not_judged(wav, stem):
    with pytest.raises(presets.NotApplicable, match="the sound has no key"):
        of_c4(wav, stem, NOISE)


@pytest.mark.parametrize("stem", ["fm-bass-example-001", "init-fm", "sub-pad-example-percussion-003"])
def test_any_other_sound_has_to_have_its_key(wav, stem):
    assert of_c4(wav, stem, NOISE)["objective_score"] < 9
    t = np.arange(int(1.8 * SR)) / SR
    beside = 0.1 * np.sin(2 * np.pi * presets.key_hz(60) * 2 ** (60 / 1200) * t)  # a quarter tone and more off: no partial of C4
    assert of_c4(wav, stem, beside)["objective_score"] < 9


@pytest.mark.parametrize("noise", [0.0, 0.05])
@pytest.mark.parametrize("chord, passes", [((62, 66, 69, 73), True), ((62, 54, 69, 73), False), ((62, 66, 69, 73, 61), False), ((62, 78, 69, 73), False)])
def test_a_key_that_was_not_played_is_heard_in_the_chord(wav, chord, passes, noise):
    """Also in a sound with breath: `noise` of its power, in each key and in the chord alike."""
    rng = np.random.default_rng(1)

    def saw(key, seconds):
        t = np.arange(int(seconds * SR)) / SR
        x = sum(0.05 * np.sin(2 * np.pi * n * presets.key_hz(key) * t) / n for n in range(1, 12))
        x = x + rng.standard_normal(len(x)) * np.sqrt(np.mean(x**2) * noise / (1 - noise))
        return np.where((t >= 0.1) & (t < seconds - 0.2), x, 0.0)
    takes_of(wav, keys={f"key{key}": saw(key, 1.8) for key in (presets.HOME, *presets.KEYS)}
             | {"keyheld": saw(presets.HOME, 5.3), "keychord": sum(saw(key, 2.8) for key in chord)})
    assert (scores(wav)["8-InTune"] >= 9) is passes


def test_a_pluck_is_judged_by_how_loud_it_strikes(wav):
    # A note that dies away within the held key: its momentary maximum
    # (-26 LUFS) counts, not the mean over the silence after it.
    _, _, on, off = presets.NOTE
    t = np.arange(int((off + 2.3) * SR)) / SR
    pluck = np.where(t >= on, 0.1 * np.sin(2 * np.pi * 220 * t) * np.exp(-(t - on) / 0.15), 0.0)
    takes_of(wav, note=pluck)
    assert scores(wav)["1-Note"] >= 9


def test_a_second_strike_that_does_not_sound_fails_again(wav):
    # The spectral engine once played its first note after a reset only.
    takes_of(wav, again=tone(5.5, [(0.1, 1.1)]))
    got = scores(wav)
    assert got["3-Again"] < 9, got
    assert got["1-Note"] >= 9


def test_a_second_strike_much_quieter_fails_again(wav):
    # 10.5 dB quieter: the voice kept something of its last note.
    takes_of(wav, again=tone(5.5, [(0.1, 1.1)]) + tone(5.5, [(3.1, 4.1)], amp=0.03))
    assert scores(wav)["3-Again"] < 9


def test_a_full_chord_at_the_output_limiter_fails(wav):
    # Peaks at 0.96: one sample at the limiter's 0.95 is a failure, even
    # below the clip level of the recording's health check.
    takes_of(wav, full=tone(5.0, [(0.1, 2.6)], amp=0.96))
    got = scores(wav)
    assert got["4-FullChord"] < 9, got


def test_a_full_chord_above_minus_one_dbtp_fails_without_the_limiter(wav):
    takes_of(wav, full=tone(5.0, [(0.1, 2.6)], amp=0.93))  # -0.6 dBFS, below 0.95
    assert scores(wav)["4-FullChord"] < 9


def test_a_sound_that_rings_on_fails_dies_away(wav):
    _, _, on, off = presets.NOTE
    x = tone(off + 2.3, [(on, off)]) + tone(off + 2.3, [(off, off + 2.3)], amp=0.01)  # -20 dB on
    takes_of(wav, note=x)
    got = scores(wav)
    assert got["5-DiesAway"] < 9, got
    assert got["1-Note"] >= 9


def ringing(ring, t60, level=0.1, hung=0.0):
    """A held note, then a tail that falls 60 dB in `t60` s, and with `hung` a key that never ends."""
    _, _, on, off = presets.NOTE
    t = np.arange(int((off + presets.tail_s(ring)) * SR)) / SR
    gain = np.where(t < on, 0.0, np.where(t < off, level, level * 10.0 ** (-3.0 * (t - off) / t60)))
    return (gain + np.where(t >= off, hung, 0.0)) * np.sin(2 * np.pi * 220 * t)


def layer(**values):
    return {name: default for name, (_, default) in ringing_times.PARAMS.items()} | values


def test_a_reverb_is_given_the_time_it_rings(wav):
    # The reverb at its default decay falls 60 dB in 5.1 s: after 1.6 s, the wait there was, it stood at -19 dB.
    ring = ringing_times.ring_s([layer(fx_reverb_mix=0.2)])
    assert ring == pytest.approx(1.9 + 5.1)
    takes_of(wav, note=ringing(ring, 5.1))
    assert scores(wav, ring)["5-DiesAway"] >= 9


def test_a_key_that_hangs_under_a_reverb_still_fails(wav):
    # The reverb rings out in its time, the note does not: 40 dB down it goes on.
    ring = ringing_times.ring_s([layer(fx_reverb_mix=0.2)])
    takes_of(wav, note=ringing(ring, 5.1, hung=0.001))
    assert scores(wav, ring)["5-DiesAway"] < 9


def test_a_key_that_hangs_fails_whatever_the_release(wav):
    for release in (0.1, 2.8):
        ring = ringing_times.ring_s([layer(env_release=release)])
        takes_of(wav, note=ringing(ring, 0.1, hung=0.05))
        assert scores(wav, ring)["5-DiesAway"] < 9, release


@pytest.mark.parametrize("values", [
    {"fx_delay_mix": 0.2, "fx_delay_freeze": 1.0},                                # feedback 1: it never ends
    {"fx_delay_mix": 0.2, "fx_delay_feedback": 0.95, "fx_delay_time_l": 2700.0},  # over six minutes
])
def test_a_delay_that_rings_for_too_long_fails_by_its_values(wav, values):
    ring = ringing_times.ring_s([layer(**values)])
    assert ring > presets.RING_MAX_S
    takes_of(wav)  # a take that is silent at its end does not help it
    for check in presets.checks_of("init/init-x.wsp", ring):
        if check.name.endswith("5-DiesAway"):
            result = judge(check.name, check.gate, check.judge(Takes(INTERNAL, None, SR)))
            assert not result["passed"] and "rings on too long" in result["detail"], result


def test_a_take_that_ends_before_the_ringing_proves_nothing(wav):
    takes_of(wav)
    with pytest.raises(ValueError, match="the take ends"):
        scores(wav, ring=7.0)


def test_the_times_are_worked_out_as_the_engine_works():
    ms = ringing_times
    assert ms.reverb_t60_s(layer(fx_reverb_mix=0.3, fx_reverb_decay=1.0)) == pytest.approx(10.0)
    assert ms.reverb_t60_s(layer(fx_reverb_decay=1.0)) == 0.0  # not mixed in
    # Half the level each pass: 60 dB in 9.97 passes, after the first repeat.
    assert ms.delay_t60_s(layer(fx_delay_mix=0.2, fx_delay_time_l=500.0, fx_delay_feedback=0.5)) == pytest.approx(0.5 * 10.966, rel=1e-3)
    # In time with the tempo: a dotted eighth at 90 is half a second.
    assert ms.delay_t60_s(layer(fx_delay_mix=0.2, fx_delay_sync=1.0, fx_delay_note_div=5.0, tempo=90.0,
                                fx_delay_feedback=0.5)) == pytest.approx(0.5 * 10.966, rel=1e-3)
    # The longer of two lines that are not linked; cross feedback counts, at most 0.95 in all.
    apart = layer(fx_delay_mix=0.2, fx_delay_link=0.0, fx_delay_time_l=100.0, fx_delay_time_r=400.0, fx_delay_feedback=0.5)
    assert ms.delay_t60_s(apart) == pytest.approx(0.4 * 10.966, rel=1e-3)
    both = ms.delay_t60_s(layer(fx_delay_mix=0.2, fx_delay_feedback=0.9, fx_delay_cross_fb=0.9))
    assert both == pytest.approx(ms.delay_t60_s(layer(fx_delay_mix=0.2, fx_delay_feedback=0.95)))
    # The longest layer counts, one that is off does not.
    assert ms.ring_s([layer(), layer(env_release=2.0), layer(env_release=9.0, layer_on=0.0)]) == pytest.approx(7.0)


def test_the_parameters_are_those_of_the_engine():
    import re
    from pathlib import Path
    source = (Path(__file__).resolve().parents[2] / "src/engine/param.zig").read_text()
    for name, (number, default) in ringing_times.PARAMS.items():
        assert re.search(rf"^    {name} = {number},", source, re.M), name
        assert float(re.search(rf"\.{name} => \.\{{[^}}]*\.default = ([\d.]+)", source)[1]) == default, name
    for name, (number, _) in presets.STILL.items():
        assert re.search(rf"^    {name} = {number},", source, re.M), name


def test_an_offset_fails_the_note(wav):
    _, _, on, off = presets.NOTE
    takes_of(wav, note=tone(off + 2.3, [(on, off)]) + np.where(np.arange(int((off + 2.3) * SR)) < off * SR, 0.01, 0.0))
    assert scores(wav)["1-Note"] < 9


def test_every_preset_has_its_tests_named_by_its_file(wav):
    names = [c.name for c in presets.checks_of("fm/fm-bass-deep-001.wsp")]
    assert names == [f"fm-bass-deep-001:{t}" for t in ("1-Note", "2-Chord", "3-Again", "4-FullChord", "5-DiesAway", "8-InTune")]


def test_rendered_takes_are_judged_at_their_own_rate(tmp_path):
    # The offline renderer writes 44.1 kHz WAV files; the windows of each
    # test are in seconds, so the same tone judges the same.
    import soundfile as sf
    rate = 44100
    slug = "init_init-x"

    def at(seconds, spans, amp=0.1):
        t = np.arange(int(seconds * rate)) / rate
        x = np.zeros_like(t)
        for a, b in spans:
            on = (t >= a) & (t < b)
            x[on] = amp * np.sin(2 * np.pi * 220 * t[on])
        return np.stack([x, x], axis=1)
    sf.write(tmp_path / f"pre_{slug}_note.wav", at(1.6 + presets.tail_s(RING), [(0.1, 1.6)]), rate, subtype="FLOAT")
    sf.write(tmp_path / f"pre_{slug}_chord.wav", at(5.0, [(0.1, 2.6)], 0.3), rate, subtype="FLOAT")
    sf.write(tmp_path / f"pre_{slug}_again.wav", at(5.5, [(0.1, 1.1), (3.1, 4.1)]), rate, subtype="FLOAT")
    sf.write(tmp_path / f"pre_{slug}_full.wav", at(5.0, [(0.1, 2.6)], 0.6), rate, subtype="FLOAT")
    for name, x in key_tones(rate).items():
        sf.write(tmp_path / f"pre_{slug}_{name}.wav", np.stack([x, x], axis=1), rate, subtype="FLOAT")
    for check in presets.checks_of("init/init-x.wsp", RING):
        takes = presets.RenderedTakes(tmp_path)
        result = judge(check.name, check.gate, check.judge(takes), health_issues=takes.health_issues)
        assert result["objective_score"] >= 9, result
    # Counter-proof: the second strike gone, 3-Again falls below 9.
    sf.write(tmp_path / f"pre_{slug}_again.wav", at(5.5, [(0.1, 1.1)]), rate, subtype="FLOAT")
    again = [c for c in presets.checks_of("init/init-x.wsp") if c.name.endswith("3-Again")][0]
    takes = presets.RenderedTakes(tmp_path)
    assert judge(again.name, again.gate, again.judge(takes))["objective_score"] < 9


def _note_take(amp=0.1, rate=44100):
    _, _, on, off = presets.NOTE
    t = np.arange(int((off + 2.0) * rate)) / rate
    x = np.where((t >= on) & (t < off), amp * np.sin(2 * np.pi * 220 * t), 0.0)
    return np.stack([x, x], axis=1)


def plugin_score(engine, plugin, loaded=True, rate=44100, on=None):
    """Both states alike unless `on` gives the (engine, plugin) pair of the stage turned on."""
    pairs = {"off": (engine, plugin), "on": on or (engine.copy(), plugin.copy())}
    return judge("x:6-Plugin", "plugin", presets.plugin_readings(pairs, rate, loaded))


def test_the_plugin_sounding_as_the_engine_scores_ten():
    take = _note_take()
    assert plugin_score(take, take.copy())["objective_score"] == 10


def test_the_plugin_one_step_of_a_sample_off_fails():
    # Counter-proof: a difference of 1e-5 (-100 dBFS) somewhere is a finding.
    take = _note_take()
    off = take.copy()
    off[30000, 0] += 1e-5
    result = plugin_score(take, off)
    assert not result["passed"], result
    assert "difference" in result["detail"]


def test_two_silent_takes_that_agree_prove_nothing():
    silent = np.zeros((44100 * 3, 2))
    assert not plugin_score(silent, silent.copy())["passed"]


def test_a_preset_the_plugin_did_not_load_fails_even_when_it_sounds_alike():
    take = _note_take()
    assert not plugin_score(take, take.copy(), loaded=False)["passed"]


def test_a_plugin_take_of_another_length_fails():
    take = _note_take()
    assert not plugin_score(take, take[:-128].copy())["passed"]


def test_the_plugins_default_way_has_to_match_too():
    # Equal with the output stage on, but the default way (off) differs: a finding.
    take = _note_take()
    off = take.copy()
    off[30000, 1] += 1e-5
    result = plugin_score(take, off, on=(take.copy(), take.copy()))
    assert not result["passed"], result
    assert "output stage off" in result["detail"] or "(off)" in result["detail"], result["detail"]


def test_the_stage_turned_on_has_to_match_too():
    take = _note_take()
    late = np.roll(take, 32, axis=0)  # the 32-sample line of the stage
    result = plugin_score(take, take.copy(), on=(take.copy(), late))
    assert not result["passed"], result
    assert "(on)" in result["detail"], result["detail"]


def test_a_tool_and_a_plugin_of_another_build_are_not_compared(tmp_path, monkeypatch):
    class Lib:
        def __init__(self, path):
            pass

        def __enter__(self):
            return self

        def __exit__(self, *_):
            pass

        def build_info(self):
            return {"build": "ReleaseFast", "cpu": "x86_64_v3", "commit": "abc"}

    from audio_ears.core import clap_host
    monkeypatch.setattr(clap_host, "Library", Lib)
    monkeypatch.setattr(presets, "tool_build", lambda tool: {"build": "ReleaseSafe", "cpu": "x86_64_v3", "commit": "abc"})
    with pytest.raises(presets.BuildMismatch, match="build ReleaseSafe"):
        presets.same_build("tool", "plugin.clap")
    monkeypatch.setattr(presets, "tool_build", lambda tool: {"build": "ReleaseFast", "cpu": "x86_64_v3", "commit": "abc"})
    assert presets.same_build("tool", "plugin.clap")["build"] == "ReleaseFast"
    # A plugin that says nothing of its build is not compared either.
    monkeypatch.setattr(Lib, "build_info", lambda self: None)
    with pytest.raises(presets.BuildMismatch, match="nothing of its build"):
        presets.same_build("tool", "plugin.clap")


FAKE_TOOL = r'''#!{python}
import json, sys
import numpy as np, soundfile as sf
args = sys.argv[1:]
with open({log!r}, "a") as f:
    f.write(json.dumps(args) + "\n")
if args[0] == "info":
    print(json.dumps({{"build": "ReleaseFast", "cpu": "x86_64_v3", "commit": "abc"}}))
    sys.exit(0)
out = args[args.index("--out") + 1]
rate = 44100
t = np.arange(int(5.5 * rate)) / rate
x = 0.1 * np.sin(2 * np.pi * 220 * t) * (t > 0.1) * (t < 2.6)
sf.write(out, np.stack([x, x], axis=1), rate, subtype="FLOAT")
'''


def test_offline_renders_are_the_plugins_default_way_without_the_output_stage(tmp_path, monkeypatch):
    # The level tests offline run on the plugin's default way:
    # every render the suite asks for passes --output-stage off, a full chord
    # has to stay below -1 dBTP without the limiter.
    import sys
    log = tmp_path / "calls.jsonl"
    tool = tmp_path / "fake-tool"
    tool.write_text(FAKE_TOOL.format(python=sys.executable, log=str(log)))
    tool.chmod(0o755)
    root = tmp_path / "bank"
    (root / "init").mkdir(parents=True)
    preset = root / "init" / "init-x.wsp"
    preset.write_text(json.dumps({"worldsynth_preset": 2, "layers": [{"params": {}}]}))
    # What rings on is held against the engine before the presets play: its own test below.
    checked = []
    monkeypatch.setattr(presets, "check_the_times", lambda tool, folder: checked.append(tool) or {})
    presets.judge_offline(str(tool), [preset], root, tmp_path / "takes")
    assert checked == [str(tool)]
    calls = [__import__("json").loads(line) for line in log.read_text().splitlines()]
    renders = [c for c in calls if c[0] == "render"]
    assert [c[c.index("--phrase") + 1] for c in renders] == ["note", "chord", "again", "full", "sustain"] + (1 + len(presets.KEYS)) * ["note"] + ["chord"] + ["sustain"]
    assert [int(c[c.index("--key") + 1]) for c in renders if "--key" in c] == [60, 60, 38, 62, 66, 69, 73, 81, 86, 62, 60]
    for c in renders:
        assert c[c.index("--output-stage") + 1] == "off", c


def _saw(cents, level, sr=44100, octave=0):
    t = np.arange(5 * sr) / sr
    hz = presets.key_hz(presets.HOME) * 2 ** (octave + cents / 1200)
    return level * sum(np.sin(2 * np.pi * n * hz * t) / n for n in range(1, 9)), sr


def test_each_oscillator_says_where_it_stands():
    # 20 dB under the first, 30 cents off: the middle of the two moves by 0.3 cents, and nothing but its own number says it.
    quiet = _saw(30.0, 0.05)
    stands = presets.stands_of({(0, 1): _saw(0.0, 0.5), (0, 2): quiet, (1, 3): _saw(-7.0, 0.25, octave=-1), (0, 3): _saw(0.0, 0.0005)})
    assert [(s["layer"], s["oscillator"]) for s in stands] == [("A", 1), ("B", 3), ("A", 2)]  # the one at -60 dB is not heard
    assert [s["cents"] for s in stands] == pytest.approx([0.0, -7.0, 30.0], abs=0.3)
    assert [s["under_db"] for s in stands] == pytest.approx([0.0, -6.0, -20.0], abs=0.1)
    both = _saw(0.0, 0.5)[0] + quiet[0]
    assert abs(presets.middle_of_power(both, 44100, presets.key_hz(presets.HOME))) < 1.0
    assert "B oscillator 3 -7.0 cents (-6.0 dB)" in presets.stands_text(stands)


def test_an_oscillator_is_heard_alone(tmp_path):
    preset = tmp_path / "x.wsp"
    preset.write_text(json.dumps({"layers": [
        {"params": {"osc1_level": 0.8, "osc2_level": 0.4, "osc2_engine": 0, "osc3_level": 0.3, "osc3_engine": 4, "sub_level": 0.5,
                    "osc2_detune": -7.0, "osc2_uni_detune": 12.0, "chord_on": 1, "lfo2_depth": 0.5}},
        {"params": {"osc1_level": 1.0, "layer_on": 1}}, {"params": {"osc1_level": 1.0}}]}))
    # Noise has no pitch, a layer past the first is off unless the file says otherwise.
    assert presets.oscillators_of(presets.layers_of_file(preset)) == [(0, 1), (0, 2), (1, 1)]
    layers = json.loads(presets.write_alone(preset, tmp_path / "y.wsp", 0, 2).read_text())["layers"]
    assert {k: v for k, v in layers[0]["params"].items() if k.endswith("_level")} == {
        "osc1_level": 0.0, "osc2_level": 0.4, "osc3_level": 0.0, "sub_level": 0.0}
    assert [layer["params"].get("layer_on") for layer in layers] == [None, 0.0, 0.0]
    # Its own detune is what is asked; a chord or a vibrato would be read into it.
    assert [layers[0]["params"][k] for k in ("osc2_detune", "osc2_uni_detune", "chord_on", "lfo2_depth")] == [-7.0, 12.0, 0.0, 0.0]


def _times_tool(monkeypatch, share):
    """Stands in for the tool: `new` writes the values it was given, `render` noise that falls 60 dB in
    `share` of the time they say."""
    import json
    import soundfile as sf
    from audio_ears.core import ringing

    def run(args, **_):
        if args[1] == "new":
            params = {k: float(v) for k, v in (a.split("=") for a in args[2:] if "=" in a)}
            open(args[args.index("--out") + 1], "w").write(json.dumps({"layers": [{"params": params}]}))
            return
        params = json.load(open(args[2]))["layers"][0]["params"]
        layer = {**{n: d for n, (_, d) in ringing.PARAMS.items()}, **params}
        t60 = share * (ringing.reverb_t60_s(layer) + ringing.delay_t60_s(layer))
        sr, tail = 44100, float(args[args.index("--tail") + 1])
        t = np.arange(int((presets.NOTE[3] + tail) * sr)) / sr
        x = np.random.default_rng(1).standard_normal(len(t)) * 0.1 * np.where(
            t < presets.NOTE[3], 1.0, 10 ** (-3 * np.maximum(0.0, t - presets.NOTE[3]) / t60))
        sf.write(args[args.index("--out") + 1], np.stack([x, x], axis=1), sr, subtype="FLOAT")
    monkeypatch.setattr("subprocess.run", run)


def test_the_times_are_held_against_what_the_engine_renders(tmp_path, monkeypatch):
    import pytest
    _times_tool(monkeypatch, 1.0)
    got = presets.check_the_times("tool", tmp_path)
    assert set(got) == {"reverb", "delay"}
    for said, fell in got.values():
        assert abs(fell / said - 1) < presets.TIMES_WITHIN
    # An engine whose reverb rings on for longer than the formula says.
    _times_tool(monkeypatch, 1.25)
    with pytest.raises(RuntimeError, match="the reverb falls 60 dB in"):
        presets.check_the_times("tool", tmp_path)


def _full_take(env, rate=44100):
    """The full chord's take: a 220 Hz tone shaped by env(t) while the keys are held."""
    _, _, on, off, length = presets.FULL
    t = np.arange(int(length * rate)) / rate
    x = np.where((t >= on) & (t < off), env(t) * np.sin(2 * np.pi * 220 * t), 0.0)
    return np.stack([x, x], axis=1)


def own_score(material, own, loaded=True, rate=44100):
    takes = {("full", presets.MATERIAL): material, ("full", presets.OWN): own}
    return judge("x:7-OwnOutput", "plugin", presets.own_output_readings(takes, rate, loaded))


def test_an_own_output_that_plays_as_the_material_scores_ten():
    take = _full_take(lambda t: 0.3 + 0 * t)
    assert own_score(take, take.copy())["objective_score"] == 10


def test_a_slow_attack_rises_in_both_takes_and_is_no_finding():
    # A pad that swells while held: the own output swells as the material does.
    swell = _full_take(lambda t: np.minimum(0.4, 0.02 + 0.2 * t))
    result = own_score(swell, swell * 0.8)
    assert result["objective_score"] >= 9, result


def test_an_own_output_that_feeds_back_fails_even_below_full_scale():
    # Counter-proof: +6 dB every 0.15 s from 0.001, as init-spectral rose,
    # cut at 0.5: no true peak above -1 dBTP, the growth alone fails it.
    material = _full_take(lambda t: 0.2 + 0 * t)
    own = _full_take(lambda t: np.minimum(0.5, 0.001 * 2 ** ((t - 0.1) / 0.15)))
    result = own_score(material, own)
    assert not result["passed"], result
    assert "growth" in result["detail"], result["detail"]


def test_an_own_output_above_minus_one_dbtp_fails():
    material = _full_take(lambda t: 0.2 + 0 * t)
    own = _full_take(lambda t: 1.0 + 0 * t)
    result = own_score(material, own)
    assert not result["passed"], result
    assert "true peak" in result["detail"], result["detail"]


def test_an_own_output_the_plugin_did_not_load_fails():
    take = _full_take(lambda t: 0.3 + 0 * t)
    assert not own_score(take, take.copy(), loaded=False)["passed"]


def test_four_layers_that_feed_back_fail_by_their_growth_alone():
    # Four layers alike may sum above full scale; only their growth is read there.
    steady = _full_take(lambda t: 0.9 + 0 * t) * 4
    rising = _full_take(lambda t: np.minimum(3.6, 0.01 * 2 ** ((t - 0.1) / 0.15)))
    fine = _full_take(lambda t: 0.2 + 0 * t)
    ok = {("full", presets.MATERIAL): fine, ("full", presets.OWN): fine.copy(),
          ("layers", presets.MATERIAL): steady, ("layers", presets.OWN): steady.copy()}
    assert judge("x", "plugin", presets.own_output_readings(ok, 44100, True))["objective_score"] == 10
    bad = dict(ok); bad[("layers", presets.OWN)] = rising
    result = judge("x", "plugin", presets.own_output_readings(bad, 44100, True))
    assert not result["passed"] and "four layers" in result["detail"], result["detail"]


def test_the_four_layer_file_holds_layer_a_on_every_layer(tmp_path):
    import json
    src = tmp_path / "p.wsp"
    src.write_text(json.dumps({"worldsynth_preset": 2, "layers": [{"params": {"osc1_engine": 9, "layer_on": 1}, "wt_user": [1]}, {}, {}, {}]}))
    presets.four_layers(src, tmp_path / "four.wsp")
    doc = json.loads((tmp_path / "four.wsp").read_text())
    assert len(doc["layers"]) == 4
    assert all(l["params"]["osc1_engine"] == 9 and l["params"]["layer_on"] == 1 and l["wt_user"] == [1] for l in doc["layers"])


class _Engine:
    """Stands in for the engine at the other end of real connections, which the suite reads with its own `ws_recv`: every
    client hears `preset_current` before the one that asked has its answer."""

    def __init__(self, says):
        self.says, self.ends = says, {}

    @staticmethod
    def frame(message: dict) -> bytes:
        body = json.dumps(message).encode()
        return b"\x81" + (bytes([len(body)]) if len(body) < 126 else b"\x7e" + struct.pack(">H", len(body))) + body

    def ws_connect(self):
        ours, its = socket.socketpair()
        self.ends[ours] = its
        # A plugin's window is told at once what was loaded before it came.
        its.sendall(self.frame({"type": "preset_current", "name": "sample/before.wsp", "issues": 1, "missing_samples": [{"name": "old.wav"}]}))
        return ours

    def ws_send_text(self, s, text):
        ref = json.loads(text)["id_str"]
        for ours, its in self.ends.items():
            if self.says is not None and ours.fileno() >= 0:
                its.sendall(self.frame({"type": "preset_current", "name": ref, **self.says}))
        self.ends[s].sendall(self.frame({"ok": True, "action": "preset_loaded", "name": ref}))


@pytest.mark.parametrize("through_the_window", [False, True])
def test_a_preset_whose_recording_is_not_there_is_not_judged(monkeypatch, through_the_window):
    from audio_ears.core import ws
    ref = "sample/keys.wsp"
    rig = None
    if through_the_window:
        adapter = type("Adapter", (), {"_ui_active": lambda self: True, "flush_ui": lambda self: None, "client": None})()
        rig = type("Rig", (), {"adapter": adapter})()
        monkeypatch.setattr(presets, "_load_through_ui", lambda _client, ref: presets._ask({"cmd": "preset_load", "id_str": ref}, ("preset_loaded",)))

    def engine(says):
        one = _Engine(says)
        for name in ("ws_connect", "ws_send_text"):
            monkeypatch.setattr(ws, name, getattr(one, name))
    for whole in ({"issues": 0}, {"issues": 1}):  # a value that was clamped is no recording that is missing
        engine(whole)
        presets.load(ref, rig)
    engine({"issues": 2, "missing_samples": [{"layer": 0, "osc": 1, "name": "felt.wav"}]})
    with pytest.raises(RuntimeError, match="sample/keys.wsp: the bank has no recording felt.wav"):
        presets.load(ref, rig)
    engine(None)
    monkeypatch.setattr(presets._told_of, "__defaults__", (0.05,))
    with pytest.raises(RuntimeError, match="did not say"):
        presets.load(ref, rig)
