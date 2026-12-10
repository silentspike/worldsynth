"""What the TB-303's diode ladder gives a saw, note by note (#444, golden
diode_acid_lead): the reference of the target profile tb303_acid.

The filter is Tim Stinchcombe's analysis of the TB-303 ladder ("Diode
ladder filters", timstinchcombe.co.uk, pages diode and diode2; the model
of docs/models/diode_ladder.py): four RC nodes coupled through diode
pairs, the top capacitor half the others', characteristic polynomial
s^4 + 8 s^3 + 20 s^2 + 16 s + 2 in units of 1/RC, the loop H = G / (1 + k G)
with G = 2 / P(s). The cutoff sits where the phase is -180 degrees
(sqrt(2) in those units), and k reaches 17.85 at full resonance (it
rings at 17), as in src/dsp/diode_filter.zig. The saw's partials fall as
1/n. `response` and `partials_rel` are the small-signal (linear) ladder.
`partials_rel_driven` adds the input pair: T(u) = tanh(a u) / a, its
current tanh of the voltage between its bases over twice the thermal
voltage, at the level the circuit gives it. From the x0xb0x (the TB-303
clone; KiCad conversion of its Eagle schematic, cozycactus/x0xb0x-hardware
2e07dac, sheet p07_vcf): the saw, 5.5 Vpp from the JFET follower Q28,
reaches the base of Q12 through R62 220k against R70 2.2k (C17 1 uF in
series, C16 10 uF from the bias node to ground): 54.5 mVpp, +-27.2 mV;
over 2 V_T (51.7 mV at 300 K) a = 0.527 for a saw of +-1. The feedback
reaches the other base in the same units. The pair's saturation lowers
the resonance peak over the fundamental (at 800 Hz and 0.85 for C3-C4 from
-8.9 dB linear to -2.0 dB). It is solved with a fixed-step RK4 at 64 times
48 kHz, not the engine's solver (src/dsp/diode_filter.zig, a = 0.5): the
two agree to 0.1 dB note by note.

The measures are those of core/profiles.py: the fundamental against the
strongest partial, harmonics 2 and 3 against the fundamental, as the median
over the notes that sound alone.
"""
from __future__ import annotations

import numpy as np

# Stinchcombe's nodes (unit R and C, the top capacitor half).
_NODES = np.array([[-2, 1, 0, 0], [1, -2, 1, 0], [0, 1, -2, 1], [0, 0, 2, -2]], float)
_P = np.poly1d(np.poly(_NODES))
# Where the phase is -180 degrees, in units of 1/RC; the resonance at full scale.
W180 = np.sqrt(2.0)
K_MAX = 17.0 * 1.05


def response(f_hz: np.ndarray, cutoff_hz: float, resonance: float) -> np.ndarray:
    """|H| of the ladder at the frequencies `f_hz` (1 at DC without resonance)."""
    s = 1j * W180 * np.asarray(f_hz, float) / cutoff_hz
    g = _P.coeffs[-1] / _P(s)
    return np.abs(g / (1.0 + K_MAX * resonance * g))


def partials_rel(note: int, cutoff_hz: float, resonance: float, sample_rate: float = 48000.0) -> tuple[float, float, float]:
    """A saw on `note` through the ladder: the fundamental against the
    strongest partial, harmonics 2 and 3 against the fundamental (dB)."""
    f0 = 440.0 * 2.0 ** ((note - 69) / 12.0)
    n = np.arange(1, int(0.45 * sample_rate / f0) + 1)
    db = 20.0 * np.log10(response(n * f0, cutoff_hz, resonance) / n)
    return float(db[0] - db.max()), float(db[1] - db[0]), float(db[2] - db[0])


def expected(notes: list[tuple[float, float, int]], cutoff_hz: float, resonance: float) -> dict:
    """The profile's measures for the notes played, (start, end, MIDI note),
    over those that sound alone, as core/profiles.profile_metrics takes them."""
    alone = [n for k, (s, e, n) in enumerate(notes)
             if not any(j != k and s2 < e and s < e2 for j, (s2, e2, _) in enumerate(notes))]
    if not alone:
        return {}
    rel = np.median(np.array([partials_rel(n, cutoff_hz, resonance) for n in alone]), axis=0)
    return {"fundamental_db_rel": float(rel[0]), "harmonic_2_db_rel": float(rel[1]), "harmonic_3_db_rel": float(rel[2])}


V_T = 0.02585  # the thermal voltage at 300 K
BASE_PP = 5.5 * 2.2 / 222.2  # the saw at the base of Q12, V peak to peak
A_PAIR = (BASE_PP / 2.0) / (2.0 * V_T)
RK4_RATE = 48000.0 * 64


