"""The level of a voice, as the suites know it (#444)."""
import ast
import math
import pathlib
import re

import pytest

from audio_ears.core.levels import (PLAIN_VOICE_PEAK_DB, PLAIN_VOICE_RMS_DB, PLAIN_VOICE_RMS_DB_THEN,
                                    VOICE_LEVEL_SHIFT_DB, at_voice_level)

ROOT = pathlib.Path(__file__).resolve().parents[2]


def test_a_voice_is_nine_decibels_lower_than_the_suites_were_written_for():
    assert VOICE_LEVEL_SHIFT_DB == pytest.approx(-9.1)
    assert PLAIN_VOICE_RMS_DB - PLAIN_VOICE_RMS_DB_THEN == VOICE_LEVEL_SHIFT_DB
    # A saw has a crest factor of 4.77 dB, and the engine's is a little rounder at the top.
    assert PLAIN_VOICE_PEAK_DB - PLAIN_VOICE_RMS_DB == pytest.approx(5.0, abs=0.3)


def test_a_floor_and_a_ceiling_move_with_the_voice():
    assert at_voice_level(-30) == pytest.approx(-39.1)
    assert at_voice_level(-60) == pytest.approx(-69.1)


def test_the_engine_says_the_same():
    # VOICE_GAIN in the engine is 1 / (2 * sqrt(2)): one oscillator through an equal-power pan of a half
    # gives a quarter of full scale on each channel.
    text = (ROOT / "src" / "engine" / "engine.zig").read_text()
    found = re.search(r"^pub const VOICE_GAIN: f32 = ([0-9.]+);", text, re.M)
    assert found, "VOICE_GAIN is not where it was in engine.zig"
    on_a_channel = float(found.group(1)) * math.cos(math.pi / 4)
    assert 20 * math.log10(on_a_channel) == pytest.approx(PLAIN_VOICE_PEAK_DB, abs=0.05)


def test_the_suites_that_look_for_formants_use_it():
    for name in ("filters_v2.py", "analyzers.py"):
        source = (ROOT / "audio_ears" / "suites" / name).read_text()
        ast.parse(source)
        assert "at_voice_level(" in source, name
    # vocoder_formant looks on the averaged, smoothed spectrum, by shape
    # alone: no absolute level left to set against a voice (its reading at
    # any level: test_vocoder_formant_suite.py).
    for path in (ROOT / "audio_ears" / "suites" / "vocoder_formant.py",
                 ROOT / "audio_ears" / "analyzers" / "musical" / "intelligibility.py"):
        source = path.read_text()
        ast.parse(source)
        assert "min_height_dB" not in source and "find_spectral_peaks" not in source, path.name
        assert "smoothed_psd" in source or "formant_peaks" in source, path.name
