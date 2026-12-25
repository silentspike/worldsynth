"""Advanced Engine Test Registry (WP-191).

This registry defines atomic recordings and aggregate groups for engines that
are selected through the oscillator engine parameter but are not VA/WT/FM core
quality groups. The suite intentionally lives outside O1-O30 so oscillator
quality scoring keeps its existing semantics.
"""
from dataclasses import dataclass

from ..core.levels import LOOP_SILENT_DB


@dataclass(frozen=True)
class AdvancedRecordingSpec:
    """One atomic advanced-engine recording."""

    name: str
    group: str
    setup: dict
    note: int | list[int] = 60
    dur: float = 1.5
    pre_roll_s: float = 0.8
    expected_dur_s: float = 4.0
    description: str = ""
    scoring: str = ""
    analysis: dict | None = None
    role: str = "test"


@dataclass(frozen=True)
class AdvancedAggregateSpec:
    """Group score computed from one or more advanced-engine recordings."""

    name: str
    gate: str
    recordings: list[str]
    description: str = ""
    method: str = ""
    informational: bool = False


ENGINE_PHYSICAL = 10
ENGINE_PHASE_DISTORTION = 11
ENGINE_FORMANT = 12
ENGINE_GRANULAR = 8
ENGINE_SPECTRAL = 9
ENGINE_NEURAL = 14
ENGINE_GENETIC = 15

NOTE_C3 = 48
NOTE_C4 = 60
NOTE_C5 = 72
NOTE_A4 = 69

FREQ_C3 = 130.81
FREQ_C4 = 261.63
FREQ_C5 = 523.25
# Tuning tolerance of the plucked-string voice. The loop is tuned between
# samples (measured 0.03 cent in the engine tests); 3 cents leave room for the
# estimate on a short, decaying capture and are far below the 14 cents the
# voice was off at C5 before. The limit used to be 80 cents.
PHYSICAL_MAX_CENTS = 3.0
FREQ_A4 = 440.0

RECORDINGS: dict[str, AdvancedRecordingSpec] = {}
AGGREGATES: dict[str, AdvancedAggregateSpec] = {}


BASE_SETUP = {
    "osc1_level": 0.25,
    "osc1_detune": 0.0,
    "osc1_octave": 0.0,
    "osc1_pan": 0.0,
    "osc2_level": 0.0,
    "osc3_level": 0.0,
    "sub_level": 0.0,
    "filter_type": 0,
    "filter_cutoff": 20000,
    "filter_resonance": 0.0,
    "filter_drive": 0.0,
    "env_attack": 0.005,
    "env_decay": 0.1,
    "env_sustain": 1.0,
    "env_release": 0.05,
    "master_volume": 0.8,
    # Advanced-engine measurements must stay deterministic across atomics.
    "live_source_capture_enable": 0.0,
}


def _setup(engine: int, **params) -> dict:
    setup = {"osc1_engine": engine}
    setup.update(BASE_SETUP)
    setup.update(params)
    return setup


PHYSICAL_SAFE_SETUP = _setup(ENGINE_PHYSICAL, osc1_level=1.0, master_volume=1.0)
GRANULAR_TEST_SETUP = _setup(ENGINE_GRANULAR, osc1_level=1.0, master_volume=1.0)


def _reg(
    name: str,
    group: str,
    setup: dict,
    *,
    note: int | list[int] = NOTE_C4,
    dur: float = 1.5,
    pre: float = 0.8,
    est: float = 4.0,
    desc: str = "",
    scoring: str = "",
    analysis: dict | None = None,
    role: str = "test",
) -> None:
    RECORDINGS[name] = AdvancedRecordingSpec(
        name=name,
        group=group,
        setup=setup,
        note=note,
        dur=dur,
        pre_roll_s=pre,
        expected_dur_s=est,
        description=desc,
        scoring=scoring,
        analysis=analysis,
        role=role,
    )


def _agg(
    name: str,
    gate: str,
    recordings: list[str],
    *,
    desc: str = "",
    method: str = "",
    info: bool = False,
) -> None:
    AGGREGATES[name] = AdvancedAggregateSpec(
        name=name,
        gate=gate,
        recordings=recordings,
        description=desc,
        method=method,
        informational=info,
    )


def expand_test_filter(test_filter: set[str] | None) -> set[str]:
    """Expand group IDs to atomic recording names."""
    if not test_filter:
        return set(RECORDINGS.keys())

    from .test_names import recordings_of
    found = recordings_of("advanced_engines", test_filter)
    # What a take is compared with is recorded with it: without it the take is not measured.
    return found | {other for name in found if (other := reference_of(name)) is not None}


