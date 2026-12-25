"""The suites there are, by the name a run asks for them with.

One table for the laptop (`python3 -m audio_ears`) and for the appliance
(`python3 -m audio_ears_appliance`). There were two, one in each start
file, and they had come apart: `taste` was the three patches of the taste
gate on the appliance and the thirty renders of the golden patches on the
laptop, and the laptop did not know `advanced_engines`, `colored_noise`
and `quality_tiers` (#513).

Each entry: the module below `audio_ears` and the function that runs the suite.
"""

SUITE_RUNNERS = {
    "filters": ("suites.filters_v2", "run_filter_suite"),
    # Where every filter type sits and what its drive does (built from checks).
    "filter_core": ("suites.filter_core", "run_filter_core_suite"),
    # The three patches of the taste gate against their approved baselines.
    "taste": ("suites.filters", "run_taste_gate"),
    # Ten patches in three variants each against their baselines.
    "golden": ("suites.golden_runner", "run_golden_patches"),
    "oscillators": ("suites.oscillators", "run_oscillator_suite"),
    "advanced_engines": ("suites.advanced_engines", "run_advanced_engine_suite"),
    "distortion": ("suites.distortion", "run_distortion_suite"),
    "lfo_env": ("suites.lfo_env", "run_lfo_env_suite"),
    "delay": ("suites.delay", "run_delay_suite"),
    "reverb": ("suites.reverb", "run_reverb_suite"),
    "chorus_phaser": ("suites.chorus_flanger_phaser", "run_chorus_phaser_suite"),
    "phaser": ("suites.phaser", "run_phaser_suite"),
    "stereo_width": ("suites.stereo_width", "run_stereo_width_suite"),
    "fx_mix": ("suites.fx_mix", "run_fx_mix_suite"),
    "fx_distortion": ("suites.fx_distortion", "run_fx_distortion_suite"),
    "output_stage": ("suites.output_stage", "run_output_stage_suite"),
    "eq": ("suites.eq", "run_eq_suite"),
    "formant": ("suites.formant", "run_formant_suite"),
    "arp": ("suites.arp", "run_arp_suite"),
    "wt_morph": ("suites.wt_morph", "run_wt_morph_suite"),
    "wheels": ("suites.wheels", "run_wheels_suite"),
    "midi_timing": ("suites.midi_timing", "run_midi_timing_suite"),
    "chord": ("suites.chord", "run_chord_suite"),
    "recorder": ("suites.recorder", "run_recorder_suite"),
    "fx_order": ("suites.fx_order", "run_fx_order_suite"),
    "layers": ("suites.layers", "run_layers_suite"),
    "vocoder_formant": ("suites.vocoder_formant", "run_vocoder_formant_suite"),
    "macro_modmatrix": ("suites.macro_modmatrix", "run_macro_modmatrix_suite"),
    "performance": ("suites.performance", "run_performance_suite"),
    "stress": ("suites.stress", "run_stress_suite"),
    "regression": ("suites.regression", "run_regression_suite"),
    "mix_context": ("suites.mix_context", "run_mix_context_suite"),
    "colored_noise": ("suites.colored_noise", "run_colored_noise_suite"),
    "mod_shapes": ("suites.mod_shapes", "run_mod_shapes_suite"),
    # The vocoder of the effect chain (WP-451): Classic and Clear, the modulator from a file.
    "vocoder": ("suites.vocoder", "run_vocoder_suite"),
    "quality_tiers": ("suites.quality_tiers", "run_quality_tiers_suite"),
    # The alias map the quality meter reads, against the engine.
    "alias_map": ("suites.alias_map", "run_alias_map_suite"),
    "scene_morph": ("suites.scene_morph", "run_scene_morph_suite"),
    # What a voice has of its own (#541): filter and mod envelope, velocity,
    # mono, legato and glide, MPE (built from checks).
    "voice_range": ("suites.voice_range", "run_voice_range_suite"),
    # Each key at the frequency of its scale, root and reference (#535, built from checks).
    "tuning": ("suites.tuning", "run_tuning_suite"),
    # Every factory preset sounds, stays clean and dies away; each test at
    # least 9 for a bank to be released (built from checks).
    "presets": ("suites.presets", "run_presets_suite"),
    # A layer playing the pitch of the audio input (#535, built from checks).
    "input_pitch": ("suites.input_pitch", "run_input_pitch_suite"),
}


# What `--suite all` runs, in this order. The appliance's list had
# `advanced_engines`, `colored_noise` and `quality_tiers` as well, the
# laptop's did not (#514); the taste gate, the golden patches and the
# suites below that are runs of their own stay out, as before.
ALL_SUITES = (
    "filters", "oscillators", "advanced_engines", "distortion", "lfo_env",
    "delay", "reverb", "chorus_phaser", "phaser", "stereo_width", "fx_mix", "fx_distortion",
    "output_stage", "eq", "formant", "arp", "wt_morph", "wheels", "chord", "recorder",
    "fx_order", "layers", "vocoder_formant", "macro_modmatrix", "performance", "stress",
    "regression", "mix_context", "colored_noise", "quality_tiers", "mod_shapes", "tuning", "input_pitch",
    "alias_map",
)


def runner_of(suite: str, package: str = "audio_ears"):
    """The function that runs `suite`."""
    import importlib
    module, function = SUITE_RUNNERS[suite]
    return getattr(importlib.import_module(f"{package}.{module}"), function)


# These two have a single-test mode of their own, with names of recordings
# as well as of tests (`--test dispatch_SVF`).
OWN_SINGLE_TEST = ("filters", "oscillators")


def one_test_of_a_suite(suite: str | None, test: str | None) -> bool:
    """Whether `--suite S --test T` means: run S with only T (and the rest of the run as ever).

    True for every suite whose runner takes a `test_filter`: the suites
    built from checks (core/checks.py). The test is then repeated by
    itself, on every path, through calibration and gates.
    """
    import inspect
    if not suite or not test or suite == "all" or suite in OWN_SINGLE_TEST or suite not in SUITE_RUNNERS:
        return False
    return "test_filter" in inspect.signature(runner_of(suite)).parameters
