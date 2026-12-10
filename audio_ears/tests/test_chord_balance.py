"""P4-ChordStab (chord_balance.py): a filter that is its design is judged 0 dB
off; one whose cutoff sits 25 % high is not."""
import numpy as np
from scipy.signal import bilinear_zpk, lfilter, zpk2tf

from audio_ears.suites.chord_balance import judge, score

SR = 44100


def _chord() -> np.ndarray:
    t = np.arange(2 * SR) / SR
    rng = np.random.default_rng(1)
    x = np.zeros_like(t)
    for n in (48, 52, 55, 60):
        f0 = 440.0 * 2.0 ** ((n - 69) / 12)
        x += 2.0 * ((t * f0 + rng.random()) % 1.0) - 1.0
    return x


def _filtered(x: np.ndarray, topology: str, cutoff: float, reso: float) -> np.ndarray:
    wc = 2.0 * SR * np.tan(np.pi * cutoff / SR)
    if topology == "Ladder":
        poles = np.roots(np.poly1d([1.0 / wc, 1.0]) ** 4 + np.poly1d([4.2 * reso]))
    else:
        k = 2.0 - 2.0 * reso if topology == "SVF" else 2.0 - 1.7 * reso
        poles = np.roots([1.0 / wc ** 2, k / wc, 1.0])
    z, p, g = bilinear_zpk([], poles, np.real(np.prod(-poles)), SR)
    b, a = zpk2tf(z, p, g)
    return lfilter(np.real(b), np.real(a), x)[SR // 2:]


def test_each_design_is_judged_on_its_model():
    x = _chord()
    open_take = _filtered(x, "SVF", 20000.0, 0.0)
    for topology in ("SVF", "Ladder", "SallenKey"):
        j = judge(_filtered(x, topology, 3000.0, 0.3), open_take, SR, topology, 3000.0, 0.3)
        assert abs(j["off_db"]) < 0.02, (topology, j)
        assert score(j["off_db"]) == 10


def test_a_cutoff_off_its_place_shows():
    x = _chord()
    open_take = _filtered(x, "SVF", 20000.0, 0.0)
    j = judge(_filtered(x, "SVF", 3750.0, 0.3), open_take, SR, "SVF", 3000.0, 0.3)
    assert j["off_db"] < -0.3
