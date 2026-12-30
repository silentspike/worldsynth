"""Atomic Test Registry — 134 individual recordings, each independently runnable.

Each RecordingSpec defines ONE recording with its setup parameters.
AggregateSpecs define group scores computed from multiple recordings.

Usage:
    --test "dispatch_SVF"   → 1 recording, ~5s
    --test "1-Dispatch"     → 8 recordings + aggregate score
    --test "all"            → 134 recordings + all aggregates
"""
from dataclasses import dataclass, field
from typing import Callable

from .filter_limits import CHORD_FILTER, CHORD_NOTES, CHORD_OPENING
from .filter_pitch import CUTOFFS_HZ, RECORDINGS as PITCH_RECORDINGS, SINGING, recording
from .filter_quiet import RESTS, TONE_LEVEL, TONE_MIDI, among

FILTER_NAMES = ['SVF', 'Ladder', 'Comb', 'Formant', 'Phaser', 'Diode', 'K35', 'SallenKey']


@dataclass
class RecordingSpec:
    """One atomic recording = one test."""
    name: str                           # e.g. "dispatch_SVF"
    group: str                          # e.g. "1-Dispatch"
    setup: dict                         # kwargs for setup()
    note: int | list[int] = 60          # MIDI note(s)
    dur: float = 1.5                    # recording duration
    extra_setup: dict | None = None     # additional params after standard setup
    expected_dur_s: float = 4.0         # expected total time (setup+record)
    description: str = ""               # German description for this atomic test
    scoring: str = ""                   # How this test is scored


@dataclass
class AggregateSpec:
    """Group score computed from multiple recordings."""
    name: str                           # e.g. "1-Dispatch"
    gate: str                           # hard, quality, premium, digital
    recordings: list[str]               # recording names in this group
    weight: float = 0.0
    informational: bool = False
    description: str = ""               # German description for report
    method: str = ""                    # How we test + tolerance


# ══════════════════════════════════════════════════════════════
# RECORDING REGISTRY — 134 atomic tests
# ══════════════════════════════════════════════════════════════
RECORDINGS: dict[str, RecordingSpec] = {}
AGGREGATES: dict[str, AggregateSpec] = {}

# Helper to register
def _reg(name, group, setup, note=60, dur=1.5, extra=None, est=4.0, desc="", scoring=""):
    RECORDINGS[name] = RecordingSpec(
        name=name, group=group, setup=setup,
        note=note, dur=dur, extra_setup=extra, expected_dur_s=est,
        description=desc, scoring=scoring)

def _agg(name, gate, recordings, weight=0.0, info=False, desc="", method=""):
    AGGREGATES[name] = AggregateSpec(
        name=name, gate=gate, recordings=recordings,
        weight=weight, informational=info, description=desc, method=method)


# ── 1-Dispatch (8 recordings) ──
_dispatch_descs = {
    "SVF": (
        "SVF (State Variable Filter, 2-Pole, Cytomic ZDF): Referenzfilter mit sauberer Transferfunktion. "
        "12dB/oct Rolloff, symmetrische Resonanz, minimale Nichtlinearitaet.",
        "Health: Signal > -60dB, kein NaN/Clip. Gruppe: Log-Magnitude FFT aller 7 Paare, corr<0.8 = different."
    ),
    "Ladder": (
        "Ladder (Moog-Style, 4-Pole): 24dB/oct Rolloff, fette Resonanz mit Bass-Kompensation. "
        "Nichtlinearitaet im Feedback-Pfad erzeugt warme Saettigung.",
        "Health: Signal > -60dB, kein NaN/Clip. Muss sich spektral von SVF unterscheiden (4-Pole vs 2-Pole Slope)."
    ),
    "Comb": (
        "Comb (Karplus-Strong): Delay-basierter Filter mit harmonischer Struktur. "
        "Erzeugt tonale Resonanzen basierend auf der Delay-Laenge (cutoff = Grundfrequenz).",
        "Health: Signal > -60dB, kein NaN/Clip. Muss sich klar von subtraktiven Filtern unterscheiden (tonale vs Rolloff-Charakteristik)."
    ),
    "Formant": (
        "Formant (Parallel-Bandpass): 5 parallele ZDF-SVF Bandpaesse simulieren Vokalresonanzen. "
        "F1/F2/F3 Peaks bei vokalspezifischen Frequenzen.",
        "Health: Signal > -60dB, kein NaN/Clip. Muss starke Peaks im Spektrum zeigen (nicht flach wie LP-Filter)."
    ),
    "Phaser": (
        "Phaser (Allpass-Kette): Phasenverschiebung erzeugt Notches im Spektrum. "
        "Ohne LFO ist der Phaser statisch und klingt aehnlich wie ein LP-Filter.",
        "Health: Signal > -60dB. Wird vom Paarvergleich AUSGESCHLOSSEN weil statischer Allpass ohne LFO spektral zu aehnlich zu LP."
    ),
    "Diode": (
        "Diode (Roland TB-303 Style): Aggressive Nichtlinearitaet durch Dioden-Clipping im Feedback. "
        "Beissiger, scharfer Charakter mit staerkerer harmonischer Verzerrung als Ladder.",
        "Health: Signal > -60dB, kein NaN/Clip. Muss sich klar von Ladder/SVF unterscheiden (staerkere Obertöne durch Diode-NL)."
    ),
    "K35": (
        "K35 (Korg MS-20 Style): Dual-Filter (LP+HP) mit Cross-Feedback. "
        "Nasaler, charaktervoller Klang durch HP-Beimischung und Midrange-Betonung.",
        "Health: Signal > -60dB, kein NaN/Clip. HP-Anteil sollte das Spektrum von reinem LP unterscheiden."
    ),
    "SallenKey": (
        "SallenKey (Oberheim SEM Style, 2-Pole): Breitere Resonanz (k=1.7 vs SVF k=2.0), "
        "25% hoeherer Cutoff, Dioden-Nichtlinearitaet im Feedback. Silky, offener Charakter.",
        "Health: Signal > -60dB, kein NaN/Clip. Cutoff-Shift (+25%) und breitere Resonanz sollen sich im dB-Spektrum zeigen."
    ),
}
for idx, fn in enumerate(FILTER_NAMES):
    desc, scoring = _dispatch_descs.get(fn, ("", ""))
    extra = {"osc_level": 0.85} if fn == "Formant" else None
    reso = 0.7 if fn == "K35" else 0.5
    # At half the drive: at the drive's
    # rest every type is clean, and linear the diode ladder and the ladder
    # part by 1.0 to 1.5 dB of their partials only, the SVF and the
    # Sallen-Key (both two-pole) by 1.6 dB, under the 2 dB the test asks
    # (docs/models/diode_ladder.py). What sets the types apart then is the
    # curve of each, which the drive brings out.
    _reg(f"dispatch_{fn}", "1-Dispatch",
         dict(osc=1, ftype=idx, cutoff=1000, reso=reso, drive=0.5),
         extra=extra,
         desc=desc, scoring=scoring)
