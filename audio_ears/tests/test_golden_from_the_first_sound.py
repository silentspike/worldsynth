"""A golden render is judged from its first sound on, note by note over all its bars, and is recorded long enough."""
import json

import numpy as np
import pytest

from audio_ears.core import baselines
from audio_ears.core.patch_engine import load_pack
from audio_ears.suites import filters, golden_runner

SR = 48000
KEYS = [48, 60, 55, 51]
# Two bars, two notes in each: by the beat alone the second bar lies on the first.
PATTERN = {"bars": 2, "notes": [{"bar": 1 + i // 2, "beat": 1 + 2 * (i % 2), "note": key, "velocity": 100, "length_beats": 1}
                                for i, key in enumerate(KEYS)]}


def _render(wait_s, keys=KEYS):
    """The pattern played after a wait, and what the engine writes beside it."""
    out = np.zeros(round(SR * (wait_s + golden_runner.heard_s(PATTERN) + 0.6)))
    begin = round(SR * wait_s)
    for i, key in enumerate(keys):
        t = np.arange(round(0.9 * SR)) / SR
        level = np.where(t < 0.5, 1.0, np.exp(-(t - 0.5) / 0.03))
        hz, at = 440.0 * 2.0 ** ((key - 69) / 12.0), begin + i * SR
        out[at:at + len(t)] += 0.2 * level * sum(np.sin(2 * np.pi * hz * k * t + 0.5) / k for k in range(1, 20))
    events = {"sample_rate": SR, "dropped": 0, "events": [{"kind": "note_on", "note": keys[0], "frame": begin}]}
    return golden_runner.render_print(out.astype(np.float32), SR, PATTERN, events)


def test_how_long_a_recording_waits_for_its_first_note_moves_nothing():
    prints = [_render(wait) for wait in (0.301, 0.357, 0.48)]
    assert prints[0] == prints[1] == prints[2]
    assert prints[0]["onset_ms"] == pytest.approx(0.0, abs=0.1)


def test_each_note_of_each_bar_has_its_print(tmp_path, monkeypatch):
    kept = _render(0.3)
    assert len(kept["notes"]) == len(KEYS)
    path = tmp_path / "one.json"
    path.write_text(json.dumps(kept))
    monkeypatch.setattr(baselines, "unapproved", lambda file: None)
    assert filters.judge_against_baseline(_render(0.4), path)["score"] == 10
    # The two notes of the second bar swapped: the notes say so, the sound of the whole pattern does not.
    swapped = _render(0.4, [48, 60, 51, 55])
    verdict = filters.judge_against_baseline(swapped, path)
    assert not verdict["passed"] and verdict["note"].endswith("DRIFT")
    del swapped["notes"]
    assert filters.judge_against_baseline(swapped, path)["passed"]


def test_every_pattern_of_the_pack_is_recorded_for_as_long_as_it_is_judged():
    patterns = load_pack()["midi_patterns"]
    assert patterns
    for name, pattern in patterns.items():
        taken = golden_runner.with_tail(pattern)
        assert taken["notes"] == pattern["notes"] and taken["bars"] >= pattern["bars"], name
        recorded = taken["bars"] * 4 * golden_runner.BEAT_S
        assert recorded >= golden_runner.heard_s(pattern) + golden_runner.RENDER_SPARE_S - 1e-9, name


def test_a_render_cut_short_is_no_result():
    with pytest.raises(RuntimeError, match="before its phrase has died away"):
        golden_runner.render_print(np.full(SR, 0.1, np.float32), SR, PATTERN, None)
