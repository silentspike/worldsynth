"""What the genetic oscillator plays, reckoned without the engine (src/engine/genome.zig).

The genome of a layer is 32 partials and five genes that shape them. Here are the genome a layer starts with and the
rule from genes to partials, written a second time: a recording is held against the sound the rule asks for, so that an
engine that fell back to a saw, or lost one of the genes, is told from one that plays its genome.
"""
from __future__ import annotations

from dataclasses import dataclass, field

import numpy as np

from ..analyzers.objective.partials import KAISER_BETA
from ..analyzers.objective.tones import partial_amplitudes

PARTIALS = 32
# As the preset tool's `genome` command judges a preset (src/presets/genome_check.zig): a partial the genome holds above
# COMPARED_DB of its loudest lies within APART_DB of it. The filter has to be bypassed for that.
COMPARED_DB = -40.0
APART_DB = 0.5
# And what is no partial of the genome stays this far below the loudest one.
ABSENT_DB = -60.0


@dataclass(frozen=True)
class Genome:
    """The genes; as they stand, those a layer starts with (src/engine/param.zig, ParamSnapshot.init_defaults)."""

    partials: tuple[float, ...] = field(default_factory=lambda: tuple(1.0 / n for n in range(1, PARTIALS + 1)))
    tilt: float = 0.0  # -12 to +12 dB an octave
    odd_even: float = -0.3  # below 0 the even partials are lowered, above 0 the odd ones (never the first)
    formant: float = 0.5  # the centre of the hump, 0 to 5 octaves above the fundamental
    peak: float = 0.5  # its height, 0 to +18 dB


def amplitudes(genome: Genome = Genome()) -> np.ndarray:
    """The amplitude of each partial of the first key frame (motion moves the later ones only)."""
    n = np.arange(1, PARTIALS + 1)
    octaves = np.log2(n)
    hump = np.exp(-0.5 * ((octaves - 5.0 * genome.formant) * 3.0) ** 2)
    gain = 10.0 ** ((12.0 * genome.tilt * octaves + 18.0 * genome.peak * hump) / 20.0)
    even = n % 2 == 0
    gain = np.where(even & (genome.odd_even < 0.0), gain * (1.0 + genome.odd_even), gain)
    gain = np.where(~even & (n > 1) & (genome.odd_even > 0.0), gain * (1.0 - genome.odd_even), gain)
    return np.asarray(genome.partials) * gain


def farthest(signal: np.ndarray, sr: int, f0: float, genome: Genome = Genome()) -> tuple[float, int, int]:
    """The partial that lies farthest from the genome: (dB apart, its number, how many were compared).

    Both are taken relative to their loudest partial."""
    target = amplitudes(genome)
    target = 20.0 * np.log10(np.maximum(np.abs(target) / np.max(np.abs(target)), 1e-12))
    heard = partial_amplitudes(signal, sr, f0, top_hz=min(PARTIALS * f0, 0.45 * sr))[:PARTIALS]
    played = 20.0 * np.log10(np.maximum(heard / max(float(np.max(heard)), 1e-12), 1e-12))
    apart = np.where(target[: len(played)] > COMPARED_DB, np.abs(played - target[: len(played)]), 0.0)
    at = int(np.argmax(apart))
    return float(apart[at]), at + 1, int(np.sum(target[: len(played)] > COMPARED_DB))


def loudest_beside(signal: np.ndarray, sr: int, f0: float) -> tuple[float, float]:
    """The loudest line that is none of the 32 partials, 20 Hz to 20 kHz: (dB re the loudest partial, its frequency)."""
    x = np.asarray(signal, dtype=np.float64)
    # Kaiser: side lobes about 150 dB down, the main lobe 7 bins to either side.
    level = np.abs(np.fft.rfft(x * np.kaiser(len(x), KAISER_BETA)))
    hz = np.fft.rfftfreq(len(x), 1.0 / sr)
    nearest = np.clip(np.round(hz / f0), 1, PARTIALS) * f0
    partial = np.abs(hz - nearest) <= 8.0 * sr / len(x)
    beside = np.where(~partial & (hz >= 20.0) & (hz <= min(20000.0, 0.45 * sr)), level, 0.0)
    at = int(np.argmax(beside))
    return float(20.0 * np.log10(max(float(beside[at]), 1e-12) / max(float(np.max(level[partial])), 1e-12))), float(hz[at])


def tone(f0: float, sr: int, seconds: float, genome: Genome = Genome()) -> np.ndarray:
    """A steady tone with the partials of `genome`, peak 1."""
    t = np.arange(int(seconds * sr)) / sr
    levels = amplitudes(genome)
    out = sum(a * np.sin(2.0 * np.pi * n * f0 * t) for n, a in enumerate(levels, 1) if n * f0 < 0.45 * sr)
    return out / np.max(np.abs(out))
