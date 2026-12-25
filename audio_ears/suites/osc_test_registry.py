"""OSC Atomic Test Registry — ~167 individual recordings for oscillator quality.

Each RecordingSpec defines ONE recording with its setup parameters.
AggregateSpecs define group scores computed from multiple recordings.
All OSC tests run with filter OPEN (cutoff=20kHz, reso=0).

Usage:
    --suite oscillators         → all recordings + all aggregates
    --test "osc_pitch_saw_A4"   → 1 recording, ~5s
    --test "O1-Pitch"           → 6 recordings + aggregate score
"""
import math
from dataclasses import dataclass

from ..core import midi_wire as mw
from ..core import wav_import


@dataclass
class RecordingSpec:
    """One atomic recording = one test."""
    name: str
    group: str
    setup: dict
    note: int | list[int] = 60
    dur: float = 1.5
    extra_setup: dict | None = None
    expected_dur_s: float = 4.0
    description: str = ""
    scoring: str = ""
    role: str = "test"  # "test" = normal, "baseline" = reference (excluded from group score)
    # Notes struck and let go one after another in the take, instead of `note` held: (seconds from the start of the
    # recording, "on" or "off", key[, velocity 100]). What still sounds at the end is let go after it (rec_steps).
    # (seconds, "course", parameter, from, to, seconds it takes): a control led while the take runs.
    # (seconds, "midi", bytes, ...): MIDI as a device sends it, on any channel (core/midi_wire.py).
    steps: list[tuple] | None = None
    # A scale that ships with the engine, loaded for this take and put away after it.
    tuning: str | None = None
    # What an analyzer holds the take against, where its name does not say it.
    wanted: dict | None = None
    # (why, issue): the engine does not do this yet, or the take does not do
    # what its name says. Not recorded, listed with the reason, judged by
    # nothing. These takes used to play a held note and report a 9.
    not_built: tuple | None = None


@dataclass
class AggregateSpec:
    """Group score computed from multiple recordings."""
    name: str
    gate: str
    recordings: list[str]
    weight: float = 0.0
    informational: bool = False
    description: str = ""
    method: str = ""


# ══════════════════════════════════════════════════════════════
# CONSTANTS
# ══════════════════════════════════════════════════════════════

# Waveform indices (osc1_waveform ParamID 0)
WAVE_SINE = 0
WAVE_SAW = 1
WAVE_SQUARE = 2
WAVE_TRIANGLE = 3
WAVE_NOISE = 4
WAVE_PD = 11      # Phase Distortion engine raw value
ENGINE_WT = 7
ENGINE_FM = 6

WAVE_NAMES = {
    WAVE_SINE: "sine", WAVE_SAW: "saw", WAVE_SQUARE: "sq",
    WAVE_TRIANGLE: "tri", WAVE_NOISE: "noise", WAVE_PD: "pd",
}
VA_WAVES = [WAVE_SINE, WAVE_SAW, WAVE_SQUARE, WAVE_TRIANGLE]

# MIDI notes
NOTE_C2 = 36
NOTE_C4 = 60
NOTE_A4 = 69
NOTE_C5 = 72
NOTE_C6 = 84
NOTE_C7 = 96
NOTE_C8 = 108

# Frequencies for analyzer context
FREQ_C2 = 65.41
FREQ_C4 = 261.63
FREQ_A4 = 440.0
FREQ_C5 = 523.25
FREQ_C6 = 1046.50
FREQ_C7 = 2093.00
FREQ_C8 = 4186.01

# Default filter setup: OPEN (no filtering)
FILTER_OPEN = dict(ftype=0, cutoff=20000, reso=0.0, drive=0.0)


# ══════════════════════════════════════════════════════════════
# REGISTRY
# ══════════════════════════════════════════════════════════════
RECORDINGS: dict[str, RecordingSpec] = {}
AGGREGATES: dict[str, AggregateSpec] = {}


def _reg(name, group, setup, note=60, dur=1.5, extra=None, est=4.0, desc="", scoring="", role="test",
         not_built=None, steps=None, tuning=None, wanted=None):
    # Merge FILTER_OPEN defaults into setup (OSC tests always run filter open)
    merged = {**FILTER_OPEN, **setup}
    RECORDINGS[name] = RecordingSpec(
        name=name, group=group, setup=merged,
        note=note, dur=dur, extra_setup=extra, expected_dur_s=est,
        description=desc, scoring=scoring, role=role, not_built=not_built, steps=steps,
        tuning=tuning, wanted=wanted)


# What the engine does not do yet, or this machine cannot take: name -> (why, issue). Filled below.
NOT_BUILT: dict[str, tuple[str, int | None]] = {}
if wav_import.why_not():
    NOT_BUILT["osc_wt_import"] = (wav_import.why_not(), None)


def _volume_for(voices: int) -> float:
    """The master volume for a chord of that many voices, against the 0.8
    every recording of this suite is made at: down with the root of their
    number, as a player turns it down for a chord that large. The engine
    used to turn every voice down by itself; it no longer does (#444), and
    at 0.8 eight saws reach the output stage. These tests ask what the
    voices do, and since the health check of this suite is read where it
    is kept, a recording that reaches the stage is marked [CLIP]."""
    return round(0.8 * min(1.0, 2.0 / voices ** 0.5), 3)


def _agg(name, gate, recordings, weight=0.0, info=False, desc="", method=""):
    AGGREGATES[name] = AggregateSpec(
        name=name, gate=gate, recordings=recordings,
        weight=weight, informational=info, description=desc, method=method)


# ══════════════════════════════════════════════════════════════
# PHASE 0: Basis (O1-O9) — 42 Tests, sofort ausführbar
# ══════════════════════════════════════════════════════════════

# ── O1-Pitch (6) ─────────────────────────────────────────────
# Pitch accuracy across waveforms and octaves
for wave_idx, wave_name in [(WAVE_SINE, "sine"), (WAVE_SAW, "saw"),
                             (WAVE_SQUARE, "sq"), (WAVE_TRIANGLE, "tri")]:
    _reg(f"osc_pitch_{wave_name}_A4", "O1-Pitch",
         dict(osc=wave_idx), note=NOTE_A4, dur=1.5,
         desc=f"{wave_name.upper()} Pitch bei A4 (440Hz), Filter offen",
         scoring="pYIN Pitch-Tracking auf Steady-State. Score 10: <0.5¢, Score 9: <2¢, Score 8: <5¢")

for wave_idx, wave_name in [(WAVE_SAW, "saw"), (WAVE_SINE, "sine")]:
    _reg(f"osc_pitch_{wave_name}_C2", "O1-Pitch",
         dict(osc=wave_idx), note=NOTE_C2, dur=2.0,
         desc=f"{wave_name.upper()} Pitch bei C2 (65Hz), tiefe Oktave",
         scoring="Tiefe Frequenzen sind schwieriger zu tracken. Score 9: <2¢")

_agg("O1-Pitch", "hard",
     [f"osc_pitch_{w}_A4" for w in ["sine", "saw", "sq", "tri"]] +
     [f"osc_pitch_{w}_C2" for w in ["saw", "sine"]],
     desc="Pitch-Genauigkeit aller VA-Waveforms bei A4 und C2",
     method="pYIN auf Steady-State (30% Skip), cents_error pro Recording")

# ── O2-SineTHD (2) ──────────────────────────────────────────
_reg("osc_thd_sine_440", "O2-SineTHD",
     dict(osc=WAVE_SINE), note=NOTE_A4, dur=1.5,
     desc="Sine THD bei 440Hz — misst Reinheit des Sinus-Oszillators",
     scoring="THD via FFT. Score 9: <0.005%, Score 8: <0.5%")

_reg("osc_thd_sine_1000", "O2-SineTHD",
     dict(osc=WAVE_SINE), note=76, dur=1.5,  # ~1000Hz (E5+)
     desc="Sine THD bei ~1kHz — höhere Frequenz, anderes Aliasing-Profil",
     scoring="THD via FFT. Score 9: <0.005%")

_agg("O2-SineTHD", "hard",
     ["osc_thd_sine_440", "osc_thd_sine_1000"],
     desc="Sinus-Reinheit (Total Harmonic Distortion) bei zwei Frequenzen",
     method="Flattop-FFT, THD% = Summe Harmonische / Fundamental")

# ── O3-Aliasing (8) ─────────────────────────────────────────
# Aliasing across octaves for Saw and Square
for wave_idx, wave_name in [(WAVE_SAW, "saw"), (WAVE_SQUARE, "sq")]:
    for note, note_name, freq in [(NOTE_C5, "C5", FREQ_C5), (NOTE_C6, "C6", FREQ_C6),
                                   (NOTE_C7, "C7", FREQ_C7), (NOTE_C8, "C8", FREQ_C8)]:
        _reg(f"osc_alias_{wave_name}_{note_name}", "O3-Aliasing",
             dict(osc=wave_idx), note=note, dur=1.5,
             desc=f"{wave_name.upper()} Aliasing bei {note_name} ({freq:.0f}Hz)",
             scoring=f"Rejection >65dB=9, >40dB=8. Budget: nacktes VA -65dB@High")