def reference_of(name: str) -> str | None:
    """The recording this one is compared with."""
    return (RECORDINGS[name].analysis or {}).get("reference")


def get_result_recording_map() -> dict[str, list[str]]:
    """Map aggregate result names to atomic recordings for UI/UR22 scoring."""
    return {name: list(spec.recordings) for name, spec in AGGREGATES.items()}


def list_available_tests() -> list[str]:
    """Return group and atomic test names for CLI/listing tools."""
    return sorted([*AGGREGATES.keys(), *RECORDINGS.keys()])


# ══════════════════════════════════════════════════════════════
# AE1: Physical / Karplus-Strong
# ══════════════════════════════════════════════════════════════

_reg(
    "ae_physical_pitch_c4",
    "AE1-Physical",
    PHYSICAL_SAFE_SETUP,
    note=NOTE_C4,
    dur=1.4,
    pre=0.03,
    desc="Physical/Karplus signal pitch at C4",
    scoring="Finite signal, RMS > -60dBFS, estimated pitch close to C4",
    analysis={"kind": "pitch", "expected_hz": FREQ_C4, "max_cents": PHYSICAL_MAX_CENTS},
)

_reg(
    "ae_physical_pitch_c5",
    "AE1-Physical",
    PHYSICAL_SAFE_SETUP,
    note=NOTE_C5,
    dur=1.4,
    pre=0.03,
    desc="Physical/Karplus signal pitch at C5",
    scoring="Finite signal, RMS > -60dBFS, estimated pitch close to C5",
    analysis={"kind": "pitch", "expected_hz": FREQ_C5, "max_cents": PHYSICAL_MAX_CENTS},
)

_reg(
    "ae_physical_decay",
    "AE1-Physical",
    PHYSICAL_SAFE_SETUP,
    note=NOTE_C4,
    dur=2.2,
    pre=0.03,
    est=5.0,
    desc="Physical/Karplus damping produces a decaying tone",
    scoring="Finite signal with measurable RMS decay from early to late window",
    analysis={"kind": "decay", "min_drop_db": 6.0},
)

_agg(
    "AE1-Physical",
    "hard",
    ["ae_physical_pitch_c4", "ae_physical_pitch_c5", "ae_physical_decay"],
    desc="Physical/Karplus runtime reachability, pitch response and damping/decay",
    method="RMS health, FFT pitch estimate, early/late RMS decay",
)


# ══════════════════════════════════════════════════════════════
# AE2: Phase Distortion
# ══════════════════════════════════════════════════════════════

_reg(
    "ae_pd_reference",
    "AE2-PhaseDist",
    _setup(ENGINE_PHASE_DISTORTION),
    note=NOTE_C4,
    dur=1.5,
    desc="Phase Distortion baseline for external-warp bypass comparison",
    analysis={"kind": "health"},
    role="baseline",
)

_reg(
    "ae_pd_signal",
    "AE2-PhaseDist",
    _setup(ENGINE_PHASE_DISTORTION),
    note=NOTE_C4,
    dur=1.5,
    desc="Phase Distortion produces stable signal",
    scoring="Finite signal, RMS > -60dBFS, no clip",
    analysis={"kind": "health"},
)

_reg(
    "ae_pd_character",
    "AE2-PhaseDist",
    _setup(ENGINE_PHASE_DISTORTION),
    note=NOTE_A4,
    dur=1.5,
    desc="Phase Distortion has non-sine spectral character",
    scoring="Finite signal with harmonic content above the fundamental",
    analysis={"kind": "harmonic_character", "min_centroid_hz": 500.0},
)

_reg(
    "ae_pd_warp_bypass",
    "AE2-PhaseDist",
    _setup(
        ENGINE_PHASE_DISTORTION,
        osc1_warp1_mode=7,
        osc1_warp1_amount=0.8,
        osc1_warp2_mode=1,
        osc1_warp2_amount=0.8,
    ),
    note=NOTE_C4,
    dur=1.5,
    desc="External warp slots do not double-process Phase Distortion engine",
    scoring="Spectral correlation against PD reference remains high",
    # The same sound, and not 1: the two takes begin at other places of their period, which alone gives 0.996 to 1. A
    # warp of 0.1 gives 0.957.
    analysis={"kind": "compare", "reference": "ae_pd_reference", "min_corr": 0.99},
)

_agg(
    "AE2-PhaseDist",
    "quality",
    ["ae_pd_reference", "ae_pd_signal", "ae_pd_character", "ae_pd_warp_bypass"],
    desc="Phase Distortion signal, spectral character and external-warp bypass",
    method="RMS health, spectral centroid, reference correlation",
)


# ══════════════════════════════════════════════════════════════
# AE3: Formant Engine
# ══════════════════════════════════════════════════════════════

