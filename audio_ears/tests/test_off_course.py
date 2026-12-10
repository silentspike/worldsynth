"""A step of one hundredth of the peak is found in a held note, whatever edges and steady movement the note has."""
import numpy as np
import pytest

from audio_ears.analyzers.off_course import off_course, own_pitch

SR = 48000
C4 = 261.6256
T = np.arange(3 * SR) / SR
WAY = np.clip((T - 0.2) / 2.6, 0.0, 1.0)


def partials(f0, amplitude, phase=lambda k: 0.0, top=21000.0):
    return sum(amplitude(k) * np.sin(2 * np.pi * k * f0 * T + phase(k)) for k in range(1, int(top / f0) + 1))


def saw(f0):
    return partials(f0, lambda k: 1.0 / k)


def pulse(f0, width):
    return saw(f0) - partials(f0, lambda k: 1.0 / k, lambda k: -2 * np.pi * k * width)


NOTES = {
    "saw": lambda f: saw(f), "square": lambda f: pulse(f, 0.5),
    "level moved": lambda f: saw(f) * (0.1 + 0.9 * WAY), "width moved": lambda f: pulse(f, 0.1 + 0.8 * WAY),
    "10 cent beside": lambda f: saw(f) + saw(f * 2 ** (10 / 1200)), "30 cent beside": lambda f: saw(f) + saw(f * 2 ** (30 / 1200)),
}


def jump(x, at_s, share=0.01):
    x, at = x.copy(), int(at_s * SR)
    x[at:at + 400] += share * np.max(np.abs(x)) * np.exp(-np.arange(400) / 40.0)
    return x


@pytest.mark.parametrize("f0", [C4 / 2, C4, 2 * C4])
@pytest.mark.parametrize("note", NOTES)
def test_a_note_alone_reads_less_than_half_of_what_a_step_does(note, f0):
    x = NOTES[note](f0)
    alone = off_course(x, SR, f0 * 1.0003)["worst"]
    stepped = [off_course(jump(x, at_s), SR, f0 * 1.0003) for at_s in (0.61, 1.1003, 1.5507, 1.9, 2.333)]
    assert alone <= 0.005
    assert min(found["worst"] for found in stepped) >= 0.007
    assert all(abs(found["at_s"] - at_s) < 0.01 + 2 / f0 for found, at_s in zip(stepped, (0.61, 1.1003, 1.5507, 1.9, 2.333)))


def test_a_larger_step_reads_larger():
    x = saw(C4)
    small, large = (off_course(jump(x, 1.1003, share), SR, C4)["worst"] for share in (0.02, 0.2))
    assert 7.0 < large / small < 13.0


def test_the_pitch_is_found_beside_the_guess():
    assert own_pitch(saw(C4 * 1.002), SR, C4) == pytest.approx(C4 * 1.002, rel=1e-5)


def test_nothing_is_not_a_clean_note():
    assert off_course(np.zeros(SR), SR, C4)["worst"] == float("inf")


@pytest.mark.parametrize("take", ["osc_perf_cpu", "osc_perf_quality_ultra", "osc_quantize_click"])
def test_the_takes_of_one_held_note_are_red_at_a_step_of_one_percent(take):
    from audio_ears.suites.osc_analyzers import get_osc_analyzer_for_group
    from audio_ears.suites.osc_test_registry import RECORDINGS
    from audio_ears.suites.oscillators import _build_context
    analyzer, context = get_osc_analyzer_for_group(RECORDINGS[take].group), _build_context(take)
    x = 0.2 * saw(context["held_hz"])
    alone = analyzer.analyze(x, SR, **context)
    stepped = analyzer.analyze(jump(x, 1.5507), SR, **context)
    assert analyzer.score(alone) == 10, alone["detail"]
    assert analyzer.score(stepped) <= 8 and "at 1.55" in stepped["detail"], stepped["detail"]


def test_sixteen_notes_are_not_asked_for_a_middle_they_do_not_have():
    from audio_ears.suites.oscillators import _build_context
    assert "held_hz" not in _build_context("osc_perf_16voice") and "held_hz" not in _build_context("osc_perf_denormal")