_agg("O3-Aliasing", "hard",
     [f"osc_alias_{w}_{n}" for w in ["saw", "sq"]
      for n in ["C5", "C6", "C7", "C8"]],
     desc="Aliasing-Rejection über 4 Oktaven für Saw und Square",
     method="measure_aliasing() — Spiegelfrequenzen vs. Fundamental. Oktav-Profil zeigt Qualitätskurve")

# ── O4-Drift (4) ────────────────────────────────────────────
for enabled, label in [(True, "on"), (False, "off")]:
    for note, note_name in [(NOTE_A4, "A4"), (NOTE_C2, "C2")]:
        _reg(f"osc_drift_{label}_{note_name}", "O4-Drift",
             dict(osc=WAVE_SAW), note=note, dur=3.0, est=6.0,
             extra={"drift_amount": 0.5 if enabled else 0.0},
             desc=f"Analog Drift {'aktiv' if enabled else 'aus'} bei {note_name}",
             scoring="Drift ein: 2-80¢ Range=9. Drift aus: <1¢=9")

_agg("O4-Drift", "quality",
     [f"osc_drift_{l}_{n}" for l in ["on", "off"] for n in ["A4", "C2"]],
     desc="Analog Drift Qualität: kontrolliertes Driften vs. stabile Tonhöhe",
     method="pitch_track() über 3s, drift_cents Range messen")

# ── O5-DCOffset (4) ─────────────────────────────────────────
for wave_idx in VA_WAVES:
    _reg(f"osc_dc_{WAVE_NAMES[wave_idx]}", "O5-DCOffset",
         dict(osc=wave_idx), note=NOTE_C4, dur=1.0,
         desc=f"{WAVE_NAMES[wave_idx].upper()} DC-Offset bei C4",
         scoring="DC <0.0005=9, <0.005=8")

_agg("O5-DCOffset", "hard",
     [f"osc_dc_{WAVE_NAMES[w]}" for w in VA_WAVES],
     desc="DC-Offset aller VA-Waveforms — muss minimal sein",
     method="np.mean(steady_state), abs(DC) als Metrik")

# ── O6-Supersaw (4) ─────────────────────────────────────────
for note, note_name in [(NOTE_C2, "C2"), (NOTE_C4, "C4")]:
    for spread, spread_name in [(0.8, "wide"), (0.2, "narrow")]:
        _reg(f"osc_supersaw_{note_name}_{spread_name}", "O6-Supersaw",
             dict(osc=WAVE_SAW), note=note, dur=2.0, est=5.0,
             extra={"osc1_uni_count": 8, "osc1_uni_detune": 50,
                    "osc1_uni_spread": spread},
             desc=f"Supersaw {spread_name} bei {note_name} (8 Voices, Detune=50ct)",
             scoring="Jede Stimme einzeln gegen das Unison-Gesetz: höchstens 1 dB in Pegel und Seite, ein Zehntel des Abstands zur Nachbarstimme in der Tonhöhe (10 Punkte: 0,5 dB, ein Zwanzigstel)")

_agg("O6-Supersaw", "quality",
     [f"osc_supersaw_{n}_{s}" for n in ["C2", "C4"] for s in ["wide", "narrow"]],
     desc="Supersaw: jede der acht Stimmen an ihrem Platz in Pegel, Tonhöhe und Panorama",
     method="unison_voices: Linien der Stimmen an den höchsten trennbaren Teiltönen, links und rechts; Breite und Mono-Verlust nur als Anzeige")

# ── O7-ClickFree (6) ────────────────────────────────────────
for wave_idx, wave_name in [(WAVE_SAW, "saw"), (WAVE_SQUARE, "sq")]:
    _reg(f"osc_click_noteon_{wave_name}", "O7-ClickFree",
         dict(osc=wave_idx), note=NOTE_C4, dur=1.5,
         desc=f"Click-Freiheit bei Note-On ({wave_name.upper()})",
         scoring="Links und rechts je höchstens 0,5 % der Spitze neben der Welle, die der Ton selbst zeigt, vom ersten Sample an: im Anschlag mal seine Gerade")
    _reg(f"osc_click_noteoff_{wave_name}", "O7-ClickFree",
         dict(osc=wave_idx), note=NOTE_C4, dur=1.5,
         extra={"env_release": 0.001},
         desc=f"Click-Freiheit bei Note-Off mit schnellem Release ({wave_name.upper()})",
         scoring="Gegen die fortgesetzte Welle mal ihre Hüllkurve, links und rechts je höchstens 0,5 % der Spitze")
    _reg(f"osc_click_sweep_{wave_name}", "O7-ClickFree",
         dict(osc=wave_idx), note=NOTE_C4, dur=2.0,
         desc=f"Click-Freiheit bei Pitch-Sweep ({wave_name.upper()})",
         scoring="0 Clicks=9, misst Zipper bei Parameter-Automation")

_agg("O7-ClickFree", "quality",
     [f"osc_click_{s}_{w}" for s in ["noteon", "noteoff", "sweep"]
      for w in ["saw", "sq"]],
     desc="Click-Freiheit bei Note-On/Off und Parameter-Automation",
     method="Note-On und Note-Off: off_beginning und off_ending, was der Ton selbst nicht erklärt, je Seite; Pitch-Sweep: detect_clicks() auf vollem Signal")

# ── O8-NoiseFloor (2) ───────────────────────────────────────
_reg("osc_nf_silent", "O8-NoiseFloor",
     dict(osc=WAVE_SINE), note=NOTE_C4, dur=2.0,
     extra={"osc1_level": 0.0},
     desc="Noise Floor bei stummem Oszillator",
     scoring="NF <-120dB=9, <-80dB=8")

_reg("osc_nf_sub", "O8-NoiseFloor",
     dict(osc=WAVE_SINE), note=NOTE_C4, dur=2.0,
     extra={"osc1_level": 0.0, "sub_level": 0.0},
     desc="Noise Floor bei stummem OSC + stummem Sub",
     scoring="NF <-120dB=9")

_agg("O8-NoiseFloor", "hard",
     ["osc_nf_silent", "osc_nf_sub"],
     desc="Eigenrauschen des Oszillators ohne Signal",
     method="measure_noise_floor() via Welch PSD Median")

# ── O9-WaveChar (6) ─────────────────────────────────────────
for wave_idx in [WAVE_SINE, WAVE_SAW, WAVE_SQUARE, WAVE_TRIANGLE, WAVE_NOISE, WAVE_PD]:
    wn = WAVE_NAMES[wave_idx]
    _reg(f"osc_char_{wn}", "O9-WaveChar",
         dict(osc=wave_idx), note=NOTE_C4, dur=1.5,
         desc=f"Spektraler Fingerabdruck: {wn.upper()} bei C4",
         scoring="Teiltöne 2 und 3 gegen die ideale Reihe (9 bis 0,5 dB, fehlende unter -60 dB), "
                 "Rauschen per Flachheit 0,5615 (9 bis 0,05), PD nach Abstand zur nächsten Welle (9 ab 1,0)")

_agg("O9-WaveChar", "quality",
     [f"osc_char_{WAVE_NAMES[w]}" for w in
      [WAVE_SINE, WAVE_SAW, WAVE_SQUARE, WAVE_TRIANGLE, WAVE_NOISE, WAVE_PD]],
     desc="Spektrale Unterscheidbarkeit aller 6 Waveform-Typen",
     method="Spectral Centroid + Flatness pro Waveform, Paarweise Vergleiche")


# ══════════════════════════════════════════════════════════════
# PHASE 1: VA-Core + Warp (O10, O12, O13, O22-Vorab) — 26 Tests
# ══════════════════════════════════════════════════════════════