_reg(
    "ae_formant_signal",
    "AE3-Formant",
    _setup(ENGINE_FORMANT),
    note=NOTE_C4,
    dur=1.5,
    desc="Formant engine produces stable signal",
    scoring="Finite signal, RMS > -60dBFS, no clip",
    analysis={"kind": "health"},
)

_reg(
    "ae_formant_peaks",
    "AE3-Formant",
    _setup(ENGINE_FORMANT),
    note=NOTE_A4,
    dur=1.5,
    desc="Formant engine exposes multiple prominent spectral peaks",
    scoring="At least two stable formant-like peaks in the speech band",
    analysis={"kind": "formant_peaks", "min_peaks": 2},
)

_reg(
    "ae_formant_stability",
    "AE3-Formant",
    _setup(ENGINE_FORMANT, osc1_level=0.18),
    note=NOTE_C3,
    dur=2.0,
    est=5.0,
    desc="Formant engine remains stable over a sustained note",
    scoring="No NaN/Inf/clip and no dropout over a sustained capture",
    analysis={"kind": "stability", "min_rms_db": -60.0},
)

_agg(
    "AE3-Formant",
    "quality",
    ["ae_formant_signal", "ae_formant_peaks", "ae_formant_stability"],
    desc="Formant runtime reachability, spectral peaks and sustained stability",
    method="RMS health, spectral-peak count, long-note stability",
)


# ══════════════════════════════════════════════════════════════
# AE4: Granular Engine
# ══════════════════════════════════════════════════════════════

_reg(
    "ae_granular_reference",
    "AE4-Granular",
    dict(GRANULAR_TEST_SETUP, gran_density=35.0, gran_size=0.05, gran_scatter=0.0, gran_pitch_rand=0.0),
    note=NOTE_C4,
    dur=1.8,
    est=5.0,
    desc="Granular baseline for density/size/scatter comparisons",
    analysis={"kind": "health"},
    role="baseline",
)

_reg(
    "ae_granular_density",
    "AE4-Granular",
    dict(GRANULAR_TEST_SETUP, gran_density=65.0, gran_size=0.05, gran_scatter=0.0, gran_pitch_rand=0.0),
    note=NOTE_C4,
    dur=1.8,
    est=5.0,
    desc="Granular density parameter has audible/measurable effect",
    scoring="Spectral/RMS difference from granular reference exceeds threshold",
    analysis={"kind": "compare", "reference": "ae_granular_reference", "min_diff_db": 1.0},
)

_reg(
    "ae_granular_size_reference",
    "AE4-Granular",
    dict(GRANULAR_TEST_SETUP, gran_density=65.0, gran_size=0.05, gran_scatter=0.0, gran_pitch_rand=0.0),
    note=NOTE_C4,
    dur=1.8,
    est=5.0,
    desc="Granular baseline for the grain-size comparison",
    analysis={"kind": "health"},
    role="baseline",
)

_reg(
    "ae_granular_size",
    "AE4-Granular",
    dict(GRANULAR_TEST_SETUP, gran_density=65.0, gran_size=0.14, gran_scatter=0.0, gran_pitch_rand=0.0),
    note=NOTE_C4,
    dur=1.8,
    est=5.0,
    desc="Granular grain-size parameter has audible/measurable effect",
    scoring="Envelope/spectral difference from granular reference exceeds threshold",
    analysis={"kind": "compare", "reference": "ae_granular_size_reference", "min_diff_db": 0.75},
)

_reg(
    "ae_granular_scatter",
    "AE4-Granular",
    dict(GRANULAR_TEST_SETUP, gran_density=35.0, gran_size=0.05, gran_scatter=0.9, gran_pitch_rand=0.35),
    note=NOTE_C4,
    dur=1.8,
    est=5.0,
    desc="Granular scatter/pitch-random parameters alter texture",
    scoring="Spectral/RMS difference from granular reference exceeds threshold",
    analysis={"kind": "compare", "reference": "ae_granular_reference", "min_diff_db": 1.0},
)

_agg(
    "AE4-Granular",
    "quality",
    [
        "ae_granular_reference",
        "ae_granular_density",
        "ae_granular_size_reference",
        "ae_granular_size",
        "ae_granular_scatter",
    ],
    desc="Granular density, size and scatter parameter reachability",
    method="Reference comparison using RMS and spectral correlation",
)


# ══════════════════════════════════════════════════════════════
# AE5: Spectral Engine
# ══════════════════════════════════════════════════════════════

_reg(
    "ae_spectral_reference",
    "AE5-Spectral",
    _setup(ENGINE_SPECTRAL, spec_freeze=0.0, spec_blur=0.0, spec_shift=0.0),
    note=NOTE_C4,
    dur=1.8,
    est=5.0,
    desc="Spectral baseline for freeze/blur/shift comparisons",
    analysis={"kind": "health"},
    role="baseline",
)

