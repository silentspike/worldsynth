"""The genetic engine's test tells its genome from the sounds it would play if something were lost."""
from __future__ import annotations

import dataclasses

import numpy as np
import pytest

from audio_ears.core.genome_model import PARTIALS, Genome, amplitudes, tone
from audio_ears.core.levels import at_voice_level
from audio_ears.suites.advanced_analyzers import analyze_advanced_recording
from audio_ears.suites.advanced_test_registry import RECORDINGS

SR = 48000
SPEC = RECORDINGS["ae_genetic_partials"]
C4 = SPEC.analysis["expected_hz"]
PEAK = 10.0 ** (at_voice_level(-12.0) / 20.0)


def judged(signal: np.ndarray) -> dict:
    return analyze_advanced_recording(SPEC.name, signal, SR, SPEC.group, analysis=dict(SPEC.analysis))


def played(genome: Genome = Genome(), f0: float = C4) -> np.ndarray:
    """A recording: the tone with a hiss 70 dB under it, as a loopback has one."""
    hiss = np.random.default_rng(1).normal(0.0, 10.0 ** (-70.0 / 20.0), int(1.0 * SR))
    return PEAK * (tone(f0, SR, 1.0, genome) + hiss)


def test_the_genome_a_layer_starts_with_passes():
    got = judged(played())
    assert got["score"] == 9, got["detail"]
    assert got["partial_apart_db"] < 0.1


def test_the_rule_by_hand():
    levels = amplitudes()
    # The even partials at 0.7, the hump of 9 dB at 2^2.5 = 5.66 and 1/n.
    assert levels[0] == pytest.approx(1.0, rel=1e-6)
    assert levels[1] == pytest.approx(0.5 * 0.7, rel=1e-3)
    d = (np.log2(6) - 2.5) * 3.0
    assert levels[5] == pytest.approx(0.7 / 6.0 * 10.0 ** (9.0 * np.exp(-0.5 * d * d) / 20.0), rel=1e-6)
    assert levels[31] == pytest.approx(0.7 / 32.0, rel=1e-3)


@pytest.mark.parametrize("wrong", [
    pytest.param(dataclasses.replace(Genome(), odd_even=0.0, peak=0.0), id="a saw instead of the genome"),
    pytest.param(dataclasses.replace(Genome(), peak=0.0), id="the hump lost"),
    pytest.param(dataclasses.replace(Genome(), odd_even=0.0), id="the even partials not lowered"),
    pytest.param(dataclasses.replace(Genome(), formant=0.0), id="the hump at the fundamental"),
    pytest.param(dataclasses.replace(Genome(), tilt=0.2), id="tilted"),
    pytest.param(dataclasses.replace(Genome(), partials=(1.0,) + (0.0,) * (PARTIALS - 1)), id="a sine"),
])
def test_another_sound_fails(wrong: Genome):
    got = judged(played(wrong))
    assert got["score"] == 3, got["detail"]


@pytest.mark.parametrize("f0", [C4 / 2.0, C4 * 2.0, C4 * 2.0 ** (1.0 / 12.0)])
def test_another_note_fails(f0: float):
    assert judged(played(f0=f0))["score"] == 3


@pytest.mark.parametrize("hz", [400.0, 33.0 * C4, 100.0])
def test_a_tone_beside_the_partials_fails(hz: float):
    """The partials are as they should be, and something else sounds with them, 55 dB under the loudest."""
    signal = played()
    loudest = PEAK * np.max(amplitudes()) / np.max(np.abs(sum(
        a * np.sin(2.0 * np.pi * n * C4 * np.arange(SR) / SR) for n, a in enumerate(amplitudes(), 1))))
    got = judged(signal + loudest * 10.0 ** (-55.0 / 20.0) * np.sin(2.0 * np.pi * hz * np.arange(SR) / SR))
    assert got["partial_apart_db"] < 0.5
    assert got["score"] == 3, got["detail"]
    assert got["beside_db"] == pytest.approx(-55.0, abs=1.5)


def test_silence_fails():
    assert judged(np.zeros(SR))["score"] == 3