# ── O10-HardSync (9) ────────────────────────────────────────
# The slave's pitch against the master's. What the controls reach: whole
# octaves (osc2_octave, -3 to 3) and up to 100 cents either way
# (osc2_detune). The takes used to set osc2_detune to 1200 times a "ratio":
# 2400 to 6000 cents, 24 to 60 times the range of the control, and a factor
# of 2 to the power of that ratio (their "5:3" was 32:1). No control leads
# there, and what they measured was not the ratio in their name (audit
# 2026-11-25, K4). With a slave that is no whole multiple of the master,
# only a sync that works puts the sound on the master's harmonics.
_sync_configs = [
    # suffix, sync, octave, cents, slave wave, note, description
    ("off", 0, 1, 100.0, WAVE_SAW, NOTE_C4,
     "Sync aus, Slave 2,119:1 — die Gegenprobe: ein freilaufender Slave liegt zwischen den Harmonischen"),
    ("oct1", 1, 1, 0.0, WAVE_SAW, NOTE_C4, "Sync, Slave eine Oktave höher (2:1)"),
    ("oct1_up100", 1, 1, 100.0, WAVE_SAW, NOTE_C4, "Sync, Slave 2,119:1 — Reset mitten in der Periode"),
    ("oct2_dn100", 1, 2, -100.0, WAVE_SAW, NOTE_C4, "Sync, Slave 3,776:1"),
    ("up100", 1, 0, 100.0, WAVE_SAW, NOTE_C4, "Sync, Slave 1,059:1 — Reset kurz vor dem Ende der Periode"),
    ("oct1_up100_c6", 1, 1, 100.0, WAVE_SAW, NOTE_C6, "Sync bei hoher Note C6, Slave 2,119:1"),
    # The slave's reset is a kink as well as a jump for these (#530).
    ("tri_oct1_up100", 1, 1, 100.0, WAVE_TRIANGLE, NOTE_C4, "Sync mit Dreieck als Slave, 2,119:1 — Sprung und Knick beim Reset"),
    ("sine_oct1_up100", 1, 1, 100.0, WAVE_SINE, NOTE_C4, "Sync mit Sinus als Slave, 2,119:1 — Sprung und Knick beim Reset"),
]
for suffix, sync, octave, cents, wave, note, desc in _sync_configs:
    _reg(f"osc_sync_{suffix}", "O10-HardSync",
         dict(osc=WAVE_SAW), note=note, dur=2.0,
         extra={"osc2_waveform": wave, "osc2_level": 1.0, "osc2_sync": sync,
                "osc2_octave": octave, "osc2_detune": cents},
         desc=desc,
         scoring="Größte Linie zwischen den Harmonischen des Masters: 90 dB darunter = 9, 100 dB = 10",
         role="baseline" if suffix == "off" else "test")

# Every voice of a slave's unison has a pitch of its own, and the master resets them all. The side voices used to run
# on: seven slaves beside the master's harmonics instead of one sound on them.
_reg("osc_sync_uni7", "O10-HardSync",
     dict(osc=WAVE_SAW), note=NOTE_C4, dur=2.0,
     extra={"osc2_waveform": WAVE_SAW, "osc2_level": 1.0, "osc2_sync": 1, "osc2_octave": 1, "osc2_detune": 100.0,
            "osc2_uni_count": 7, "osc2_uni_detune": 50, "osc2_uni_spread": 0.5},
     desc="Sync, Slave 2,119:1 mit Unison 7: der Master setzt jede Stimme zurück",
     scoring="wie die übrigen: größte Linie zwischen den Harmonischen des Masters, 90 dB darunter = 9, 100 dB = 10")

_agg("O10-HardSync", "quality",
     [f"osc_sync_{s}" for s, *_ in _sync_configs] + ["osc_sync_uni7"],
     desc="Hard Sync: der Slave folgt der Periode des Masters, seine Resets falten nichts hörbar zurück",
     method="between_harmonics(): größte Linie, die auf keiner Harmonischen des Masters liegt, 20 Hz bis 20 kHz")

# ── O12-MultiOsc (6) ────────────────────────────────────────
_mix_configs = [
    ("1osc", dict(osc=WAVE_SAW), None,
     "1 OSC Solo — Baseline"),
    ("2osc", dict(osc=WAVE_SAW), {"osc2_waveform": WAVE_SQUARE, "osc2_level": 1.0},
     "2 OSC Mix — Saw + Square"),
    ("3osc", dict(osc=WAVE_SAW),
     {"osc2_waveform": WAVE_SQUARE, "osc2_level": 1.0,
      "osc3_waveform": WAVE_TRIANGLE, "osc3_level": 1.0},
     "3 OSC Mix — Saw + Square + Triangle"),
    ("detune", dict(osc=WAVE_SAW),
     {"osc2_waveform": WAVE_SAW, "osc2_level": 1.0, "osc2_detune": 7},
     "2 OSC Detune — Saw + Saw leicht verstimmt"),
    ("sub", dict(osc=WAVE_SAW), {"sub_level": 1.0},
     "OSC + Sub — Saw + Sub-Oszillator"),
    ("all", dict(osc=WAVE_SAW),
     {"osc2_waveform": WAVE_SQUARE, "osc2_level": 1.0,
      "osc3_waveform": WAVE_TRIANGLE, "osc3_level": 1.0, "sub_level": 1.0},
     "Full Mix — 3 OSC + Sub"),
]
for suffix, setup, extra, desc in _mix_configs:
    _reg(f"osc_mix_{suffix}", "O12-MultiOsc",
         setup, note=NOTE_C4, dur=1.5, extra=extra,
         desc=desc, scoring="Jeder Oszillator einzeln gegen Reihe und Mischgesetz: höchstens 1 dB daneben (10 Punkte: 0,5 dB)")

_agg("O12-MultiOsc", "quality",
     [f"osc_mix_{s}" for s, _, _, _ in _mix_configs],
     desc="Multi-OSC Mischung: jeder Oszillator und der Sub mit dem Pegel des Mischgesetzes",
     method="mix_parts: Teiltöne nach Betrag und Phase, jeder Teil und drei Bänder gegen den gerechneten Mix")

# ── O13-Warp (12) ───────────────────────────────────────────
_warp_modes = [
    ("none", 0, "Bypass — kein Warp"),
    ("bend_pos", 1, "Bend+ — Harmonik-Anreicherung"),
    ("bend_neg", 2, "Bend- — komplementär zu Bend+"),
    ("mirror", 3, "Mirror — Puls-artig"),
    ("pwm", 4, "PWM — Symmetrie-Shift"),
    ("quantize", 5, "Quantize — Lo-Fi Stufen"),
    ("phase_dist", 6, "Phase Distortion — CZ-Stil"),
    ("fold", 7, "Fold — Wavefolder, Wave-Domain"),
    ("clip", 8, "Clip — Soft-Clip Sättigung, Wave-Domain"),
    ("bitcrush", 9, "Bitcrush — Amplitude-Quantisierung, Wave-Domain"),
]
for suffix, mode_idx, desc in _warp_modes:
    _reg(f"osc_warp_{suffix}", "O13-Warp",
         dict(osc=WAVE_SAW), note=NOTE_C4, dur=1.5,
         extra={"osc1_warp1_mode": mode_idx,
                "osc1_warp1_amount": 0.5 if mode_idx > 0 else 0.0},
         desc=desc, scoring="Formänderung (Obertöne 1–16 in Pegel und Phase) gegen die Säge ohne Warp: 9 ab −20 dB, "
                            "10 ab −14 dB; zwischen den Obertönen 9 ab 90 dB intern / 75 dB UR22 (Quantize, Bitcrush allein: ihre "
                            "Produkte zwischen den Obertönen 10 dB über dem, was ein sauberer Oszillator dort lassen darf, 10 ab "
                            "20 dB; hinter einem anderen Warp nur die Form)",
         role="baseline" if suffix == "none" else "test")

# Dual-Warp Kombinationen
_reg("osc_warp_dual_bend_fold", "O13-Warp",
     dict(osc=WAVE_SAW), note=NOTE_C4, dur=1.5,
     extra={"osc1_warp1_mode": 1, "osc1_warp1_amount": 0.5,
            "osc1_warp2_mode": 7, "osc1_warp2_amount": 0.3},
     desc="Dual-Warp: Bend+ → Fold",
     scoring="Beide Warps aktiv, kein Aliasing-Anstieg >10dB")

_reg("osc_warp_dual_mirror_quantize", "O13-Warp",
     dict(osc=WAVE_SAW), note=NOTE_C4, dur=1.5,
     extra={"osc1_warp1_mode": 3, "osc1_warp1_amount": 0.5,
            "osc1_warp2_mode": 5, "osc1_warp2_amount": 0.45},
     desc="Dual-Warp: Mirror → Quantize",
     scoring="Puls-artig + Lo-Fi, beide Warps klar wirksam")

_reg("osc_warp_dual_pwm_clip", "O13-Warp",
     dict(osc=WAVE_SAW), note=NOTE_C4, dur=1.5,
     extra={"osc1_warp1_mode": 4, "osc1_warp1_amount": 0.45,
            "osc1_warp2_mode": 8, "osc1_warp2_amount": 0.4},
     desc="Dual-Warp: PWM → Clip",
     scoring="Modulierbar + Sättigung, beide Warps klar wirksam")

_reg("osc_warp_dual_return_clean", "O13-Warp",
     dict(osc=WAVE_SAW), note=NOTE_C4, dur=1.5,
     extra={"osc1_warp1_mode": 3, "osc1_warp1_amount": 0.0,
            "osc1_warp2_mode": 8, "osc1_warp2_amount": 0.0},
     desc="Dual-Warp Return-to-clean: beide Slots bypass",
     scoring="Mit nonzero Modi aber amount=0 bleibt das Signal praktisch clean")

