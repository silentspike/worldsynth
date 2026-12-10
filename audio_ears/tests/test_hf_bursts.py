"""hf_bursts finds the jump of a filter switched without a crossfade (#538, A11)."""
import numpy as np
from scipy.signal import butter, sosfilt

from audio_ears.analyzers.objective import hf_bursts

SR = 48000


def _chord(seconds=1.0):
    t = np.arange(int(SR * seconds)) / SR
    return sum(0.15 * np.sin(2 * np.pi * f * t + k) for k, f in enumerate((130.8, 196.0, 261.6, 329.6, 392.0)))


def _two_filters(x):
    lp = sosfilt(butter(2, 1500, fs=SR, output="sos"), x)
    bp = sosfilt(butter(2, [150, 400], btype="band", fs=SR, output="sos"), x)
    return lp, bp


def test_a_hard_switch_between_two_filters_is_found():
    lp, bp = _two_filters(_chord())
    out = lp.copy()
    switches = (0.2, 0.45, 0.7)
    for k, at in enumerate(switches):
        i = int(at * SR)
        nxt = int(switches[k + 1] * SR) if k + 1 < len(switches) else len(out)
        out[i:nxt] = (bp if k % 2 == 0 else lp)[i:nxt]
    bursts = hf_bursts(out, SR)
    assert len(bursts) == 3, bursts
    for b, at in zip(bursts, switches):
        assert abs(b["time_s"] - at) < 0.004


def test_the_same_switch_crossfaded_over_5_ms_is_clean():
    lp, bp = _two_filters(_chord())
    i, n = int(0.4 * SR), int(0.005 * SR)
    fade = np.clip((np.arange(len(lp)) - i) / n, 0.0, 1.0)
    fade = 0.5 - 0.5 * np.cos(np.pi * fade)
    assert hf_bursts(lp * (1 - fade) + bp * fade, SR) == []


def test_a_steady_chord_and_a_change_of_its_level_are_no_burst():
    x = _chord()
    assert hf_bursts(x, SR) == []
    ramp = np.where(np.arange(len(x)) < SR // 2, 1.0, 0.5)
    smooth = np.convolve(ramp, np.ones(240) / 240, mode="same")
    assert hf_bursts(x * smooth, SR) == []