_agg("1-Dispatch", "hard", [f"dispatch_{n}" for n in FILTER_NAMES],
     desc="Filterdifferenzierung: Klingen alle 8 Filtertypen unterschiedlich?",
     method="Saw@1kHz durch jeden Filter (cutoff=1kHz, Standard reso=0.5; K35 bei reso=0.7 fuer den MS-20-typischen HP/LP-Charakter), Drive 0.5 (bei Drive 0 sind alle Typen sauber und linear Diode/Ladder bzw. SVF/Sallen-Key unter 2 dB verschieden, docs/models/diode_ladder.py). Je Paar die Pegel der Teiltöne (compare_partials, Gesamtpegel herausgenommen), verschieden ab 2 dB rms. Score 9: alle 28 Paare verschieden, 10: das nächste Paar 3 dB auseinander.")

# ── 2-Slope (4 recordings) ──
_slope_descs = {
    "SVF": ("SVF Slope: 2-Pole Butterworth, erwarteter Rolloff 12dB/oct. White Noise durch LP bei cutoff=1kHz, reso=0.",
            "Slope 12dB/oct ±6dB, Fit R²>0.8. Score 10: R²>0.98."),
    "Ladder": ("Ladder Slope: 4-Pole Moog-Style, erwarteter Rolloff 24dB/oct. Steilster LP-Filter im System.",
               "Slope 24dB/oct ±10dB, Fit R²>0.8. Score 10: R²>0.98."),
    "Diode": ("Diode Slope: 4-Pole TB-303 Style, erwarteter Rolloff 24dB/oct. Aehnlich Ladder aber mit Dioden-NL.",
              "Slope 24dB/oct ±10dB, Fit R²>0.8. Score 10: R²>0.98."),
    "SallenKey": ("SallenKey Slope: 2-Pole Oberheim Style, erwarteter Rolloff 12dB/oct. Breiter als SVF.",
                  "Slope 12dB/oct ±6dB, Fit R²>0.8. Score 10: R²>0.98."),
}
for fn, ft in [("SVF",0),("Ladder",1),("Diode",5),("SallenKey",7)]:
    desc, scoring = _slope_descs.get(fn, ("", ""))
    _reg(f"slope_{fn}", "2-Slope",
         dict(osc=4, ftype=ft, cutoff=1000, reso=0.0),
         desc=desc, scoring=scoring)
_agg("2-Slope", "hard", [f"slope_{n}" for n in ["SVF","Ladder","Diode","SallenKey"]],
     desc="Filtersteilheit: Stimmt die dB/Oktave Daempfung?",
     method="White Noise durch LP-Filter (cutoff=1kHz, reso=0). Slope gemessen als Pegelabfall 1kHz vs 2kHz. SVF/SK: >10dB/oct, Ladder: >20dB/oct.")

# ── 3-SelfOsc (3 recordings) ──
_selfosc_descs = {
    "SVF": ("SVF Self-Oszillation: Bei reso=1.0 soll der Filter einen reinen Sinuston erzeugen. "
            "SVF hat ±10ct Drift (Topologie-bedingt, Waiver). Minimaler Osc-Input (0.05) als Anregung.",
            "Pitch-Drift <10ct und THD <5% = Score 10. SVF Waiver: ±10ct akzeptiert."),
    "Ladder": ("Ladder Self-Oszillation: Klassische Moog-Selbstoszillation bei reso=1.0. "
               "Erzeugt stabilen Sinuston nahe der Cutoff-Frequenz. Minimaler Osc-Input (0.01).",
               "Pitch-Drift <10ct und THD <5% = Score 10. Pitch-Tracking per pYIN ueber 2s."),
    "Diode": ("Diode Self-Oszillation: TB-303-artige Selbstoszillation bei reso=1.0. "
              "Durch Dioden-NL leicht verzerrter Sinuston. Minimaler Osc-Input (0.01).",
              "Pitch-Drift <10ct und THD <5% = Score 10. THD darf hoeher sein als bei Ladder (Dioden-Charakter)."),
}
for fn, ft in [("SVF",0),("Ladder",1),("Diode",5)]:
    osc_lvl = 0.05 if ft == 0 else 0.01
    desc, scoring = _selfosc_descs.get(fn, ("", ""))
    _reg(f"selfosc_{fn}", "3-SelfOsc",
         dict(osc=0, ftype=ft, cutoff=1000, reso=1.0),
         dur=2.0, extra={"osc_level": osc_lvl}, est=5.0,
         desc=desc, scoring=scoring)
_agg("3-SelfOsc", "hard", [f"selfosc_{n}" for n in ["SVF","Ladder","Diode"]],
     desc="Selbstoszillation: Erzeugt der Filter bei reso=1.0 einen sauberen Sinuston?",
     method="Reso=1.0, minimaler Osc-Input. Pitch-Tracking (pYIN). Score 10: Drift <10 Cents, THD <5%. Waiver fuer SVF (+-10ct Drift).")

# ── 9-CutoffAcc (3 recordings) ──
_reg("cutoff_ref", "9-CutoffAcc", dict(osc=4, ftype=0, cutoff=20000, reso=0.0),
     desc="Cutoff-Referenz: White Noise durch SVF bei cutoff=20kHz (komplett offen). Dient als Fullband-Referenzpegel.",
     scoring="Muss Signal > -60dB haben. Wird als Referenz fuer die anderen Cutoff-Tests verwendet.")
for fc in [500, 2000]:
    _reg(f"cutoff_{fc}", "9-CutoffAcc", dict(osc=4, ftype=0, cutoff=fc, reso=0.0),
         desc=f"Cutoff-Genauigkeit bei {fc}Hz: White Noise durch SVF bei cutoff={fc}Hz. "
              f"Pegel bei fc wird mit Referenz verglichen. Der -3dB Punkt muss nahe {fc}Hz liegen.",
         scoring=f"Pegel bei {fc}Hz relativ zur Referenz. Abweichung <15% = PASS. "
                 f"Implementierungsspezifischer Ratio-Faktor (SVF -3dB Punkt liegt unter dem eingestellten Cutoff).")
_agg("9-CutoffAcc", "hard", ["cutoff_ref", "cutoff_500", "cutoff_2000"],
     desc="Cutoff-Genauigkeit: Stimmt die -3dB Frequenz mit dem eingestellten Cutoff ueberein?",
     method="Noise durch SVF bei cutoff=500/2000Hz. Pegelmessung bei fc vs Referenz. Abweichung <15% = Score 9.")