_reg("osc_warp_dual_alias_eco", "O13-Warp",
     dict(osc=WAVE_SAW), note=NOTE_C6, dur=1.5,
     extra={"osc1_warp1_mode": 1, "osc1_warp1_amount": 0.5,
            "osc1_warp2_mode": 7, "osc1_warp2_amount": 0.3,
            "quality_tier": 0},
     desc="Dual-Warp Alias Budget (Eco): Bend+ → Fold bei C6",
     scoring="Alias-Rejection im Eco-Pfad >25dB")

_agg("O13-Warp", "quality",
     [f"osc_warp_{s}" for s, _, _ in _warp_modes] +
     [
         "osc_warp_dual_bend_fold",
         "osc_warp_dual_mirror_quantize",
         "osc_warp_dual_pwm_clip",
         "osc_warp_dual_return_clean",
         "osc_warp_dual_alias_eco",
     ],
     desc="Warp-Qualität: 10 Modi einzeln + 3 Dual-Warp Kombinationen + Return-to-clean + Alias-Budget",
     method="compare_spectra() vs. Clean Referenz, Aliasing-Check")

# ── O22-ChordPoly Vorab (2) ─────────────────────────────────
_reg("osc_chord_4note", "O22-ChordPoly",
     dict(osc=WAVE_SAW), note=[60, 64, 67, 72], dur=2.0, est=5.0,
     desc="4-stimmiger Akkord (C-E-G-C) — Polyphonie-Health-Check",
     scoring="jede Note einzeln gelesen: höchstens 1 dB neben den anderen (10 Punkte: 0,5 dB), keine fremde Note; Band-Balance")

# Sines: every note is one partial, and what a note leaves when it gives way is not hidden under the others' harmonics.
# Half the volume: five of them in phase stay clear of the output stage, which would add partials of its own.
_STEAL = {"voice_limit": 4, "env_attack": 0.005, "master_volume": _volume_for(16)}

_reg("osc_voicesteal", "O22-ChordPoly",
     dict(osc=WAVE_SINE), note=60, dur=2.4, est=5.0, extra=_STEAL,
     steps=[(0.15 + 0.15 * i, "on", k) for i, k in enumerate([60, 64, 67, 72, 76, 79])],
     desc="Stimmengrenze 4, sechs Noten nacheinander: der Bass und die drei neuesten klingen",
     scoring="genau diese vier Noten; beim Weichen nicht mehr als Blende und Attack selbst hinterlassen")


# ══════════════════════════════════════════════════════════════
# PHASE 2: CrossMod (O11) — 6 Tests
# ══════════════════════════════════════════════════════════════

# ── O11-CrossMod (6) ────────────────────────────────────────
# Two sines. Oscillator 1 modulates and is not heard itself (level 0: the
# modulation takes it before its level); oscillator 2 or 3 is heard, an octave
# and a semitone up (2.119 to 1), so that every line stands alone. At C6 the
# lowest of them is at 124 Hz: at C4 one only 7 dB under the strongest was at
# 31 Hz, where the coupling of an audio interface already takes from it.
# (name, oscillator heard, osc*_xmod_mode, amount, what it is)
_xmod_configs = [
    ("off", 2, 0, 0.0, "aus: nur der Ton von OSC2, nichts von OSC1"),
    ("pm", 2, 1, 0.3, "Phase, mittel (Hub 0,94 rad)"),
    ("pm_deep", 3, 1, 0.8, "Phase an OSC3, tief (Hub 2,5 rad)"),
    ("rm", 2, 2, 0.5, "Ring, halb"),
    ("rm_full", 3, 2, 1.0, "Ring an OSC3, ganz: der Träger verschwindet"),
    ("am", 2, 3, 0.5, "Amplitude, halb"),
]
for suffix, heard, xmod_mode, amount, desc in _xmod_configs:
    _reg(f"osc_xmod_{suffix}", "O11-CrossMod",
         dict(osc=WAVE_SINE), note=NOTE_C6, dur=2.0,
         extra={"osc_level": 0.0, f"osc{heard}_waveform": WAVE_SINE, f"osc{heard}_level": 1.0,
                f"osc{heard}_octave": 1, f"osc{heard}_detune": 100.0,
                f"osc{heard}_xmod_mode": xmod_mode, f"osc{heard}_xmod_amount": amount},
         desc=desc, scoring="Jede Linie höchstens 0,5 dB neben ihrem gerechneten Pegel (10 Punkte: 0,1 dB), "
                            "jede fremde 90 dB unter der stärksten (10 Punkte: 100 dB)")

_agg("O11-CrossMod", "quality",
     [f"osc_xmod_{s}" for s, *_ in _xmod_configs],
     desc="Cross-Modulation (PM/RM/AM): jede Seitenlinie mit ihrem gerechneten Pegel",
     method="cross_mod_lines: Besselreihe und Ringgesetz gegen das Spektrum zweier Sinustöne")


# ══════════════════════════════════════════════════════════════
# PHASE 3: Unison (O14) — 10 Tests
# ══════════════════════════════════════════════════════════════

# ── O14-Unison (11) ─────────────────────────────────────────
_uni_configs = [
    ("1_default", 1, 0, 0.5, 0, NOTE_C4, "1 Voice — Mono Baseline"),
    ("2_default", 2, 50, 0.5, 0, NOTE_C4, "2 Voices — minimaler Detune"),
    ("4_default", 4, 50, 0.5, 0, NOTE_C4, "4 Voices — Standard"),
    ("8_default", 8, 50, 0.8, 0, NOTE_C4, "8 Voices — Supersaw Standard"),
    ("16_default", 16, 50, 0.8, 0, NOTE_C4, "16 Voices — Maximum"),
    ("8_spread0", 8, 50, 0.0, 0, NOTE_C4, "8 Voices, Spread=0 — Mono-Check"),
    ("8_exp", 8, 50, 0.8, 1, NOTE_C4, "8 Voices, Exponential Curve — JP-8000 Stil"),
    ("8_para", 8, 50, 0.8, 2, NOTE_C4, "8 Voices, Parabolic Curve — Vital Stil"),
    ("16_highnote", 16, 50, 0.8, 0, NOTE_C7, "16 Voices bei C7 — Alias-Stress"),
    ("8_mono", 8, 50, 0.8, 0, NOTE_C4, "8 Voices — Mono-Kompatibilitäts-Check"),
]
for suffix, count, detune, spread, curve, note, desc in _uni_configs:
    _reg(f"osc_uni_{suffix}", "O14-Unison",
         dict(osc=WAVE_SAW), note=note, dur=2.0, est=5.0,
         extra={"osc1_uni_count": count, "osc1_uni_detune": detune,
                "osc1_uni_spread": spread, "osc1_uni_curve": curve},
         desc=desc,
         scoring="Jede Stimme einzeln gegen das Unison-Gesetz: höchstens 1 dB in Pegel und Seite, ein Zehntel des Abstands zur Nachbarstimme in der Tonhöhe (10 Punkte: 0,5 dB, ein Zwanzigstel)")

# The same unison on oscillator 2 alone. Its voices used to be summed first and then panned and weighted once more for
# each of them: no width, and 3 to 10.5 dB too loud.
_reg("osc_uni_8_osc2", "O14-Unison",
     dict(osc=WAVE_SAW), note=NOTE_C4, dur=2.0, est=5.0,
     extra={"osc1_level": 0.0, "osc2_waveform": WAVE_SAW, "osc2_level": 1.0,
            "osc2_uni_count": 8, "osc2_uni_detune": 50, "osc2_uni_spread": 0.8, "osc2_uni_curve": 0},
     wanted={"unison_on": 2},
     desc="8 Voices auf Oszillator 2 allein: jede wie auf Oszillator 1",
     scoring="wie die übrigen: jede Stimme einzeln gegen das Unison-Gesetz in Pegel, Seite und Tonhöhe")

_agg("O14-Unison", "quality",
     [f"osc_uni_{s}" for s, *_ in _uni_configs] + ["osc_uni_8_osc2"],
     desc="Unison mit 1 bis 16 Stimmen: jede an ihrem Platz in Pegel, Tonhöhe und Panorama, drei Kurven, hohe Note",
     method="unison_voices: Linien der Stimmen an den höchsten trennbaren Teiltönen, links und rechts; Breite und Mono-Verlust nur als Anzeige")


# ══════════════════════════════════════════════════════════════
# PHASE 4: WT + FM (O15-O16) — 16 Tests
# ══════════════════════════════════════════════════════════════