# With the capture off the place the engine reads at stands still and so does the sound, freeze or not. On, as a patch
# has it, the engine alone in its layer goes through its built-in material, the same for every note.
_reg(
    "ae_spectral_moving",
    "AE5-Spectral",
    _setup(ENGINE_SPECTRAL, spec_freeze=0.0, spec_blur=0.0, spec_shift=0.0, live_source_capture_enable=1.0),
    note=NOTE_C4,
    dur=1.8,
    est=5.0,
    desc="The spectral engine going through its material, for freeze",
    analysis={"kind": "health"},
    role="baseline",
)

_reg(
    "ae_spectral_freeze",
    "AE5-Spectral",
    _setup(ENGINE_SPECTRAL, spec_freeze=1.0, spec_blur=0.0, spec_shift=0.0, live_source_capture_enable=1.0),
    note=NOTE_C4,
    dur=1.8,
    est=5.0,
    desc="Spectral freeze holds one moment of a material that moves",
    scoring="The level stands still with freeze and moves with the material without it",
    analysis={"kind": "freeze", "reference": "ae_spectral_moving", "partials_hz": [110.0, 220.0, 329.63], "min_rms_db": -70.0},
)

_reg(
    "ae_spectral_blur",
    "AE5-Spectral",
    _setup(ENGINE_SPECTRAL, spec_freeze=0.0, spec_blur=0.9, spec_shift=0.0),
    note=NOTE_C4,
    dur=1.8,
    est=5.0,
    desc="Spectral blur parameter alters output",
    scoring="Spectral difference from spectral reference exceeds threshold",
    analysis={"kind": "compare", "reference": "ae_spectral_reference", "min_diff_db": 0.75},
)

_reg(
    "ae_spectral_shift",
    "AE5-Spectral",
    _setup(ENGINE_SPECTRAL, spec_freeze=0.0, spec_blur=0.0, spec_shift=12.0),
    note=NOTE_C4,
    dur=1.8,
    est=5.0,
    desc="Spectral shift parameter alters output",
    scoring="Spectral difference from spectral reference exceeds threshold",
    analysis={"kind": "compare", "reference": "ae_spectral_reference", "min_diff_db": 1.0},
)

_agg(
    "AE5-Spectral",
    "quality",
    ["ae_spectral_reference", "ae_spectral_moving", "ae_spectral_freeze", "ae_spectral_blur", "ae_spectral_shift"],
    desc="Spectral freeze, blur and shift parameter reachability",
    method="Stability plus reference comparison",
)


# ══════════════════════════════════════════════════════════════
# AE6: Neural without a model, AE7: Genetic
# ══════════════════════════════════════════════════════════════

_reg(
    "ae_neural_missing_model_silence",
    "AE6-Neural",
    _setup(ENGINE_NEURAL),
    note=NOTE_C4,
    dur=1.0,
    desc="Neural without configured ONNX model degrades to silence",
    scoring="No VA fallback signal; finite near-silence is expected until a real model path exists",
    analysis={"kind": "expected_silence", "max_rms_db": LOOP_SILENT_DB},
)

_reg(
    "ae_neural_no_va_fallback",
    "AE6-Neural",
    _setup(ENGINE_NEURAL, osc1_warp1_mode=7, osc1_warp1_amount=1.0),
    note=NOTE_C5,
    dur=1.0,
    desc="Neural engine value does not fall through to VA/warp signal",
    scoring="No audible VA fallback signal when Neural has no model",
    analysis={"kind": "expected_silence", "max_rms_db": LOOP_SILENT_DB},
)

_agg(
    "AE6-Neural",
    "digital",
    ["ae_neural_missing_model_silence", "ae_neural_no_va_fallback"],
    desc="Neural no-model policy and no-fake-signal guard",
    method="Expected silence; informational until real ONNX model is configured",
    info=True,
)

_reg(
    "ae_genetic_partials",
    "AE7-Genetic",
    _setup(ENGINE_GENETIC, filter_bypass=1.0),
    note=NOTE_C4,
    dur=1.0,
    desc="Genetic plays the partials of the genome a layer starts with",
    scoring="Every partial the genome holds above -40 dB lies within 0.5 dB of it",
    analysis={"kind": "genome", "expected_hz": FREQ_A4 * 2.0 ** (-9.0 / 12.0)},
)

_agg(
    "AE7-Genetic",
    "quality",
    ["ae_genetic_partials"],
    desc="Genetic plays its genome",
    method="Partial levels against the rule from genes to partials (core/genome_model.py)",
)