# ── 10-CombPitch (1 recording) ──
_reg("comb_pitch", "10-CombPitch", dict(osc=4, ftype=2, cutoff=440, reso=0.7),
     desc="Comb-Grundfrequenz: White Noise durch Comb-Filter bei cutoff=440Hz (A4), reso=0.7. "
          "Der Comb-Filter sollte eine klare Tonhoehe bei 440Hz erzeugen (Karplus-Strong Prinzip).",
     scoring="Pitch per pYIN gemessen. Score 10: Fehler <10 Cents. Score 8: <50 Cents. Referenz: A4=440Hz.")
_agg("10-CombPitch", "hard", ["comb_pitch"],
     desc="Comb-Tonhoehe: Erzeugt der Comb-Filter die korrekte Grundfrequenz?",
     method="Noise durch Comb (cutoff=440Hz, reso=0.7). Pitch-Tracking per pYIN. Score 10: Fehler <10 Cents.")

# ── 11-Formant (2 recordings) ──
_formant_descs = {
    "A": ("Formant Vokal A: Noise durch Formant-Filter bei morph=0 (Vokal A). "
          "Erwartete Formant-Peaks bei F1=730Hz, F2=1100Hz (Peterson & Barney 1952).",
          "Spektrale Peaks mit >5dB Prominenz bei F1/F2. Score 10: beide Peaks klar sichtbar."),
    "U": ("Formant Vokal U: Noise durch Formant-Filter bei morph=1.0 (Vokal U). "
          "Erwartete Formant-Peaks bei F1=300Hz, F2=870Hz. Dunklerer Klang als A.",
          "Spektrale Peaks mit >5dB Prominenz bei F1/F2. Score 10: beide Peaks klar sichtbar."),
}
for vowel, rv in [("A",0.0),("U",1.0)]:
    desc, scoring = _formant_descs.get(vowel, ("", ""))
    _reg(f"formant_{vowel}", "11-Formant",
         dict(osc=4, ftype=3, cutoff=1000, morph=rv),
         desc=desc, scoring=scoring)
_agg("11-Formant", "hard", ["formant_A", "formant_U"],
     desc="Formant-Peaks: Erzeugt der Formant-Filter hoerbare Vokal-Resonanzen (F1/F2)?",
     method="Noise durch Formant-Filter bei Vokal A und U. Spektrale Peaks muessen >5dB Prominenz haben bei den erwarteten Formant-Frequenzen.")

# ── 12-Stability (16 recordings) ──
for fi in range(8):
    for cv, rv in [(20,0),(20000,1.0)]:
        fn = FILTER_NAMES[fi]
        extreme = f"cutoff={cv}Hz, reso={rv}"
        if cv == 20 and rv == 0:
            situation = "Extrem tiefer Cutoff, keine Resonanz. Praktisch kein Signal — Filter darf nicht crashen."
        else:
            situation = "Extrem hoher Cutoff + volle Resonanz. Maximale Belastung — Filter darf nicht clippen/explodieren."
        _reg(f"stab_{fn}_{cv}_{rv}", "12-Stability",
             dict(osc=1, ftype=fi, cutoff=cv, reso=rv), est=5.0,
             desc=f"{fn} Stabilitaet bei {extreme}: {situation}",
             scoring="Kein NaN, kein Inf, kein Clipping (peak<0.99 bei reso=1.0, <0.95 sonst), kein Explosion (RMS<0dB). PASS=10, FAIL=3.")
_agg("12-Stability", "hard",
     [f"stab_{FILTER_NAMES[fi]}_{cv}_{rv}" for fi in range(8) for cv, rv in [(20,0),(20000,1.0)]],
     desc="Stabilitaet: Bleibt jeder Filter bei Extremparametern stabil (kein NaN/Inf/Explosion)?",
     method="Jeder der 8 Filter bei cutoff=20Hz/20kHz und reso=0/1.0. 16 Aufnahmen. Alle muessen finite, clip-free, dropout-free sein.")

# ── 15-DualRouting (1 recording) ──
_reg("dual_serial", "15-DualRouting",
     dict(osc=1, ftype=0, cutoff=3000, reso=0.0), note=48,
     extra={"filter2_type": 2, "filter2_cutoff": 500},
     desc="Dual-Filter seriell: Saw@C3 durch SVF(LP@3kHz) dann Comb(HP@500Hz). Prueft ob zwei Filter hintereinander sauber funktionieren.",
     scoring="Health-Check: kein NaN, kein Clipping, keine Dropouts. PASS=10, FAIL=3.")
_reg("dual_parallel", "15-DualRouting",
     dict(osc=1, ftype=0, cutoff=3000, reso=0.0), note=48,
     extra={"filter2_type": 2, "filter2_cutoff": 500, "filter_routing": 1},
     desc="Dual-Filter parallel (#529): Saw@C3 durch SVF(LP@3kHz) und daneben SVF(HP@500Hz), je zur Haelfte.",
     scoring="Bass (vom LP) und Hoehen (vom HP) bleiben, die serielle Kette nimmt beide.")
_reg("dual_split", "15-DualRouting",
     dict(osc=1, ftype=0, cutoff=3000, reso=0.0), note=48,
     extra={"filter2_type": 2, "filter2_cutoff": 500, "filter_routing": 2},
     desc="Dual-Filter split (#529): Filter 1 (LP@3kHz) links, Filter 2 (HP@500Hz) rechts.",
     scoring="Links Bass ohne Hoehen, rechts Hoehen ohne Bass.")
_agg("15-DualRouting", "hard", ["dual_serial", "dual_parallel", "dual_split"],
     desc="Dual-Filter Routing: seriell, parallel und split wie das Routing sagt (#529).",
     method="Saw durch SVF(LP@3kHz) und SVF(HP@500Hz): seriell Mitten, parallel Bass und Hoehen, split links Bass, rechts Hoehen.")

# ── 4-ResoChar (4 recordings) ──
for fn, ft in [("SVF",0),("Ladder",1),("Diode",5),("K35",6)]:
    # At half the drive, as 1-Dispatch: at the drive's
    # rest every type is clean, the diode ladder by itself (its input pair
    # sees x / (1 + k) of a tone below its peak).
    _reg(f"reso_{fn}", "4-ResoChar",
         dict(osc=0, ftype=ft, cutoff=2000, reso=0.7, drive=0.5), note=69,
         desc=f"{fn} Resonanz-Charakter: Sine@A4 durch {fn} bei cutoff=2kHz, reso=0.7. Misst harmonische Verzerrung (THD) die durch die Resonanz entsteht.",
         scoring="THD-Messung nach IEC 61606. Reihenfolge SVF<Ladder<Diode erwartet (steigende Nichtlinearitaet). Score 9: korrekte Ordnung.")