# ── O15-Wavetable (5) ───────────────────────────────────────
_wt_configs = [
    ("frame0", 0.0, NOTE_C4, "WT Frame 0 — Anfang der Tabelle"),
    ("frame100", 1.0, NOTE_C4, "WT Frame 100% — Ende"),
    ("mip_high", 0.5, NOTE_C7, "WT bei hoher Note — Mip-Level Test"),
]
for suffix, frame, note, desc in _wt_configs:
    _reg(f"osc_wt_{suffix}", "O15-Wavetable",
         dict(osc=ENGINE_WT), note=note, dur=2.0,
         extra={"wt_frame_pos": frame},
         desc=desc, scoring="Click-Freiheit, Morph-Smoothness, kein Mip-Zipper")

# A table of the user's: one key frame, its series set by its parameters (217 the table read, 218 its key
# frames, from 700 its partials), or read from a file by the import of the UI (core/wav_import.py).
# No partial swings the other way round: a bar of the editor sets its size alone, and sizes are what is read.
WT_CUSTOM_SERIES = [0.6, 0.0, 0.45, 0.3, 0.0, 0.0, 0.2, 0.0, 0.0, 0.0, 0.12]
WT_IMPORT_SERIES = [0.4, 0.3, 0.0, 0.2, 0.0, 0.1]
for suffix, series, desc in (("custom", WT_CUSTOM_SERIES, "WT Custom Table — eigenes Schlüsselbild über seine Parameter"),
                             ("import", WT_IMPORT_SERIES, "WT Import — WAV-Datei, gelesen vom Import des UI")):
    _reg(f"osc_wt_{suffix}", "O15-Wavetable", dict(osc=ENGINE_WT), note=45, dur=2.0,
         extra={217: 1, 218: 1, "wt_frame_pos": 0.0}, wanted={"series": series}, not_built=NOT_BUILT.get(f"osc_wt_{suffix}"),
         desc=desc, scoring="die Teiltöne der gesetzten Reihe")

_agg("O15-Wavetable", "quality",
     [f"osc_wt_{s}" for s, _, _, _ in _wt_configs] + ["osc_wt_custom", "osc_wt_import"],
     desc="Wavetable-Qualität: saubere Frame-Enden, Mip, Custom/Import",
     method="detect_clicks() + Spectral Continuity über Chunks")

# ── O15b-WTStability (3) — harsh waveform stability ─────────
# WP-185: Separate tests for frame positions that blend harsh waveforms
# (saw/square). These have periodic steep slopes (Gibbs phenomenon) that
# the O15 click detector correctly flags but which are NOT DSP bugs.
# O15b uses spectral stability + cycle consistency instead of click detection.
_wt_harsh_configs = [
    ("frame50", 0.5, NOTE_C4, "WT Frame 50% — 50% Saw/Square blend, spectral stability"),
]
for suffix, frame, note, desc in _wt_harsh_configs:
    _reg(f"osc_wt_{suffix}", "O15b-WTStability",
         dict(osc=ENGINE_WT), note=note, dur=2.0,
         extra={"wt_frame_pos": frame},
         desc=desc, scoring="Spectral-Stability, Cycle-Consistency, Signal-Presence")

# The position from one end of the factory table to the other, travelling (215), while a note is held.
WT_COURSE_AT_S = 0.4  # after the note
for suffix, seconds, desc in (("morph_slow", 2.0, "WT Morph langsam: in 2 s durch die Tabelle"),
                              ("morph_fast", 0.1, "WT Morph schnell: in 0,1 s durch die Tabelle")):
    _reg(f"osc_wt_{suffix}", "O15b-WTStability", dict(osc=ENGINE_WT), note=45, dur=0.15 + WT_COURSE_AT_S + seconds + 0.4, est=6.0,
         extra={"wt_frame_pos": 0.0, 215: 1},
         steps=[(0.15, "on", 45), (0.15 + WT_COURSE_AT_S, "course", "wt_frame_pos", 0.0, 1.0, seconds)],
         wanted={"course": (WT_COURSE_AT_S, seconds)}, desc=desc,
         scoring="Teiltöne und Pegel gegen das Modell des Transports" + ("; kein Sprung zwischen zwei Perioden" if seconds >= 1.0 else ""))

_agg("O15b-WTStability", "quality",
     [f"osc_wt_{s}" for s, _, _, _ in _wt_harsh_configs] + ["osc_wt_morph_slow", "osc_wt_morph_fast"],
     desc="Wavetable Harsh Waveform Stability: Saw/Square midpoint blends",
     method="Spectral Centroid Stability + Cycle-to-Cycle RMS Consistency")

# ── O15c-WTShape (4) and O15d-WTAlias (1) — what WP-183 measured and main did not (#409) ──
# Each test is held against a reference recording of its own: the same
# sound without the fold, or without the spread.
WT_SHAPE_REFERENCES = {
    "osc_wt_fold_warp": "osc_wt_nowarp",
    "osc_wt_uni_spread": "osc_wt_uni_nospread",
}
_reg("osc_wt_nowarp", "O15c-WTShape",
     dict(osc=ENGINE_WT), note=NOTE_C4, dur=1.5,
     extra={"wt_frame_pos": 0.0},
     desc="WT Frame 0 ohne Warp — Referenz für Fold", scoring="Referenz", role="baseline")
_reg("osc_wt_fold_warp", "O15c-WTShape",
     dict(osc=ENGINE_WT), note=NOTE_C4, dur=1.5,
     extra={"wt_frame_pos": 0.0, "osc1_warp1_mode": 7, "osc1_warp1_amount": 0.5},
     desc="WT Frame 0 mit Fold-Warp", scoring="Größte Teiltonverschiebung gegen die Referenz ohne Warp: >20dB=10, >12dB=9, >6dB=8")
_reg("osc_wt_uni_nospread", "O15c-WTShape",
     dict(osc=ENGINE_WT), note=NOTE_C4, dur=2.0, est=5.0,
     # At the start of the table: around its middle the frames go in a
     # straight line and voices spread to both sides average to the frame
     # between them. Here the spread can only reach into the table.
     extra={"wt_frame_pos": 0.0, "osc1_uni_count": 4, "osc1_uni_detune": 10, "wt_table_spread": 0.0},
     desc="WT 4 Unison-Voices am Tabellenanfang, Table Spread 0 — Referenz", scoring="Referenz", role="baseline")
_reg("osc_wt_uni_spread", "O15c-WTShape",
     dict(osc=ENGINE_WT), note=NOTE_C4, dur=2.0, est=5.0,
     extra={"wt_frame_pos": 0.0, "osc1_uni_count": 4, "osc1_uni_detune": 10, "wt_table_spread": 1.0},
     desc="WT 4 Unison-Voices am Tabellenanfang, Table Spread 1 — jede Stimme liest einen anderen Frame",
     scoring="Größte Teiltonverschiebung gegen die Referenz ohne Spread: >20dB=10, >12dB=9, >6dB=8")
_agg("O15c-WTShape", "quality",
     ["osc_wt_nowarp", "osc_wt_fold_warp", "osc_wt_uni_nospread", "osc_wt_uni_spread"],
     desc="Wavetable: Fold-Warp und Table Spread verändern den Klang messbar",
     method="Pegel der Teiltöne 2 bis 16 gegen den Grundton, verglichen mit der jeweiligen Referenzaufnahme")

_reg("osc_wt_alias_c7", "O15d-WTAlias",
     dict(osc=ENGINE_WT), note=NOTE_C7, dur=2.0,
     extra={"wt_frame_pos": 1.0 / 3.0},
     desc="WT bei C7 auf dem Säge-Frame — Aliasing-Rejection",
     scoring="measure_aliasing(): >90dB=10, >75dB=9; darunter durchgefallen")
_agg("O15d-WTAlias", "quality", ["osc_wt_alias_c7"],
     desc="Wavetable: Aliasing-Rejection bei C7 mit harter Schwelle",
     method="measure_aliasing() auf dem Steady-State")

# ── O16-FM (9) ──────────────────────────────────────────────
_fm_configs = [
    ("1to1", 1.0, 0.3, "FM 1:1 — Grundton + Seitenbänder"),
    ("2to1", 2.0, 0.3, "FM 2:1 — Oktave, klassischer FM"),
    ("3to1", 3.0, 0.3, "FM 3:1 — Quinte+Oktave"),
    ("7to1", 7.0, 0.2, "FM 7:1 — metallisch, Bell-artig"),
    ("feedback", 1.0, 0.5, "FM Feedback — Self-Modulation"),
    ("matrix", 2.0, 0.3, "FM Matrix — 3-Op Routing"),
    ("bell", 7.0, 0.15, "FM Bell — DX7 Bell Sweet Spot"),
    ("sweet", 3.5, 0.2, "FM Sweet Spot — irrationales Ratio"),
]
for suffix, ratio, level, desc in _fm_configs:
    _reg(f"osc_fm_{suffix}", "O16-FM",
         dict(osc=6), note=NOTE_C4, dur=2.0,  # osc_engine=6 = FM (WP-184: UI sends 6)
         extra={"fm_ratio_1": ratio, "fm_level_1": level,
                "fm_ratio_2": ratio, "fm_level_2": level,
                "fm_level_3": 1.0, "fm_matrix_02": level},
         desc=desc, scoring="Ratio-Accuracy, Sideband-Position, Pitch-Stabilität")