def _solver():
    from numba import njit

    @njit(cache=True)
    def run(f0, fc, k, a, rate, seconds):
        w = 2.0 * np.pi * fc / np.sqrt(2.0)
        dt = 1.0 / rate
        n = int(seconds * rate)
        out = np.empty(n)
        v = np.zeros(4)
        kk = np.empty((4, 4))
        ph = 0.0
        for i in range(n):
            phm = ph + 0.5 * f0 * dt
            if phm >= 1.0:
                phm -= 1.0
            ph1 = ph + f0 * dt
            if ph1 >= 1.0:
                ph1 -= 1.0
            for stage in range(4):
                if stage == 0:
                    x, vv = 2.0 * ph - 1.0, v
                elif stage < 3:
                    x, vv = 2.0 * phm - 1.0, v + 0.5 * dt * kk[stage - 1]
                else:
                    x, vv = 2.0 * ph1 - 1.0, v + dt * kk[2]
                t = np.tanh(a * (x - k * vv[3])) / a
                kk[stage, 0] = w * (t - 2.0 * vv[0] + vv[1])
                kk[stage, 1] = w * (vv[0] - 2.0 * vv[1] + vv[2])
                kk[stage, 2] = w * (vv[1] - 2.0 * vv[2] + vv[3])
                kk[stage, 3] = w * (2.0 * vv[2] - 2.0 * vv[3])
            v = v + dt / 6.0 * (kk[0] + 2.0 * kk[1] + 2.0 * kk[2] + kk[3])
            ph = ph1
            out[i] = v[3]
        return out

    return run


_RUN = None


def partials_rel_driven(note: int, cutoff_hz: float, resonance: float, a: float = A_PAIR) -> tuple[float, float, float]:
    """`partials_rel` with the input pair at the circuit's level: the note
    runs from rest for 0.4 s, its last 0.2 s in whole periods give the
    partials (a rectangular window over whole periods: exact harmonics)."""
    global _RUN
    if _RUN is None:
        _RUN = _solver()
    f0 = 440.0 * 2.0 ** ((note - 69) / 12.0)
    y = _RUN(f0, cutoff_hz, K_MAX * resonance, a, RK4_RATE, 0.4)
    periods = int(0.2 * f0)
    n = int(round(periods * RK4_RATE / f0))
    spec = np.abs(np.fft.rfft(y[-n:])) / n
    db = 20.0 * np.log10(spec[periods * np.arange(1, int(20000.0 / f0))] + 1e-30)
    return float(db[0] - db.max()), float(db[1] - db[0]), float(db[2] - db[0])


REFERENCE_FILE = "tb303_reference.yaml"


def reference_for(patch_id: str, cutoff_hz: float, resonance: float) -> dict | None:
    """The stored per-note values of a golden patch (data/tb303_reference.yaml),
    as {MIDI note: (fundamental, h2, h3)}; None when the file holds none for
    these filter settings (a patch changed since: write it anew)."""
    from pathlib import Path

    import yaml
    path = Path(__file__).resolve().parent.parent / "data" / REFERENCE_FILE
    entry = (yaml.safe_load(path.read_text()) or {}).get(patch_id) if path.exists() else None
    if not entry or abs(entry["cutoff_hz"] - cutoff_hz) > 1e-6 or abs(entry["resonance"] - resonance) > 1e-9:
        return None
    return {int(n): tuple(v) for n, v in entry["notes"].items()}


def write_reference(patch_id: str) -> dict:
    """Solve the golden patch's notes through the driven ladder and store them."""
    from pathlib import Path

    import yaml

    from ..suites.golden_runner import note_spans
    from .patch_engine import load_pack
    pack = load_pack()
    patch = next(p for p in pack["patches"] if p["id"] == patch_id)
    filt = patch["synth"]["filter"]
    notes = sorted({n for _, _, n in note_spans(pack["midi_patterns"][patch["midi_pattern_id"]])})
    table = {n: [round(v, 3) for v in partials_rel_driven(n, float(filt["cutoff"]), float(filt["resonance"]))] for n in notes}
    path = Path(__file__).resolve().parent.parent / "data" / REFERENCE_FILE
    data = (yaml.safe_load(path.read_text()) or {}) if path.exists() else {}
    data[patch_id] = {"cutoff_hz": float(filt["cutoff"]), "resonance": float(filt["resonance"]),
                      "pair_level_a": round(A_PAIR, 4), "notes": table}
    header = ("# What the TB-303 ladder with its input pair gives a saw on each note of\n"
              "# a golden patch (core/tb303_model.py, partials_rel_driven): fundamental\n"
              "# against the strongest partial, harmonics 2 and 3 against the\n"
              "# fundamental, dB. Written by: python -m audio_ears.core.tb303_model PATCH_ID\n")
    path.write_text(header + yaml.safe_dump(data, sort_keys=True))
    return data[patch_id]


if __name__ == "__main__":
    import sys
    print(write_reference(sys.argv[1] if len(sys.argv) > 1 else "diode_acid_lead"))
