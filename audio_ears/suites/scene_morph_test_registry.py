"""WP-193 Scene Morph Single-Test Registry.

Parallel registry to audio_ears/suites/advanced_test_registry.py. Keeps scene
morph tests routable via `python3 -m audio_ears_appliance --test SCN1-...`
without merging into the standard CAPTURE_REGISTRY (see plan: no side-effects
on existing single_test routes).
"""
from dataclasses import dataclass


@dataclass(frozen=True)
class SceneMorphTestSpec:
    """Spec for one SCN* test. Analysis logic lives in scene_morph.py."""

    name: str
    description: str
    scoring: str


CAPTURE_REGISTRY: dict[str, SceneMorphTestSpec] = {
    "SCN1-MorphClickFree": SceneMorphTestSpec(
        name="SCN1-MorphClickFree",
        description=(
            "4 scenes save with varied osc1_level/detune. Morph enable=1, "
            "note C4, sweep morph_x 0→1 over 2 s. Analyze engine capture and "
            "UR22 loopback for audible clicks (3-layer detect_clicks)."
        ),
        scoring=(
            "Binary: engine_clicks=0 AND ur22_clicks==0 (or UR22 absent) → 10. "
            "Any click → 0. No tolerance."
        ),
    ),
    "SCN2-BilinearSpectrum": SceneMorphTestSpec(
        name="SCN2-BilinearSpectrum",
        description=(
            "4 scenes with detune + warp differences. Record each corner at "
            "pure (0/1, 0/1); record a middle at (0.6, 0.7). Compare pitch and "
            "partials of each with what its scene says."
        ),
        scoring=(
            "4 for a sound in every recording, 3 for four corners within 1 cent of "
            "their detune and 2 dB between warp and no warp, 3 for a middle within "
            "1 cent and 0.5 dB a partial of the same sound set without a morph. "
            "All three to pass."
        ),
    ),
    "SCN3-DiscreteHysteresis": SceneMorphTestSpec(
        name="SCN3-DiscreteHysteresis",
        description=(
            "4 scenes with distinct osc1_engine values (subtractive / FM / "
            "wavetable / formant). Sweep x=0→1 along y=0 and detect the engine "
            "switch-point by largest spectral centroid jump. Then chatter test "
            "oscillates x=0.48 ↔ 0.52 for 0.7 s inside the deadband — no centroid "
            "jumps > 200 Hz are allowed (hysteresis must hold)."
        ),
        scoring=(
            "Two binary sub-scores. Sweep ok = switch_time_s within ±0.25 s of "
            "plan-predicted t = 0.3 + 0.55·sweep_dur. Chatter ok = 0 jumps. "
            "Both pass → 10. Only one passes → 5. Neither → 0."
        ),
    ),
}


def list_available_tests() -> list[str]:
    """Return sorted SCN* test names for CLI --list-tests output."""
    return sorted(CAPTURE_REGISTRY.keys())
