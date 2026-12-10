"""P4-ChordStab: a chord keeps through a filter the balance its design gives it.

The test had compared the chord's low mids (200-500 Hz) with its presence
(1-4 kHz) against fixed numbers per type. That ratio is mostly the saw's own:
the chord C3-E3-G3-C4 of saws has +5.4 dB with no filter at all, an ideal
two-pole at 3 kHz +6.4 dB and an ideal four-pole +9.8 dB; the ladder was asked
below 4.5 dB, which only a filter that departs from its design reaches.

Now the chord is recorded through the open filter as well (chord_open), and
the tilt a filter gives it (its ratio less the open one's) is compared with
the tilt of the filter's model on that same recording: the transfer function
of each type as the engine computes it (src/dsp/filter.zig, ladder.zig,
sallen_key_filter.zig), bilinear with the prewarped cutoff. What a voice does
beyond its design (a level that drifts with the chord, a corner off its
place, a nonlinearity that fills the low mids) shows as the difference.

The chord is C3-E3-G3-B3: with the C4 of C-E-G-C every partial of the C4
lies on one of the C3, and their sum depends on the phases the two notes
happen to start with, another in the open take than in the filtered one
(the SVF 0.08 dB off its design in one run, 1.28 dB in the next).
"""
from __future__ import annotations

import numpy as np
from scipy.signal import butter, sosfreqz, welch

MUD_HZ = (200.0, 500.0)
PRESENCE_HZ = (1000.0, 4000.0)
OPEN_HZ = 20000.0
LADDER_K_MAX = 4.2   # ladder.zig, K_MAX


def model_response(topology: str, f: np.ndarray, cutoff: float, reso: float, sr: float) -> np.ndarray:
    """|H| of a type's design at the frequencies f (Hz)."""
    r = float(np.clip(reso, 0.0, 1.0))
    w = np.tan(np.pi * np.minimum(f, 0.499 * sr) / sr) / np.tan(np.pi * min(cutoff, 0.499 * sr) / sr)
    s = 1j * w
    if topology == "Ladder":
        h = 1.0 / ((1.0 + s) ** 4 + LADDER_K_MAX * r)
    else:
        # The SVF's damping 2 - 2r (filter.zig, coeffs_for; its top above 0.8
        # is not reached here), the Sallen-Key's 2 - 1.7r (make_coeffs).
        k = 2.0 - 2.0 * r if topology == "SVF" else 2.0 - 1.7 * r
        h = 1.0 / (s * s + k * s + 1.0)
    return np.abs(h)


def _band_weights(f: np.ndarray, band: tuple[float, float], sr: float) -> np.ndarray:
    # The band of measure_band_rms (a fourth-order Butterworth band-pass).
    sos = butter(4, list(band), btype="band", fs=sr, output="sos")
    _, h = sosfreqz(sos, worN=f, fs=sr)
    return np.abs(h) ** 2


def _psd(x: np.ndarray, sr: float) -> tuple[np.ndarray, np.ndarray]:
    return welch(x, fs=sr, nperseg=8192)


def _ratio_db(f: np.ndarray, p: np.ndarray, sr: float) -> float:
    mud = float(np.sum(p * _band_weights(f, MUD_HZ, sr)))
    presence = float(np.sum(p * _band_weights(f, PRESENCE_HZ, sr)))
    return 10.0 * np.log10(mud / presence)


def judge(filtered: np.ndarray, open_take: np.ndarray, sr: float, topology: str,
          cutoff: float, reso: float) -> dict:
    """The tilt the filter gives the chord against its model's, in dB."""
    f, p_open = _psd(np.asarray(open_take, dtype=np.float64), sr)
    _, p_filt = _psd(np.asarray(filtered, dtype=np.float64), sr)
    open_ratio = _ratio_db(f, p_open, sr)
    measured = _ratio_db(f, p_filt, sr) - open_ratio
    # The open take went through the SVF at 20 kHz: its own response is
    # taken out before the model's is put in.
    weight = (model_response(topology, f, cutoff, reso, sr)
              / model_response("SVF", f, OPEN_HZ, 0.0, sr)) ** 2
    model = _ratio_db(f, p_open * weight, sr) - open_ratio
    off = measured - model
    return {"tilt_db": measured, "model_tilt_db": model, "off_db": off,
            "open_ratio_db": open_ratio}


def score(off_db: float) -> int:
    """10 within 0.5 dB of the design, 9 within 1 dB, 8 within 2 dB."""
    a = abs(off_db)
    return 10 if a <= 0.5 else 9 if a <= 1.0 else 8 if a <= 2.0 else 5
