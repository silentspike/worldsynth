"""The rig that renders the takes of a suite through the plugin (audio_ears/core/offline.py), on a stand-in for the plugin."""
import numpy as np
import pytest

from audio_ears.core import capture
from audio_ears.core.offline import OUTPUT_STAGE, OfflineRig, run_offline
from audio_ears.core.checks import Check
from audio_ears.core.reading import at_most
from audio_ears.suites import quality_tiers


class Library:
    """Notes down what each instance is asked for; its take is the key as a constant, from the onset on."""

    def __init__(self, *_):
        self.asked = []

    def __enter__(self):
        return self

    def __exit__(self, *_):
        pass

    def build_info(self):
        return {"commit": "abc"}

    def plugin(self):
        library = self

        class Plugin:
            __enter__, __exit__ = lambda self: self, lambda self, *_: None

            def activate(self, rate):
                self.rate = rate

            def render(self, notes, seconds, velocity, params):
                library.asked.append((notes, seconds, velocity, dict(params), id(self)))
                take = np.zeros((int(seconds * self.rate), 2))
                for note, on, off in notes:
                    take[int(on * self.rate):int(off * self.rate)] = note / 1000.0
                return take
        return Plugin()


@pytest.fixture
def wav(tmp_path, monkeypatch):
    monkeypatch.setattr(capture, "WAV_DIR", tmp_path)
    return tmp_path


def test_a_take_has_the_values_set_before_it_and_its_note_at_its_time(wav):
    library = Library()
    rig = OfflineRig(library)
    rig.set(10, 1)
    quality_tiers.hold(rig, "held", 1.0, 96)
    rig.set(10, 2)
    quality_tiers.hold(rig, "again", 1.0, 24)
    (notes, seconds, velocity, values, _), (_, _, _, later, _) = library.asked
    assert notes == [(96, quality_tiers.LEAD_S, seconds + 1.0)] and velocity == 1.0
    assert seconds == pytest.approx(quality_tiers.LEAD_S + quality_tiers.SETTLE_S + 1.0 + quality_tiers.TAIL_S)
    assert values == {OUTPUT_STAGE: 1.0, 10: 1.0} and later[10] == 2.0
    left, right, sr = capture.load_capture(wav / "held.f32raw")
    at = int(quality_tiers.LEAD_S * sr)
    assert left[at - 1] == 0.0 and left[at] == right[at] == pytest.approx(0.096)


def test_a_reset_forgets_the_values(wav):
    rig = OfflineRig(Library())
    rig.set(10, 1)
    rig.reset()
    assert rig.values == {OUTPUT_STAGE: 1.0}


def test_what_it_cannot_render_is_refused_and_not_played_otherwise(wav):
    rig = OfflineRig(Library())
    with pytest.raises(ValueError, match="moves in a take"):
        rig.record("moved", 1.0, lambda _started: rig.set(10, 1))
    with pytest.raises(ValueError, match="one velocity"):
        rig.record("two", 1.0, lambda _started: (rig.note_on(60, 100), rig.note_on(64, 20)))
    with pytest.raises(ValueError, match="outside a take"):
        rig.note_on(60)
    assert not list(wav.iterdir())


def test_the_checks_are_played_and_judged_each_from_a_reset(wav, monkeypatch, capsys):
    from audio_ears.core import clap_host
    library = Library()
    monkeypatch.setattr(clap_host, "Library", lambda _path: library)

    def play(name, note):
        def go(rig):
            rig.set(20, note)
            quality_tiers.hold(rig, name, 0.1, note)
        return go

    def level(name):
        return lambda takes: [at_most("level", float(np.max(takes.mono(name)[0])), nine=0.07, ten=0.065, unit="", where="x")]

    checks = [Check("1-Low", "quality", play("low", 60), level("low"), ("low",)), Check("2-High", "quality", play("high", 90), level("high"), ("high",))]
    low, high = run_offline("x.clap", checks, lambda rig: rig.set(5, 7))
    assert low["passed"] and not high["passed"]
    assert [asked[3] for asked in library.asked] == [{OUTPUT_STAGE: 1.0, 5: 7.0, 20: 60.0}, {OUTPUT_STAGE: 1.0, 5: 7.0, 20: 90.0}]
    assert [result["name"] for result in run_offline("x.clap", checks, None, {"2-High"})] == ["2-High"]
    assert "2-High: " in capsys.readouterr().out