_agg("4-ResoChar", "quality", [f"reso_{n}" for n in ["SVF","Ladder","Diode","K35"]],
     desc="Resonanz-Charakter: Klingt die Resonanz musikalisch und nicht harsch?",
     method="Sine durch Filter (cutoff=2kHz, reso=0.7). THD-Messung. Score 9: THD-Ordnung SVF<Ladder<Diode (steigend analog).")

# ── 5-BassComp (4 recordings) ──
for fn, ft in [("SVF",0),("Ladder",1)]:
    _reg(f"bass_{fn}_r0", "5-BassComp",
         dict(osc=1, ftype=ft, cutoff=800, reso=0.0), note=45,
         desc=f"{fn} Bass ohne Resonanz: Saw@A2 durch {fn} bei cutoff=800Hz, reso=0. Referenz-Basspegel.",
         scoring="Bass-Band RMS (50-200Hz). Dient als Referenz fuer den Reso-Vergleich.")
    _reg(f"bass_{fn}_r08", "5-BassComp",
         dict(osc=1, ftype=ft, cutoff=800, reso=0.8), note=45,
         desc=f"{fn} Bass mit Resonanz: Saw@A2 durch {fn} bei cutoff=800Hz, reso=0.8. Bass-Verlust durch Resonanz messen.",
         scoring="Bass-Band RMS (50-200Hz) verglichen mit r0-Referenz. Verlust <3dB = Score 9.")
_agg("5-BassComp", "quality",
     [f"bass_{n}_{r}" for n in ["SVF","Ladder"] for r in ["r0","r08"]],
     desc="Bass-Kompensation: Behaelt der Filter seinen Bass bei hoher Resonanz?",
     method="Saw bei Note 45 durch SVF/Ladder bei reso=0 vs reso=0.8. Bass-Band (50-200Hz) Pegelverlust. Score 9: Verlust <3dB.")

# ── 6-Drive (2 recordings) ──
_reg("drive_clean", "6-Drive", dict(osc=0, ftype=0, cutoff=2000, reso=0.3, drive=0.0), note=69,
     desc="Drive Clean: Sine@A4 durch SVF bei drive=0. Referenz-THD ohne Saettigung.",
     scoring="THD-Messung. Dient als Baseline fuer den Drive-Vergleich.")
_reg("drive_07", "6-Drive", dict(osc=0, ftype=0, cutoff=2000, reso=0.3, drive=0.7), note=69,
     desc="Drive 0.7: Sine@A4 durch SVF bei drive=0.7. Harmonische Verzerrung durch Saettigung.",
     scoring="THD muss gegenueber clean steigen (>3dB). Score 10: >6dB Anstieg, kein Clipping.")
_agg("6-Drive", "quality", ["drive_clean", "drive_07"],
     desc="Drive/Saettigung: Fuegt Drive harmonische Verzerrung hinzu ohne zu clippen?",
     method="Sine durch Filter clean vs drive=0.7. THD muss steigen (>3dB Differenz), aber kein Clipping. Score 10: THD-Anstieg >6dB.")

# ── 7-Morph (3 recordings) ──
for m in ["0.0", "0.5", "1.0"]:
    _reg(f"morph_{m}", "7-Morph",
         dict(osc=1, ftype=0, cutoff=1500, reso=0.3, morph=float(m)),
         desc=f"SVF Morph bei {m}: Saw durch SVF bei morph={m} (0=LP, 0.5=BP, 1.0=HP). Spectral Centroid muss mit Morph steigen.",
         scoring="Centroid-Monotonie: morph=1.0 > 0.5 > 0.0. Score 10: streng monoton.")
_agg("7-Morph", "quality", ["morph_0.0", "morph_0.5", "morph_1.0"],
     desc="Filter-Morph: Aendert sich der Klang stufenlos beim Morphen (LP->BP->HP)?",
     method="Saw durch SVF bei morph 0/0.5/1.0. Spectral Centroid muss monoton steigen. Score 10: streng monoton.")

# ── 8-KeyTrack (6 recordings) ──
# Noise through the SVF, with an open reference of the same note: the cutoff
# is fitted over the whole transfer function at each note. The engine plays
# the same noise for the same note, and it cancels. Against the reference of
# another note chance was measured with it: 4.5 % of spread at 500 Hz, where
# 5 % is the limit. On a saw the smoothing found the
# gaps between its partials, and with no tracking at all the ratio was 28.6
# and the score 10.
for midi in [36, 60, 84]:
    _reg(f"kt_ref_{midi}", "8-KeyTrack", dict(osc=4, ftype=0, cutoff=20000, reso=0.0, keytrack=0.0), note=midi,
         desc=f"KeyTrack-Referenz bei MIDI {midi}: White Noise durch SVF bei cutoff=20kHz (offen), ohne Keytracking.",
         scoring="Referenz der Übertragungsfunktion für dieselbe Note.")
    _reg(f"kt_{midi}", "8-KeyTrack",
         dict(osc=4, ftype=0, cutoff=2000, reso=0.0, keytrack=1.0), note=midi,
         desc=f"KeyTrack bei MIDI {midi}: White Noise durch SVF bei cutoff=2000 Hz und keytrack=1.0. "
              f"Soll: 2000·2^((Note−60)/12) = {2000 * 2 ** ((midi - 60) / 12):.0f} Hz.",
         scoring="Angepasste Grenzfrequenz gegen das Soll: <2 % Score 10, <3,5 % Score 9, <5 % Score 8.")
_agg("8-KeyTrack", "quality", [f"kt_{part}{midi}" for midi in [36, 60, 84] for part in ("ref_", "")],
     desc="Key-Tracking: Folgt der Cutoff der gespielten Note?",
     method="Rauschen bei MIDI 36/60/84 mit keytrack=1.0 gegen die offene Referenz derselben Note; Grenzfrequenz per Anpassung der Filterform. Soll 500/2000/8000 Hz (Verhältnis 16).")

# ── 13-VowelMorph (5 recordings) ──
for step in range(5):
    rv = step / 4.0
    _reg(f"vowelmorph_{step}", "13-VowelMorph",
         dict(osc=4, ftype=3, cutoff=1000, morph=rv),
         desc=f"Vokal-Morph Schritt {step}/4: Noise durch Formant bei morph={rv:.2f}. Soll unterscheidbare Vokalfarbe erzeugen.",
         scoring="F1-Frequenz muss sich von anderen Schritten unterscheiden. Score 9: mindestens 4/5 unique F1-Werte.")
