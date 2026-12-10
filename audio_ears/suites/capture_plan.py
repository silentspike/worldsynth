"""Capture Plan — defines WHAT to record, separate from analysis.

Each entry: (name, setup_params, note, duration, extra_actions)
The runner executes all captures first (Phase 1), then analyzes (Phase 2).
This ensures no Python analysis runs during audio capture.
"""


def build_filter_capture_plan():
    """Build the full list of recordings needed for the filter suite.

    Returns list of dicts:
        name: recording name
        setup: dict of param settings
        note: MIDI note to play (or list for chords)
        dur: recording duration in seconds
        pre_actions: list of (action, params) to do before recording
        post_actions: list of (action, params) to do after recording
    """
    FILTER_NAMES = ['SVF', 'Ladder', 'Comb', 'Formant', 'Phaser', 'Diode', 'K35', 'SallenKey']
    plan = []

    def add(name, osc=1, ftype=0, cutoff=1000, reso=0.0, drive=0.0,
            note=60, dur=1.5, morph=0.0, keytrack=0.0, extra_params=None):
        entry = {
            "name": name,
            "setup": {
                "osc_engine": osc, "osc_level": 1.0,
                "osc2_level": 0.0, "osc3_level": 0.0,
                "filter_type": ftype, "filter_cutoff": cutoff,
                "filter_resonance": reso, "filter_drive": drive,
                "filter_morph": morph, "filter_keytrack": keytrack,
                "filter2_type": 0,
                "env_attack": 0.005, "env_sustain": 1.0, "env_release": 0.05,
            },
            "note": note, "dur": dur,
        }
        if extra_params:
            entry["setup"].update(extra_params)
        plan.append(entry)

    # ── Hard Gate recordings ──
    # 1-Dispatch: 8 filter types
    for idx, name in enumerate(FILTER_NAMES):
        add(f"filter_dispatch_{name}", ftype=idx, cutoff=1000, reso=0.5)

    # 2-Slope: noise through 4 filters
    for name, ftype in [("SVF", 0), ("Ladder", 1), ("Diode", 5), ("SallenKey", 7)]:
        add(f"filter_slope_{name}", osc=4, ftype=ftype, cutoff=1000, reso=0.0)

    # 3-SelfOsc: high reso, no osc input
    for name, ftype in [("SVF", 0), ("Ladder", 1), ("Diode", 5)]:
        add(f"filter_selfosc_{name}", osc=4, ftype=ftype, cutoff=1000, reso=1.0,
            dur=2.0, extra_params={"osc_level": 0.0})

    # 4-ResoChar: sine through filters with reso
    for name, ftype in [("SVF", 0), ("Ladder", 1), ("Diode", 5), ("K35", 6)]:
        add(f"filter_reso_{name}", osc=0, ftype=ftype, cutoff=2000, reso=0.7, note=69)

    # 5-BassComp: saw through SVF+Ladder at reso 0 and 0.8
    for name, ftype in [("SVF", 0), ("Ladder", 1)]:
        add(f"filter_bass_{name}_r0", osc=1, ftype=ftype, cutoff=800, reso=0.0, note=45)
        add(f"filter_bass_{name}_r08", osc=1, ftype=ftype, cutoff=800, reso=0.8, note=45)

    # 6-Drive: clean vs driven SVF
    add("filter_drive_clean", osc=0, ftype=0, cutoff=2000, reso=0.3, drive=0.0, note=69)
    add("filter_drive_07", osc=0, ftype=0, cutoff=2000, reso=0.3, drive=0.7, note=69)

    # 7-Morph: 3 morph positions
    for m in [0.0, 0.5, 1.0]:
        add(f"filter_morph_{m}", osc=1, ftype=0, cutoff=1500, reso=0.3, morph=m)

    # 8-KeyTrack: 3 notes with keytrack=1
    for midi_note in [36, 60, 84]:
        add(f"filter_kt_{midi_note}", osc=1, ftype=0, cutoff=2000, reso=0.3,
            keytrack=1.0, note=midi_note)

    # 9-CutoffAcc: noise reference + 2 cutoffs
    add("filter_cutoff_ref", osc=4, ftype=0, cutoff=20000, reso=0.0)
    for fc in [500, 2000]:
        add(f"filter_cutoff_{fc}", osc=4, ftype=0, cutoff=fc, reso=0.0)

    # 10-CombPitch
    add("filter_comb_pitch", osc=4, ftype=2, cutoff=440, reso=0.7)

    # 11-Formant
    for vowel, reso_val in [("A", 0.0), ("U", 1.0)]:
        add(f"filter_formant_{vowel}", osc=4, ftype=3, cutoff=1000, morph=reso_val)

    # 12-Stability: 8 filters × 2 extremes
    for ftype_idx in range(8):
        for cutoff_val, reso_val in [(20, 0), (20000, 1.0)]:
            add(f"filter_stab_{FILTER_NAMES[ftype_idx]}_{cutoff_val}_{reso_val}",
                osc=1, ftype=ftype_idx, cutoff=cutoff_val, reso=reso_val)

    # 13-VowelMorph
    for step in range(5):
        add(f"filter_vowelmorph_{step}", osc=4, ftype=3, cutoff=1000, morph=step/4.0)

    # 14-CombChar
    for reso_val, label in [(0.2, "lo"), (0.9, "hi")]:
        add(f"filter_ks_{label}", osc=4, ftype=2, cutoff=440, reso=reso_val, dur=1.5)

    # 15-DualRouting
    add("filter_dual_serial", osc=1, ftype=0, cutoff=3000, reso=0.0, note=36,
        extra_params={"filter2_type": 2, "filter2_cutoff": 500, "filter2_resonance": 0.0})
    # The same pair beside each other and split left/right (#529).
    for routing, label in ((1, "parallel"), (2, "split")):
        add(f"filter_dual_{label}", osc=1, ftype=0, cutoff=3000, reso=0.0, note=36,
            extra_params={"filter2_type": 2, "filter2_cutoff": 500, "filter2_resonance": 0.0, "filter_routing": routing})

    # ── Quality Gate recordings ──
    # 16-Transient
    for name, ftype in [("SVF", 0), ("Ladder", 1), ("K35", 6)]:
        add(f"filter_transient_{name}", osc=1, ftype=ftype, cutoff=2000, reso=0.5,
            extra_params={"env_attack": 0.001, "env_decay": 0.3, "env_sustain": 0.2, "env_release": 0.1})

    # 18-GainMatch
    for name, ftype in [("SVF", 0), ("Ladder", 1), ("Diode", 5), ("K35", 6), ("SallenKey", 7)]:
        add(f"filter_gain_{name}", osc=1, ftype=ftype, cutoff=2000, reso=0.0, note=69)

    # 19-Stereo (uses record_raw directly for L/R, but same setup)
    for name, ftype in [("SVF", 0), ("Ladder", 1)]:
        add(f"filter_stereo_{name}", osc=1, ftype=ftype, cutoff=3000, reso=0.3,
            extra_params={6: 0.0})  # master_pan center

    # ── Digital measurement recordings ──
    # 22-NoiseFloor
    for name, ftype in [("SVF", 0), ("Ladder", 1), ("Diode", 5), ("K35", 6)]:
        add(f"filter_nf_{name}", osc=0, ftype=ftype, cutoff=1000, reso=0.0,
            dur=1.0, extra_params={"osc_level": 0.0})

    # 24-DynRange
    for name, ftype in [("SVF", 0), ("Ladder", 1)]:
        add(f"filter_dr_{name}", osc=0, ftype=ftype, cutoff=5000, reso=0.0, note=69)

    # 25-Aliasing
    for name, ftype in [("SVF", 0), ("Ladder", 1)]:
        add(f"filter_alias_{name}", osc=1, ftype=ftype, cutoff=10000, reso=0.0, note=84)

    return plan