# Two oscillators play the same operators, the second an octave higher. At a ratio of 2 the lines of the first are the odd
# multiples of its note and those of the second the odd multiples of the octave: none falls on another. The three
# oscillators used to share one set of operators, and the second did not hear of its octave.
_reg("osc_fm_two_octaves", "O16-FM",
     dict(osc=6), note=NOTE_C4, dur=2.0,
     extra={"osc2_waveform": 6, "osc2_level": 1.0, "osc2_octave": 1,
            "fm_ratio_1": 2.0, "fm_level_1": 0.3, "fm_ratio_2": 2.0, "fm_level_2": 0.3,
            "fm_level_3": 1.0, "fm_matrix_02": 0.3},
     wanted={"fm_pair": 2.0},
     desc="FM auf Oszillator 1 und eine Oktave höher auf Oszillator 2: beide klingen, jeder auf seiner Tonhöhe",
     scoring="Linien 1, 3 und 5 beider Oszillatoren: höchstens 1 dB verschieden = 9, 0,5 dB = 10")

_agg("O16-FM", "quality",
     [f"osc_fm_{s}" for s, _, _, _ in _fm_configs] + ["osc_fm_two_octaves"],
     desc="FM-Synthese Qualität: Ratios, Feedback, Bell, Sweet Spots",
     method="find_spectral_peaks() für Sideband + Ratio-Verifikation")


# ══════════════════════════════════════════════════════════════
# PHASE 5: Noise/Sub/Phase/Stereo/Perf (O17-O21) — 21 Tests
# ══════════════════════════════════════════════════════════════

# ── O17-Noise (5) ───────────────────────────────────────────
_noise_configs = [
    ("white", 0, 0, "White Noise — flaches Spektrum"),
    ("pink", 1, -3, "Pink Noise — -3dB/Oktave"),
    ("brown", 2, -6, "Brown Noise — -6dB/Oktave"),
    ("stereo", 0, 0, "White Noise Stereo — dekorrelierte Kanäle"),
    ("keytrack", 0, 0, "White Noise mit Keytrack — Frequenz folgt Note"),
]
for suffix, color, expected_slope, desc in _noise_configs:
    extra = {"noise_color": color}
    if suffix == "stereo":
        extra["noise_stereo"] = 1
    elif suffix == "keytrack":
        extra["noise_keytrack"] = 1.0
    _reg(f"osc_noise_{suffix}", "O17-Noise",
         dict(osc=WAVE_NOISE), note=NOTE_C4, dur=2.0, extra=extra,
         desc=desc, scoring=f"Steigung {expected_slope} dB/Oktave über sechs Oktavbänder 250 Hz–16 kHz: 9 bis 0,3, "
                            f"Bänder höchstens 0,5 dB neben der Geraden; Stereo: Korrelation 9 bis 0,05, 10 bis 0,02")

_agg("O17-Noise", "quality",
     [f"osc_noise_{s}" for s, _, _, _ in _noise_configs],
     desc="Noise-Generator Qualität: Farbspektrum, Stereo, Keytrack",
     method="measure_slope() für Farb-Verifikation, Stereo-Dekorrelation")

# ── O18-SubOsc (4) ──────────────────────────────────────────
_sub_configs = [
    ("sine", 0, 0, "Sub Sine — reine Subfrequenz"),         # 0 = -1 oct
    ("sq", 1, 0, "Sub Square — kräftiger Sub"),              # 0 = -1 oct
    ("tri", 2, 0, "Sub Triangle — weicher Sub"),             # 0 = -1 oct
    ("oct2", 0, 1, "Sub Sine -2 Oktaven — tiefer Sub"),     # 1 = -2 oct
]
for suffix, shape, octave, desc in _sub_configs:
    _reg(f"osc_sub_{suffix}", "O18-SubOsc",
         dict(osc=WAVE_SAW), note=48, dur=1.5,  # C3
         extra={"sub_level": 1.0, "sub_shape": shape, "sub_octave": octave,
                "osc1_level": 0.0},
         desc=desc, scoring="Signal vorhanden, korrekter Spektral-Fingerabdruck")

_agg("O18-SubOsc", "quality",
     [f"osc_sub_{s}" for s, _, _, _ in _sub_configs],
     desc="Sub-Oszillator: Shapes, Oktaven, Spektral-Charakter",
     method="Spectral Centroid + RMS pro Shape")

# ── O19-Phase (4) ───────────────────────────────────────────
_phase_configs = [
    ("fixed", 0, "Fixed Phase — deterministischer Start"),
    ("random", 1, "Random Phase — zufälliger Start"),
    ("free", 2, "Free-Running — kein Reset bei Note-On"),
    ("retrigger", 0, "Retrigger Consistency — 2 Takes vergleichen"),
]
for suffix, mode, desc in _phase_configs:
    _reg(f"osc_phase_{suffix}", "O19-Phase",
         dict(osc=WAVE_SAW), note=NOTE_C4, dur=1.5,
         extra={"phase_mode": mode},
         desc=desc, scoring="Retrigger <1 Sample=9, <5=8")

_agg("O19-Phase", "hard",
     [f"osc_phase_{s}" for s, _, _ in _phase_configs],
     desc="Phase-Reset Genauigkeit und Konsistenz",
     method="Cross-Korrelation zwischen Takes für Retrigger-Jitter")

# ── O20-Stereo (4) ──────────────────────────────────────────
_stereo_configs = [
    ("pan_law", WAVE_SAW, {"osc1_pan": 0.75}, "Pan Law — 75% rechts, L/R-Ratio prüfen"),
    ("mono", WAVE_SAW, {"osc1_pan": 0.0}, "Mono-Kompatibilität — Center, L+R Summe"),
    ("wide", WAVE_SAW, {"osc1_uni_count": 4, "osc1_uni_detune": 30, "osc1_uni_spread": 1.0},
     "Stereo Wide — Unison für Breite"),
    ("decorr", WAVE_NOISE, {"noise_stereo": 1}, "Stereo Decorrelation — dekorreliertes Noise"),
]
for suffix, wave, extra, desc in _stereo_configs:
    _reg(f"osc_stereo_{suffix}", "O20-Stereo",
         dict(osc=wave), note=NOTE_C4, dur=1.5, extra=extra,
         desc=desc, scoring="Width, Mono-Loss, ICC")

_agg("O20-Stereo", "quality",
     [f"osc_stereo_{s}" for s, _, _, _ in _stereo_configs],
     desc="Stereo-Verhalten: Pan Law, Mono-Compat, Breite, Dekorrelation",
     method="Stereo-Width + Mono-Summe messen")

# ── O21-Perf (4) ────────────────────────────────────────────
_perf_configs = [
    ("cpu", NOTE_C4, None, "CPU-Last bei Standard-Patch"),
    ("16voice", [36, 39, 43, 48, 51, 55, 60, 63, 67, 72, 75, 79, 84, 87, 91, 96], {"master_volume": _volume_for(16)},
     "16 Voices gleichzeitig — Stress"),
    ("denormal", NOTE_C4, None, "Denormal Check — Silence nach Release"),
    ("quality_ultra", NOTE_C4, {"quality_tier": 2}, "Quality Ultra (4x OS) — CPU + Qualität"),
]
for suffix, note, extra, desc in _perf_configs:
    _reg(f"osc_perf_{suffix}", "O21-Perf",
         dict(osc=WAVE_SAW), note=note, dur=3.0, est=6.0, extra=extra,
         desc=desc, scoring="Keine Clicks, kein NaN, RMS stabil")

_agg("O21-Perf", "quality",
     [f"osc_perf_{s}" for s, _, _, _ in _perf_configs],
     desc="Performance: CPU, 16-Voice, Denormal, Quality Tiers",
     method="Health-Check + CPU-Load; largest step between the partials where one note is held (cpu, quality_ultra)")


# ══════════════════════════════════════════════════════════════
# PHASE 6-7: Robustheit (O22 Rest, O23-O28) — 25 Tests
# ══════════════════════════════════════════════════════════════

# ── O22-ChordPoly Rest (4) ──────────────────────────────────
_reg("osc_chord_8note", "O22-ChordPoly",
     dict(osc=WAVE_SAW), note=[48, 52, 55, 60, 64, 67, 72, 76], dur=2.0, est=5.0,
     extra={"master_volume": _volume_for(8)},
     desc="8-stimmiger Akkord — Polyphonie-Stress",
     scoring="jede Note einzeln gelesen: höchstens 1 dB neben den anderen (10 Punkte: 0,5 dB), keine fremde Note; Band-Balance")