_agg("13-VowelMorph", "quality", [f"vowelmorph_{s}" for s in range(5)],
     desc="Vokal-Morphing: Erzeugt der Formant-Filter 5 unterscheidbare Vokale (A-E-I-O-U)?",
     method="Noise durch Formant bei 5 Morph-Positionen. F1-Frequenz jedes Schritts wird gemessen. Score 9: mindestens 4 von 5 unique.")

# ── 14-CombChar (2 recordings) ──
for label, damp in [("lo", 0.2), ("hi", 0.8)]:
    _reg(f"ks_{label}", "14-CombChar",
         dict(osc=4, ftype=2, cutoff=440, reso=0.7, morph=damp),
         desc=f"Comb Damping {label}: Noise durch Comb bei damping={damp}. Low=heller Klang, High=dumpfer Klang.",
         scoring="Spectral Flatness Differenz zwischen lo und hi muss >0.04 sein. Score 10: >0.15.")
_agg("14-CombChar", "quality", ["ks_lo", "ks_hi"],
     desc="Comb-Charakter: Aendert der Morph/Damping-Parameter den Klang hoerbar?",
     method="Noise durch Comb bei morph=0.2 (bright) vs morph=0.8 (dark). Spectral Flatness Differenz muss >0.04 sein. Morph steuert KS-Damping im Feedback.")

# ── 16-Transient (3 recordings) ──
for fn, ft in [("SVF",0),("Ladder",1),("K35",6)]:
    _reg(f"transient_{fn}", "16-Transient",
         dict(osc=1, ftype=ft, cutoff=2000, reso=0.5),
         desc=f"{fn} Transient: Saw mit schneller Envelope (1ms Attack) durch {fn}. Misst Crest-Faktor im Attack-Fenster (0-120ms).",
         scoring=f"Per-Topologie Crest-Targets: SVF 4-8, Ladder 5-10, K35 3-6. Score 10: im world-class Bereich.")
_agg("16-Transient", "quality", [f"transient_{n}" for n in ["SVF","Ladder","K35"]],
     desc="Transient-Antwort: Hat der Filter eine saubere Attack-Phase ohne Clicks?",
     method="Saw mit schneller Envelope (1ms Attack). Crest-Faktor im Attack-Fenster (0-120ms). Pro Topologie eigene Zielwerte (SVF 4-8, Ladder 5-10, K35 3-6).")

# The master volume of the sines a control of the filter moves under. At the
# suite's 0.8 they leave the engine so quiet that the floor of an interface loop
# bends them as a step does: the score over the loop was chance.
SWEPT_SINE = {"master_volume": 2.0}

# ── 17-Zipper (1 recording, special capture) ──
_reg("zipper", "17-Zipper", dict(osc=0, ftype=0, cutoff=200, reso=0.3), dur=3.0, est=8.0, extra=SWEPT_SINE,
     desc="Zipper-Noise Test: Sinus waehrend Cutoff-Fahrt 200-8000Hz in 80 Stufen (hin und zurueck). Prueft, ob die Stufen im Klang sind.",
     scoring="Biegung je Abtastwert gegen die des Sinus selbst: bis 1,15 = 10, bis 1,5 = 9, bis 2,5 = 8, darueber durchgefallen. Jedes Fenster gegen seine Nachbarn (50 ms), weil der Boden der Schleife den leisen Teil der Fahrt staerker biegt. Bewegt sich der Pegel um weniger als 1 dB, fuhr der Cutoff nicht: 0.")
_agg("17-Zipper", "quality", ["zipper"],
     desc="Zipper-Noise: Sind die Stufen einer schnellen Cutoff-Fahrt im Klang?",
     method="Sinus waehrend Cutoff-Fahrt 200-8000Hz. Biegung je Abtastwert gegen die des Sinus selbst: bis 1,15 = 10, bis 1,5 = 9, bis 2,5 = 8, darueber durchgefallen.")

# ── 18-GainMatch (5 recordings) ──
for fn, ft in [("SVF",0),("Ladder",1),("Diode",5),("K35",6),("SallenKey",7)]:
    _reg(f"gain_{fn}", "18-GainMatch",
         dict(osc=1, ftype=ft, cutoff=2000, reso=0.0), note=69,
         desc=f"{fn} Gain: Saw@A4 durch {fn} bei cutoff=2kHz, reso=0. Misst RMS-Pegel fuer Lautstaerke-Vergleich zwischen Filtern.",
         scoring="RMS-Spread ueber alle 5 Filter. Score 10: <1.5dB Spread. Referenz: ITU-R BS.1770.")
_agg("18-GainMatch", "quality",
     [f"gain_{n}" for n in ["SVF","Ladder","Diode","K35","SallenKey"]],
     desc="Lautstaerke-Matching: Sind alle Filtertypen bei gleichen Settings gleich laut?",
     method="Saw durch 5 Filter (SVF/Ladder/Diode/K35/SK) bei cutoff=2kHz, reso=0. RMS-Spread. Score 10: <1.5dB Spread.")

# ── 19-Stereo (2 recordings) ──
for fn, ft in [("SVF",0),("Ladder",1)]:
    _reg(f"stereo_{fn}", "19-Stereo",
         dict(osc=1, ftype=ft, cutoff=2000, reso=0.3),
         desc=f"{fn} Stereo: Zwei Oszillatoren hart L/R gepannt (+7ct Detune) durch {fn}. Misst Stereo-Width per Inter-Channel Correlation (ICC).",
         scoring="ICC <0.9995 + Width >0.01 + Side >-40dB = PASS. Score 10: Wide stereo (Width >0.05, ICC <0.99). Konservative Schwellen wegen per-Voice Mono-Architektur.")
for fn, ft in [("SVF",0),("Ladder",1)]:
    _reg(f"stereo_centre_{fn}", "19-Stereo",
         dict(osc=1, ftype=ft, cutoff=2000, reso=0.3),
         desc=f"{fn} Mitte: Ein Oszillator in der Mitte durch {fn}. Links und rechts muss dasselbe ankommen.",
         scoring="Korrelation links/rechts ueber 0,99, Pegel links/rechts weniger als 0,1 dB auseinander.")
_agg("19-Stereo", "quality", ["stereo_SVF", "stereo_Ladder", "stereo_centre_SVF", "stereo_centre_Ladder"],
     desc="Stereo-Bild: Erzeugt der Synth ein echtes Stereobild mit Pan?",
     method="Zwei Oszillatoren hart links/rechts gepannt. Abstand jedes Oszillators vom Pan-Gesetz (16,0 dB zwischen den Kanaelen) und Mitte links gleich rechts. Grenzen im Katalog.")

