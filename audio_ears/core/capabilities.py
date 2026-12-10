"""Analyzer capability tags + module profiles — ensures analyzers only run where they make sense."""
from dataclasses import dataclass, field


@dataclass
class AnalyzerCapability:
    name: str
    required_tags: set[str]     # ALL must match — otherwise analyzer not applicable
    preferred_tags: set[str] = field(default_factory=set)  # Bonus, no exclusion

ANALYZER_CAPS: dict[str, AnalyzerCapability] = {
    # Objective
    "pitch":           AnalyzerCapability("pitch",           {"pitched"}),
    "aliasing":        AnalyzerCapability("aliasing",        set(),                    {"pitched", "unpitched"}),
    "thd":             AnalyzerCapability("thd",             {"pitched"}),
    "noise_floor":     AnalyzerCapability("noise_floor",     set(),                    {"pitched", "unpitched", "time_fx"}),
    "jitter":          AnalyzerCapability("jitter",          {"pitched"}),
    "clicks":          AnalyzerCapability("clicks",          set(),                    {"pitched", "unpitched", "time_fx"}),
    "slope":           AnalyzerCapability("slope",           {"unpitched"}),
    "cutoff":          AnalyzerCapability("cutoff",          {"unpitched"}),
    "decay":           AnalyzerCapability("decay",           {"time_fx"}),
    "coherence":       AnalyzerCapability("coherence",       {"stereo"}),
    "comb_fundamental":AnalyzerCapability("comb_fundamental",{"pitched"}),
    # Perceptual
    "fatness":         AnalyzerCapability("fatness",         {"pitched"}),
    "punch":           AnalyzerCapability("punch",           set(),                    {"pitched", "unpitched"}),
    "harshness":       AnalyzerCapability("harshness",       set(),                    {"pitched", "unpitched", "speech"}),
    "mud":             AnalyzerCapability("mud",             set(),                    {"pitched", "unpitched"}),
    "air":             AnalyzerCapability("air",             set(),                    {"pitched", "unpitched"}),
    "space":           AnalyzerCapability("space",           {"stereo"}),
    "motion":          AnalyzerCapability("motion",          {"modulation"}),
    # Musical
    "intelligibility": AnalyzerCapability("intelligibility", {"speech"}),
}


MODULE_PROFILES: dict[str, set[str]] = {
    "oscillators":           {"pitched"},
    "filters":               {"pitched", "unpitched"},
    "distortion":            {"pitched", "unpitched"},
    "delay":                 {"time_fx", "stereo"},
    "reverb":                {"time_fx", "stereo"},
    "chorus_flanger_phaser": {"modulation", "stereo"},
    "phaser":                {"modulation"},
    "vocoder_formant":       {"speech", "pitched"},
    "lfo_env":               {"modulation"},
    "performance":           set(),
}


def applicable_analyzers(suite_name: str, requested: list[str]) -> list[str]:
    """Filter analyzers: required_tags must ALL be present in module profile.

    Examples:
        - 'space' requires {'stereo'} → fires for 'delay' (has stereo) but NOT 'phaser' (only modulation)
        - 'pitch' requires {'pitched'} → fires for 'oscillators' but NOT 'delay'
        - 'clicks' requires set() → fires everywhere (universal)
    """
    module_tags = MODULE_PROFILES.get(suite_name, set())
    result = []
    for a in requested:
        cap = ANALYZER_CAPS.get(a)
        if cap is None:
            continue  # unknown analyzer
        if cap.required_tags <= module_tags:  # subset check: all required present?
            result.append(a)
    return result