_reg("osc_chord_uni_chord", "O22-ChordPoly",
     dict(osc=WAVE_SAW), note=[60, 64, 67, 72], dur=2.0, est=5.0,
     # 16 voices sound: their level is that of four, their peaks are those
     # of sixteen (a sum of independent detuned saws). At 0.8 one sample of
     # 2 s reached 0.98, the output stage worked, and the recording was
     # marked [CLIP] (chain 2026-11-30). Turned down for 16, as O21 is.
     extra={"osc1_uni_count": 4, "osc1_uni_detune": 30, "master_volume": _volume_for(16)},
     desc="4-stimmig + Unison 4 — 16 effektive Stimmen",
     scoring="Kein Matsch, stabile Breite")

_reg("osc_chord_steal_fast", "O22-ChordPoly",
     dict(osc=WAVE_SINE), note=60, dur=2.0, extra=_STEAL,
     steps=[(0.15 + 0.03 * i, "on", k) for i, k in enumerate([60, 64, 67, 72, 76, 79, 84, 88])],
     desc="Stimmengrenze 4, acht Noten im Abstand von 30 ms: vier geben nach, während die nächsten kommen",
     scoring="der Bass und die drei neuesten; beim Weichen nicht mehr als Blende und Attack selbst hinterlassen")

# Three keys, each struck while the one before is held and let go 100 ms after the next.
LEGATO_KEYS = ((0.15, 60), (0.75, 67), (1.35, 72))
_reg("osc_chord_legato", "O22-ChordPoly",
     dict(osc=WAVE_SINE), note=NOTE_C4, dur=2.0,
     extra={287: 2, "env_attack": 0.05, "env_decay": 0.2, "env_sustain": 0.5},  # voice_mode: legato
     steps=sorted([(at, "on", key) for at, key in LEGATO_KEYS]
                  + [(after + 0.1, "off", key) for (_, key), (after, _) in zip(LEGATO_KEYS, LEGATO_KEYS[1:])]),
     desc="Legato: C4, G4, C5 überlappend, eine Stimme",
     scoring="jede Taste auf ihrer Tonhöhe; der Pegel bleibt beim Wechsel stehen (die Hüllkurve beginnt nicht neu)")

_agg("O22-ChordPoly", "quality",
     ["osc_chord_4note", "osc_voicesteal", "osc_chord_8note",
      "osc_chord_uni_chord", "osc_chord_steal_fast", "osc_chord_legato"],
     desc="Polyphonie und Akkord-Qualität: 4/8-stimmig, Unison, Voice-Steal, Legato",
     method="Jede Note einzeln (chord_notes) + Band-Balance + Click-Detection + Health-Check")

# ── O23-EngineSwitch (3) ────────────────────────────────────
# Use a stable carrier patch so the metric measures the runtime engine switch
# itself, not stale FM routing or steady-state saw discontinuities.
_engswitch_fm_clean = {
    "fm_ratio_1": 1.0,
    "fm_ratio_2": 1.0,
    "fm_ratio_3": 1.0,
    "fm_level_1": 0.0,
    "fm_level_2": 0.0,
    "fm_level_3": 1.0,
    "fm_feedback": 0.0,
    "fm_matrix_00": 0.0,
    "fm_matrix_01": 0.0,
    "fm_matrix_02": 0.0,
    "fm_matrix_10": 0.0,
    "fm_matrix_11": 0.0,
    "fm_matrix_12": 0.0,
    "fm_matrix_20": 0.0,
    "fm_matrix_21": 0.0,
    "fm_matrix_22": 0.0,
}
_engswitch_base = {
    "osc1_warp1_mode": 0,
    "osc1_warp1_amount": 0.0,
    "wt_frame_pos": 0.0,
    "wt_table_spread": 0.0,
    **_engswitch_fm_clean,
}
_engswitch_paths = [
    ("va_wt", [WAVE_SINE, ENGINE_WT], "VA(sine)→WT unter sustained MIDI"),
    ("wt_fm", [ENGINE_WT, ENGINE_FM], "WT→FM(sine patch) unter sustained MIDI"),
    ("fm_va", [ENGINE_FM, WAVE_SINE], "FM(sine patch)→VA(sine) unter sustained MIDI"),
]
for suffix, engines, desc in _engswitch_paths:
    _reg(f"osc_engswitch_{suffix}", "O23-EngineSwitch",
         dict(osc=engines[0]), note=NOTE_C4, dur=3.0, est=6.0,
         extra={**_engswitch_base, "engine_switch_to": engines[1]},
         desc=desc, scoring="0 Clicks, 0 DC-Jump, kein NaN")

_agg("O23-EngineSwitch", "hard",
     [f"osc_engswitch_{s}" for s, _, _ in _engswitch_paths],
     desc="Engine-Switch Transient-Freiheit unter sustained MIDI",
     method="detect_clicks() + DC-Jump zwischen Hälften messen")

# ── O24-MPECombo (4, and the take they are held against) ─────
# Two notes of three unison voices in 19 equal steps to the octave, the filter
# moved by the LFO throughout. The note on channel 2 is played with
# expression, twice; the one on channel 3 must not hear of it.
MPE_KEYS = (60, 88)                  # 28 steps apart (2.78): no partial in common, at rest or bent
MPE_HZ = tuple(440.0 * 2.0 ** ((key - 69) / 19.0) for key in MPE_KEYS)
MPE_DETUNE_CT = (0.0, 12.0, -12.0)   # 3 voices, the spread linear
MPE_AT = (0.15, 1.15, 2.15)          # the notes, the first and the second change
MPE_PRESSURE_AMOUNT, MPE_SLIDE_AMOUNT, MPE_BEND_RANGE_ST = 1.0, 0.5, 48.0
_mpe_setup = {
    "osc1_uni_count": 3, "osc1_uni_detune": MPE_DETUNE_CT[1], "osc1_uni_curve": 0, "osc1_uni_spread": 0.0,
    293: 1, 294: MPE_BEND_RANGE_ST,  # MPE on, its bend range
    28: 0.0, "filter_cutoff": 6000.0,
    51: 2.5, 52: 1.0, 55: 1,         # LFO 1: two periods in each stretch that is read, started by the key
    220: 0, 221: 0, 222: 0.15,       # LFO 1 to the cutoff
    223: 5, 224: 3, 225: MPE_PRESSURE_AMOUNT,  # pressure to the level
    226: 16, 227: 3, 228: MPE_SLIDE_AMOUNT,    # slide to the level
    "master_volume": 0.3,            # six saws at twice their level stay clear of the output stage
}
_MPE_REST = {"bend": 0.0, "pressure": 0, "slide": 64}
_mpe_configs = [
    # what channel 2 plays at the first and at the second change
    ("plain", {}, {}, "MPE, kein Ausdruck: das Maß für die vier anderen"),
    ("pressure", {"pressure": 127}, {"pressure": 64}, "MPE Pressure auf den Pegel: ganz gedrückt, dann halb"),
    ("slide", {"slide": 127}, {"slide": 0}, "MPE Slide (CC 74) auf den Pegel: ganz oben, dann ganz unten"),
    ("bend", {"bend": 3.0}, {"bend": 1.63}, "MPE Bend: +3 Halbtöne, dann +1,63"),
    # The level of both together stays between 0 and 2, where the engine holds it.
    ("combo", {"bend": 3.0, "pressure": 32, "slide": 127}, {"bend": 1.63, "pressure": 96, "slide": 0},
     "Pressure, Slide und Bend zugleich"),
]


def _mpe_messages(play: dict) -> list[bytes]:
    out = []
    if "bend" in play:
        out.append(mw.pitch_bend(2, mw.bend_value(play["bend"], MPE_BEND_RANGE_ST)))
    if "pressure" in play:
        out.append(mw.channel_pressure(2, play["pressure"]))
    if "slide" in play:
        out.append(mw.control(2, 74, play["slide"]))
    return out


def _mpe_wanted(play: dict) -> tuple[float, float]:
    """(cents, dB) of the note played, as the engine reads what was sent."""
    at = {**_MPE_REST, **play}
    cents = 100.0 * mw.bend_semitones(mw.bend_value(at["bend"], MPE_BEND_RANGE_ST), MPE_BEND_RANGE_ST)
    # -1 to 1 about the rest of controller 74, 64: in 64 steps below it and in 63 above (slide_of, src/engine/mpe.zig).
    slide = at["slide"] / 64.0 - 1.0 if at["slide"] <= 64 else (at["slide"] - 64) / 63.0
    level = 1.0 + MPE_PRESSURE_AMOUNT * at["pressure"] / 127.0 + MPE_SLIDE_AMOUNT * slide
    if not 0.0 < level <= 2.0:
        raise ValueError(f"{play}: a level of {level:g} lies outside what the engine plays (0 to 2)")
    return cents, 20.0 * math.log10(level)