# ── 20-CutMod (1 recording) ──
# The cutoff lies near the sine of 261 Hz: the LFO moves it by half an octave either way, which moves the level of the
# sine by 4 dB there and by 0.4 dB around 1000 Hz.
_reg("cutmod", "20-CutMod", dict(osc=0, ftype=0, cutoff=300, reso=0.5), dur=2.0, extra=SWEPT_SINE,
     desc="Cutoff-Modulation: Sinus mit LFO@5Hz auf Cutoff (80% Depth). Prueft, ob die Modulation ankommt und keine Stufen hat.",
     scoring="Biegung je Abtastwert gegen die des Sinus selbst: bis 1,15 = 10, bis 1,5 = 9, bis 2,5 = 8, darueber durchgefallen. Bewegt sich der Pegel um weniger als 1 dB, kam der LFO nicht an: 0.")
_agg("20-CutMod", "quality", ["cutmod"],
     desc="Cutoff-Modulation: Kommt der LFO am Cutoff an, ohne Stufen?",
     method="Sinus mit LFO@5Hz auf Cutoff (80% Depth). Biegung je Abtastwert gegen die des Sinus selbst: bis 1,15 = 10, bis 1,5 = 9, bis 2,5 = 8, darueber durchgefallen.")

# ── 22-NoiseFloor: every filter, a note and then its oscillator at nothing ──
for ft, fn in enumerate(FILTER_NAMES):
    _reg(f"nf_{fn}", "22-NoiseFloor",
         dict(osc=0, ftype=ft, cutoff=1000, reso=0.0), dur=3.0,
         desc=f"{fn} Noise Floor: Eine Note klingt, dann geht ihr Oszillator auf null. Misst, was die Stimme durch {fn} noch abgibt.",
         scoring="Pegel der letzten Sekunde unter -127 dBFS = 9, unter -137 = 10; die Note davor ueber -40 dBFS.")
for k in range(RESTS):
    _reg(f"nf_rest_{k + 1}", "22-NoiseFloor", dict(osc=0, ftype=0, cutoff=1000, reso=0.0), note=[], dur=2.0,
         desc="Keine Note: der Ruhewert der Schleife, gegen den die UR22-Kopien stehen.",
         scoring="Die fünf Aufnahmen dürfen um höchstens 0,5 dB streuen.")
_agg("22-NoiseFloor", "quality", among([f"nf_{n}" for n in FILTER_NAMES], "nf"),
     desc="Rauschboden: Wie leise ist der Filter ohne Eingangssignal?",
     method="Note, dann Oszillator auf null. Der lauteste der acht Filter entscheidet: Engine unter -127 dBFS, UR22 höchstens "
            "1 dB über der ruhenden Schleife desselben Laufs.")

# ── 24-DynRange: what stands beside a tone at full level ──
RANGED = ["SVF", "Ladder", "Diode", "K35"]
for fn in RANGED:
    ft = FILTER_NAMES.index(fn)
    _reg(f"dr_{fn}", "24-DynRange",
         dict(osc=0, ftype=ft, cutoff=5000, reso=0.0), note=69,
         desc=f"{fn} Dynamic Range: Sine@A4 bei Vollpegel durch {fn}. Misst nutzbaren Pegelbereich (Peak minus Noise Floor).",
         scoring="Rauschen neben dem Ton unter -127 dBFS und Abstand ueber 110 dB = 9, unter -137 und ueber 120 = 10.")
# ... and beside one at -60 dBFS, through every filter
for ft, fn in enumerate(FILTER_NAMES):
    _reg(f"dr_soft_{fn}", "24-DynRange",
         dict(osc=0, ftype=ft, cutoff=20000, reso=0.0), note=TONE_MIDI, dur=2.0,
         extra={"osc_level": TONE_LEVEL},
         desc=f"{fn}: Sinus 988 Hz bei etwa -60 dBFS. Was daneben steht, ist Rauschen oder Rundung.",
         scoring="Pegel neben dem Ton, A-bewertet; geurteilt wird in der Gruppe.")
for k in range(RESTS):
    _reg(f"dr_rest_{k + 1}", "24-DynRange", dict(osc=0, ftype=0, cutoff=20000, reso=0.0), note=[], dur=2.0,
         desc="Keine Note: der Ruhewert der Schleife.", scoring="Die fünf Aufnahmen dürfen um höchstens 0,5 dB streuen.")
_agg("24-DynRange", "quality", among([f"dr_{n}" for n in RANGED] + [f"dr_soft_{n}" for n in FILTER_NAMES], "dr"),
     desc="Dynamikumfang: Was steht neben einem Ton, bei vollem Pegel und bei -60 dBFS?",
     method="Sinus bei Vollpegel: Rauschpegel daneben unter -127 dBFS, Abstand über 110 dB. Sinus bei -60 dBFS durch jeden Filter: "
            "Engine unter -120 dBFS(A), UR22 höchstens 1 dB über der ruhenden Schleife desselben Laufs.")

# ── 25-Aliasing (4 recordings — inkl. Diode/K35 die staerkere NL haben) ──
for fn, ft in [("SVF",0),("Ladder",1),("Diode",5),("K35",6)]:
    _reg(f"alias_{fn}", "25-Aliasing",
         dict(osc=1, ftype=ft, cutoff=10000, reso=0.0), note=84,
         desc=f"{fn} Aliasing: Saw@C6 (1047Hz) durch {fn} bei cutoff=10kHz. Misst Spiegel-Frequenzen oberhalb Nyquist/2. "
              f"Diode/K35 haben staerkere Nichtlinearitaeten die mehr Aliasing erzeugen koennen.",
         scoring="Aliasing-Rejection: Pegel der Spiegelfrequenzen vs Grundton. Score 10: >60dB Rejection.")
_agg("25-Aliasing", "quality", [f"alias_{n}" for n in ["SVF","Ladder","Diode","K35"]],
     desc="Aliasing: Gibt es ungewollte Spiegelfrequenzen bei hohen Noten?",
     method="Saw bei MIDI 84 (1047Hz) durch Filter bei cutoff=10kHz. Aliasing-Rejection: Pegel oberhalb Nyquist/2 vs Grundton. Score 10: >60dB Rejection.")