for suffix, first, second, desc in _mpe_configs:
    _reg(f"osc_mpe_{suffix}", "O24-MPECombo",
         dict(osc=WAVE_SAW), note=list(MPE_KEYS), dur=MPE_AT[0] + 3.1, est=6.0, extra=_mpe_setup, tuning="19-EDO",
         role="baseline" if suffix == "plain" else "test",
         steps=[(MPE_AT[0] - 0.05, "midi", *mw.mpe_configuration(1, 15), *_mpe_messages(_MPE_REST)),
                (MPE_AT[0], "midi", mw.note_on(2, MPE_KEYS[0], 100), mw.note_on(3, MPE_KEYS[1], 100)),
                *[(at, "midi", *_mpe_messages(play)) for at, play in zip(MPE_AT[1:], (first, second)) if play],
                (MPE_AT[0] + 3.0, "midi", mw.note_off(2, MPE_KEYS[0]), mw.note_off(3, MPE_KEYS[1]), *_mpe_messages(_MPE_REST))],
         wanted={"hz": MPE_HZ, "detune_ct": MPE_DETUNE_CT, "played": [_mpe_wanted(play) for play in ({}, first, second)]},
         desc=desc, scoring="die gespielte Note auf Tonhöhe und Pegel des Ausdrucks, die andere unbewegt")

_agg("O24-MPECombo", "quality",
     [f"osc_mpe_{s}" for s, *_ in _mpe_configs if s != "plain"],
     desc="MPE mit Unison, 19-EDO und bewegtem Filter: Pressure, Slide, Bend, alle drei",
     method="Tonhöhe und Pegel jeder Note in drei Abschnitten (analyzers/expression.py)")

# ── O25-DCTrap (3) ──────────────────────────────────────────
_dctrap_configs = [
    ("fold", {"osc1_warp1_mode": 7, "osc1_warp1_amount": 0.8},
     "Fold mit hohem Amount — asymmetrische Wellenform erzeugt DC"),
    ("uni_rm", {"osc1_uni_count": 8, "osc2_waveform": WAVE_SAW,
                "osc2_level": 1.0, "osc2_xmod_mode": 2, "osc2_xmod_amount": 0.5},
     "Unison + Ring Mod — Kombination kann DC erzeugen"),
    ("combo", {"osc1_warp1_mode": 7, "osc1_warp1_amount": 0.6,
               "osc1_uni_count": 4, "osc2_waveform": WAVE_SAW,
               "osc2_level": 1.0, "osc2_xmod_mode": 2, "osc2_xmod_amount": 0.3},
     "Fold + Unison + RM — maximaler DC-Trap Stress"),
]
for suffix, extra, desc in _dctrap_configs:
    _reg(f"osc_dctrap_{suffix}", "O25-DCTrap",
         dict(osc=WAVE_SAW), note=NOTE_C4, dur=2.0, extra=extra,
         desc=desc, scoring="DC <0.001=9, LF-Buildup <-40dB")

_agg("O25-DCTrap", "hard",
     [f"osc_dctrap_{s}" for s, _, _ in _dctrap_configs],
     desc="DC-Trap: asymmetrische Operationen dürfen keinen DC erzeugen",
     method="np.mean() für DC + HP-Filter für LF-Buildup")

# ── O26-BufSizeSens (4) ────────────────────────────────────
for bufsz in [32, 64, 128, 256]:
    _reg(f"osc_bufsz_{bufsz}", "O26-BufSizeSens",
         dict(osc=WAVE_SAW), note=NOTE_C4, dur=2.0,
         extra={"buffer_size": bufsz},
         desc=f"Buffer Size {bufsz} Samples — gleicher Patch, andere Block-Größe",
         scoring="0 Clicks, gleicher Sound wie bei 128")

_agg("O26-BufSizeSens", "hard",
     [f"osc_bufsz_{b}" for b in [32, 64, 128, 256]],
     desc="Buffer-Size Sensitivität: gleicher Patch bei verschiedenen Block-Größen",
     method="Click-Detection + Spectral-Vergleich zwischen Größen")

# ── O27-SampleRateSens (3) ──────────────────────────────────
for sr in [44100, 48000, 96000]:
    _reg(f"osc_sr_{sr}", "O27-SampleRateSens",
         dict(osc=WAVE_SAW), note=NOTE_C7, dur=1.5,
         extra={"sample_rate": sr},
         desc=f"Sample Rate {sr}Hz bei C7 — Aliasing-Verhalten",
         scoring="Aliasing innerhalb Budget pro Sample Rate")

_agg("O27-SampleRateSens", "quality",
     [f"osc_sr_{sr}" for sr in [44100, 48000, 96000]],
     desc="Sample-Rate Sensitivität: Aliasing bei verschiedenen Raten",
     method="measure_aliasing() bei C7, Vergleich zwischen Raten")

# ── O28-QuantizeMotion (2) ──────────────────────────────────
_reg("osc_quantize_sweep", "O28-QuantizeMotion",
     dict(osc=WAVE_SAW), note=NOTE_C4, dur=2.0,
     extra={"osc1_warp1_mode": 5, "osc1_warp1_amount": 0.5},
     desc="Quantize Warp Sweep — Amount von 0→1 automiert",
     scoring="0 Clicks, kontrolliertes Lo-Fi")

_reg("osc_quantize_click", "O28-QuantizeMotion",
     dict(osc=WAVE_SAW), note=NOTE_C4, dur=2.0,
     extra={"osc1_warp1_mode": 5, "osc1_warp1_amount": 0.8},
     desc="Quantize warp held at a high amount: no step in it",
     scoring="the farthest a sample lies off its stair, and a copy off its capture: 10 up to 0.5 % of the peak, red above")

_agg("O28-QuantizeMotion", "quality",
     ["osc_quantize_sweep", "osc_quantize_click"],
     desc="Phase-Quantize Motion: Sweep und Click-Freiheit",
     method="detect_clicks() + Spectral-Continuity")


# ── Motion-PWM (WP-178 Phase 1 Pflicht) ──────────────────────
_reg("osc_motion_pwm", "O29-MotionPWM",
     dict(osc=WAVE_SAW), note=NOTE_C4, dur=3.0,
     extra={"osc1_warp1_mode": 4, "osc1_warp1_amount": 0.0},
     desc="PWM Warp Amount 0→1 über 3s — Click-Freiheit",
     scoring="0 Clicks; Schwerpunkt je 100 ms höchstens 1 % neben dem aus warp.zig gerechneten Verlauf")

_agg("O29-MotionPWM", "quality",
     ["osc_motion_pwm"],
     desc="PWM Motion: Warp-Amount Sweep ohne Clicks",
     method="detect_clicks() + warp_course.off()")

# ── Motion-WarpSweep (WP-178 Phase 1 Pflicht) ────────────────
_reg("osc_motion_warp", "O30-MotionWarp",
     dict(osc=WAVE_SAW), note=NOTE_C4, dur=3.0,
     extra={"osc1_warp1_mode": 7, "osc1_warp1_amount": 0.0},
     desc="Fold Warp Amount 0→1 über 3s — der Klang geht den gerechneten Weg",
     scoring="0 Clicks; Schwerpunkt je 100 ms höchstens 18 % neben dem aus warp.zig gerechneten Verlauf")

_agg("O30-MotionWarp", "quality",
     ["osc_motion_warp"],
     desc="Warp Motion: Fold Amount Sweep ohne Artefakte",
     method="detect_clicks() + warp_course.off()")


# ══════════════════════════════════════════════════════════════
# HELPERS — for suite runner
# ══════════════════════════════════════════════════════════════

def get_all_groups() -> list[str]:
    """Return all group names in order."""
    return sorted(AGGREGATES.keys(),
                  key=lambda k: (int(k.split("-")[0][1:]) if k[1:].split("-")[0].isdigit()
                                 else 99, k))


def get_recordings_for_group(group: str) -> list[RecordingSpec]:
    """Return all recordings for a group."""
    agg = AGGREGATES.get(group)
    if agg is None:
        return []
    return [RECORDINGS[name] for name in agg.recordings if name in RECORDINGS]


def get_result_recording_map() -> dict[str, list[str]]:
    """Map group names to their recording names (for score aggregation)."""
    # Without the takes that are not run: there is no recording of them to
    # compare. Without the references (role "baseline") as well: they are
    # left out of the group's score, and Gate D took the worst recording of
    # the group, a reference among them (#120).
    recorded = {
        name: [r for r in agg.recordings if RECORDINGS[r].not_built is None and RECORDINGS[r].role != "baseline"]
        for name, agg in AGGREGATES.items()
    }
    return {name: recordings for name, recordings in recorded.items() if recordings}


for _name, _reason in NOT_BUILT.items():
    if _name not in RECORDINGS:
        raise KeyError(f"NOT_BUILT names a recording that is not registered: {_name}")
    RECORDINGS[_name].not_built = _reason