# ── P1-Smoothness (3 recordings, special capture: sweep) ──
for param in ["cutoff", "reso", "drive"]:
    _reg(f"sweep_{param}", "P1-Smoothness",
         dict(osc=0, ftype=0, cutoff=1000, reso=0.3), dur=3.0, est=5.0, extra=SWEPT_SINE,
         desc=f"Smoothness Sweep {param}: Sinus waehrend {param}-Fahrt (hin und zurueck, 60 Stufen). Prueft, ob die Stufen im Klang sind.",
         scoring="Biegung je Abtastwert gegen die des Sinus selbst: bis 1,15 = 10, bis 1,5 = 9, bis 2,5 = 8, darueber durchgefallen. Jedes Fenster gegen seine Nachbarn (50 ms), weil Drive und Resonanz die Wellenform aendern.")
_agg("P1-Smoothness", "premium", ["sweep_cutoff", "sweep_reso", "sweep_drive"],
     desc="Glattheit: Sind Parameterfahrten (Cutoff/Reso/Drive) ohne Stufen?",
     method="Sinus waehrend 3 Fahrten (Cutoff 200-8kHz, Reso 0-0.95, Drive 0-0.9). Biegung je Abtastwert gegen die des Sinus selbst: bis 1,15 = 10, bis 1,5 = 9, bis 2,5 = 8, darueber durchgefallen.")

# ── P2-BassRetain (5 recordings) ──
_reg("bass_base", "P2-BassRetain", dict(osc=1, ftype=1, cutoff=600, reso=0.0), note=33, dur=2.0,
     desc="Bass Baseline: Saw@A1 durch Ladder bei cutoff=600Hz, reso=0, drive=0. Referenzpegel fuer Bass-Vergleich.",
     scoring="Bass-Band RMS (50-200Hz). Dient als Referenz.")
for label, reso, drive in [("reso08",0.8,0.0),("drive08",0.0,0.8),("both",0.8,0.8),("modulated",0.5,0.3)]:
    _reg(f"bass_{label}", "P2-BassRetain",
         dict(osc=1, ftype=1, cutoff=600, reso=reso, drive=drive), note=33, dur=2.0,
         desc=f"Bass {label}: Saw@A1 durch Ladder bei reso={reso}, drive={drive}. Misst Bass-Verlust gegenueber Baseline.",
         scoring="Bass-Band RMS vs Baseline. Verlust <3dB = Score 9.")
_agg("P2-BassRetain", "premium",
     ["bass_base", "bass_reso08", "bass_drive08", "bass_both", "bass_modulated"],
     desc="Bass-Erhalt Premium: Bleibt der Bass unter Reso+Drive+Modulation erhalten?",
     method="Saw@Note33 durch Ladder bei 5 Konfigurationen (clean/reso/drive/both/modulated). Worst-Case Bass-Verlust vs Baseline. Score 9: <3dB Verlust.")

# ── P3-ResoBeauty (4 recordings) ──
for fn, ft in [("SVF",0),("Ladder",1),("Diode",5),("K35",6)]:
    # C2 (65 Hz): its fundamental and two partials lie in the bass band
    # (40-200 Hz) that is measured. At C4 (261 Hz) the band held no partial
    # at all, and the "bass" was the noise between them (-15.6 dB).
    _reg(f"resobeauty_{fn}", "P3-ResoBeauty",
         dict(osc=1, ftype=ft, cutoff=2000, reso=0.75), note=36,
         desc=f"{fn} Resonanz-Schoenheit: Saw durch {fn} bei reso=0.75. Prueft Sharpness (Zwicker) im 4-10kHz Band und Bass-Erhalt (40-200Hz).",
         scoring="Sharpness-Band (4-10kHz) relativ zu Gesamt-RMS. Score 10: Harsh < -6dB + Bass > -8dB. Referenz: Zwicker Psychoakustik.")
_agg("P3-ResoBeauty", "premium",
     [f"resobeauty_{n}" for n in ["SVF","Ladder","Diode","K35"]],
     desc="Resonanz-Schoenheit: Klingt die Resonanz warm und musikalisch, nicht harsch?",
     method="Saw durch 4 Filter bei reso=0.75. Kein Harsh-Content >8kHz, Bass bleibt erhalten. Score 10: kein Harsh + Bass OK bei allen 4.")

# ── P4-ChordStab (3 recordings, per-topology targets) ──
# The chord through the open filter: what the others are compared with
# (chord_balance.py).
_reg("chord_open", "P4-ChordStab",
     dict(osc=1, ftype=0, cutoff=20000, reso=0.0), note=[48,52,55,59], dur=2.0,
     desc="Akkord offen: C3-E3-G3-B3 aus Saegezaehnen durch das offene SVF (20 kHz). Referenz der Balance.",
     scoring="Material von P4-ChordStab, keine eigene Wertung.")
for fn, ft in [("SVF",0),("Ladder",1),("SallenKey",7)]:
    _reg(f"chord_{fn}", "P4-ChordStab",
         dict(osc=1, ftype=ft, cutoff=3000, reso=0.3), note=[48,52,55,59], dur=2.0,
         desc=f"{fn} Akkord-Balance: C3-E3-G3-B3 durch {fn} bei 3 kHz, Resonanz 0.3.",
         scoring="Neigung Tiefmitten (200-500 Hz) gegen Praesenz (1-4 kHz) gegenueber dem offenen Akkord, verglichen mit der des Filtermodells. Material von P4-ChordStab.")
_agg("P4-ChordStab", "premium", ["chord_open"] + [f"chord_{n}" for n in ["SVF","Ladder","SallenKey"]],
     desc="Akkord-Balance: Gibt jedes Filter einem Akkord die Balance, die sein Entwurf vorgibt?",
     method="Akkord offen und durch SVF/Ladder/SallenKey (3 kHz, 0.3). Je Typ: Neigung (Tiefmitten minus Praesenz, gegen offen) gegen die des Modells (chord_balance.py). Score 10 innerhalb 0.5 dB, 9 innerhalb 1 dB, 8 innerhalb 2 dB; der schlechteste Typ zaehlt.")

# ── P5-SweetSpot (60 recordings) ──
for fc in [300, 800, 2000, 5000, 10000]:
    for rv in [0, 0.3, 0.6, 0.85]:
        for dv in [0, 0.3, 0.7]:
            _reg(f"ss_{fc}_{int(rv*100)}_{int(dv*100)}", "P5-SweetSpot",
                 dict(osc=1, ftype=0, cutoff=fc, reso=rv, drive=dv), dur=0.8, est=2.0,
                 desc=f"SweetSpot fc={fc} reso={rv} drive={dv}: Saw durch SVF. Prueft ob diese Kombination sauber klingt (kein Clip, genuegend Signal).",
                 scoring="RMS > -40dB (nicht zu leise) und RMS < -2dB (kein Clip) und Harsh < 6dB. Gruppe: >95% gut = Score 10.")
_agg("P5-SweetSpot", "premium",
     [f"ss_{fc}_{int(rv*100)}_{int(dv*100)}"
      for fc in [300,800,2000,5000,10000] for rv in [0,0.3,0.6,0.85] for dv in [0,0.3,0.7]],
     desc="Sweet-Spot-Abdeckung: Wie viele Cutoff/Reso/Drive-Kombinationen klingen gut?",
     method="27 Kombinationen (3 Cutoffs x 3 Resos x 3 Drives). Jede wird auf RMS + Clipping geprueft. Score 10: >90% gut.")

# ── P6-TopoMorph (3 recordings) ──
for fn, ft in [("SVF",0),("Ladder",1),("Diode",5)]:
    _reg(f"topo_{fn}", "P6-TopoMorph",
         dict(osc=1, ftype=ft, cutoff=1500, reso=0.4),
         desc=f"{fn} Topologie-Lautstaerke: Saw durch {fn} bei cutoff=1.5kHz, reso=0.4. Misst RMS fuer Lautstaerke-Vergleich zwischen Topologien.",
         scoring="RMS-Spread ueber SVF/Ladder/Diode. Score 10: <1.5dB Spread.")
_agg("P6-TopoMorph", "premium", [f"topo_{n}" for n in ["SVF","Ladder","Diode"]],
     desc="Topologie-Lautstaerke: Sind verschiedene Filtertypen gleich laut?",
     method="Saw durch SVF/Ladder/Diode bei gleichen Settings. RMS-Spread ueber alle 3. Score 10: Spread <1.5dB.")

# ── P7-VoiceChar (1 recording: a chord, the filter of each voice opened by its own envelope) ──
_reg("voices", "P7-VoiceChar",
     dict(osc=1, ftype=0, **CHORD_FILTER),
     note=list(CHORD_NOTES), dur=2.0, extra=CHORD_OPENING, est=8.0,
     desc="Voice Character: a chord of seven notes (C13, each with a fundamental of its own) through the SVF, which opens in each voice by 3 octaves in 3 s.",
     scoring="Every voice opens within 2 dB of its envelope, all seven notes there, bandwidth >500 Hz, flatness <0.5. Score 10: within 1 dB, bandwidth >2000 Hz.")
_agg("P7-VoiceChar", "premium", ["voices"],
     desc="Voice-Character-Bewertung: Klingt der Synth bei Akkorden reich und differenziert?",
     method="A chord of seven notes through the SVF, opened in each voice by its envelope: one partial of each note against the formula, bandwidth, flatness.")

# ── P8-VocalQual (5 recordings) ──
for vowel, rv in [("A",0.0),("E",0.25),("I",0.5),("O",0.75),("U",1.0)]:
    _reg(f"vocal_{vowel}", "P8-VocalQual",
         dict(osc=4, ftype=3, cutoff=1000, morph=rv),
         desc=f"Vokal {vowel} Qualitaet: Noise durch Formant bei morph={rv}. Prueft ob der Vokal {vowel} wirklich nach {vowel} klingt.",
         scoring="Spectral Contrast (Peak-to-Valley) der Formant-Peaks. Score 10: Prominenz >8dB.")
_agg("P8-VocalQual", "premium", [f"vocal_{v}" for v in "AEIOU"],
     desc="Vokal-Qualitaet: Klingen die 5 Vokale wirklich nach A/E/I/O/U?",
     method="Noise durch Formant bei 5 Vokal-Positionen. Spectral Contrast (Peak-to-Valley) der Formant-Peaks. Score 10: alle 5 Prominenz >8dB.")

# ── 21-Performance (3 recordings, special capture) ──
_reg("perf_16v", "21-Performance", dict(osc=1, ftype=0, cutoff=1000, reso=0.5), est=8.0,
     desc="Performance 16 Voices: 16 gleichzeitige Noten durch SVF. Prueft ob die Engine unter Last stabil bleibt.",
     scoring="Health-Check: kein Clipping, keine Dropouts, kein NaN. Informational.")
_reg("perf_32v", "21-Performance", dict(osc=1, ftype=0, cutoff=1000, reso=0.5), est=8.0,
     desc="Performance 32 Voices: 32 gleichzeitige Noten. Maximale Polyphonie-Last.",
     scoring="Health-Check: kein Clipping, keine Dropouts, kein NaN.")
_reg("perf_32v_auto", "21-Performance", dict(osc=1, ftype=0, cutoff=1000, reso=0.5), est=8.0,
     desc="Performance 32 Voices + Automation: 32 Noten, der Cutoff faehrt waehrend der Aufnahme 2000-500-2000 Hz.",
     scoring="Health-Check: kein Clipping, keine Dropouts, kein NaN.")
_agg("21-Performance", "digital", ["perf_16v", "perf_32v", "perf_32v_auto"], info=True,
     desc="Performance: Laeuft der Synth bei 16/32 Stimmen ohne Dropouts?",
     method="16 → 32 Stimmen + Filter-Automation. Health-Check: kein Clipping, keine Dropouts, kein NaN.")

# ── 23-SelfPitch: a filter that sounds by itself stands on its cutoff ──
for fn in SINGING:
    for hz in CUTOFFS_HZ:
        # White noise strikes the filter, then the oscillator is taken down:
        # what is recorded is the filter alone (filters_v2.py).
        _reg(recording(fn, hz), "23-SelfPitch",
             dict(osc=4, ftype=FILTER_NAMES.index(fn), cutoff=int(hz), reso=1.0), dur=1.0, est=3.0,
             desc=f"{fn} schwingt bei voller Resonanz von selbst, Cutoff {hz:g} Hz.",
             scoring="Tonhöhe je 200-ms-Fenster gegen den Cutoff, mit den Grenzen der Gruppe.")
_agg("23-SelfPitch", "quality", list(PITCH_RECORDINGS),
     desc="Steht ein selbst schwingendes Filter auf seinem Cutoff?",
     method="Volle Resonanz, kurz angespielt, Oszillator weg. Jedes 200-ms-Fenster höchstens 3 Cent neben dem Cutoff: "
            "die kleinste hörbare Tonhöhenänderung bei dieser Dauer (Moore 1974). Was schneller zittert, mittelt sich darin weg "
            "und wird von Sample zu Sample gemessen: höchstens 2,8 Cent effektiv. Stille ist kein Ergebnis.")


# ══════════════════════════════════════════════════════════════
# GROUP ALIASES — expand group name to recording names
# ══════════════════════════════════════════════════════════════

def expand_test_filter(names: set[str]) -> set[str]:
    """Expand group names to atomic recording names.
    'dispatch_SVF' stays as-is. '1-Dispatch' expands to 8 recordings."""
    from .test_names import recordings_of
    return recordings_of("filters", names)
