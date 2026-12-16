"""Vocoder/Formant test suite — intelligibility, formant tracking, band behavior."""
import threading
import time
import numpy as np
from ..core.capture import record_and_load, SAMPLE_RATE
from ..core.loop_verdicts import judge_copies
from ..core.reading import TARGET
from ..core.transport import TransportAdapter
from ..analyzers.objective import smoothed_psd
from ..analyzers.perceptual import measure_harshness
from ..analyzers.musical import measure_intelligibility
from .lfo_env import A_LOWER_SINE_HZ, HELD_NOTE, judge_smooth, report


# F1 of a vowel lies between 150 Hz and 1 kHz for every vowel the filter has
# (I 270, U 300, E 530, O 570, A 730). It was read as the lowest peak of one
# unsmoothed FFT of noise over an absolute level: noise's bins scatter by
# 5 dB and more, and the level was set against a voice of earlier days, so
# E and U had no peak over it (0 Hz) and I gave its F2 (2299 Hz). Now: the
# power spectrum averaged over segments (Welch), smoothed over a sixth of an
# octave, and in that range F1 by the rule every suite uses (core/formants.py:
# the lowest peak that stands out of the spectrum around it, not the highest
# point, which for an O or a U with the louder F2 is F2).
F1_RANGE = (150.0, 1000.0)


def first_formant(x: np.ndarray, sr: int) -> float:
    f, db = smoothed_psd(x, sr, *F1_RANGE)
    if not len(f):
        return 0.0
    from ..core.formants import lowest_prominent_peak
    return lowest_prominent_peak(f, db, *F1_RANGE)


# The morph of the formant filter and the F1 of the vowel it stands for.
VOWELS = {"A": (0.0, 730), "E": (0.25, 530), "I": (0.5, 270), "O": (0.75, 570), "U": (1.0, 300)}
CLARITY = "vocoder_band_clarity"
RECORDINGS = {
    "1-VowelIdentity": [f"vocoder_vowel_{vowel}" for vowel in VOWELS],
    "2-BandClarity": [CLARITY],
    "3-Harshness": [CLARITY],
    "4-ClickFree": ["vocoder_transitions"],
}


def get_result_recording_map() -> dict[str, list[str]]:
    return {name: list(takes) for name, takes in RECORDINGS.items()}


def judge_vowels(takes) -> dict:
    """1-VowelIdentity: the F1 of each vowel where the filter's table has it."""
    found = {vowel: first_formant(sig[int(sr * 0.2):], sr) for vowel, (sig, sr) in zip(VOWELS, takes)}
    hit = [vowel for vowel, f1 in found.items() if f1 > 0 and abs(f1 - VOWELS[vowel][1]) < 250]
    score = len(hit) / len(VOWELS) * 10
    return {"name": "1-VowelIdentity", "objective_score": score, "passed": score >= TARGET,
            "detail": f"{len(hit)}/{len(VOWELS)} vowels: " + ", ".join(f"{v} F1 {f1:.0f} Hz ({VOWELS[v][1]})" for v, f1 in found.items())}


def judge_clarity(takes) -> dict:
    """2-BandClarity: the vowel shows its formants as peaks."""
    sig, sr = takes[0]
    read = measure_intelligibility(sig[int(sr * 0.3):], sr)
    clear = read.get("formant_peak_count", 0) >= 2
    return {"name": "2-BandClarity", "objective_score": 10 if clear else 6, "passed": clear,
            "detail": f"spectral contrast {read.get('spectral_contrast', 0):.1f}, {read.get('formant_peak_count', 0)} formant peaks"}


def judge_harshness(takes) -> dict:
    """3-Harshness: no narrow peaks between 2 and 6 kHz."""
    sig, sr = takes[0]
    peaks = measure_harshness(sig[int(sr * 0.3):], sr)["narrow_peaks_2_6k"]
    return {"name": "3-Harshness", "objective_score": 10 if peaks < 5 else 6, "passed": peaks < 5,
            "detail": f"{peaks} narrow peaks between 2 and 6 kHz"}


def judge_transitions(takes, copy: bool = False) -> dict:
    """4-ClickFree: the vowel turned from A to U under a held sine leaves no step."""
    return judge_smooth(takes, "4-ClickFree", "from A to U in ten steps under a 1047 Hz sine", copy=copy, beside_s=0.05,
                        as_at_hz=A_LOWER_SINE_HZ)


def score_ur22_semantic(results: list[dict], calibration: dict) -> None:
    """Every test on the loopback by the rule of the capture; the lower score stands."""
    judge_copies(results, calibration, {name: (RECORDINGS[name], rule) for name, rule in {
        "1-VowelIdentity": judge_vowels,
        "2-BandClarity": judge_clarity,
        "3-Harshness": judge_harshness,
        "4-ClickFree": lambda takes: judge_transitions(takes, copy=True),
    }.items()})


def run_vocoder_formant_suite(adapter: TransportAdapter, calibration: dict) -> list[dict]:
    """Run vocoder/formant sub-tests."""
    fixture = adapter.fixture
    ws_send = adapter.ws_send
    results = []

    def sp(param_id, value):
        """Send param via raw WS."""
        adapter.set_param(param_id, value)

    def setup_formant(vowel=0.0):
        sp(fixture.get("osc_engine", 10), 4)  # noise
        sp(fixture.get("osc_level", 13), 1.0)
        sp(fixture.get("filter_type", 30), 3)  # formant
        sp(fixture.get("filter_cutoff", 31), 1000)
        # The vowel is the formant filter's morph (A 0 to U 1); the resonance,
        # its sharpness, stays at the width as sung (WP-444/WP-513).
        sp(fixture.get("filter_resonance", 32), 0.0)
        sp(fixture.get("filter_morph", 39), vowel)
        for pid in fixture.get("fx_bypass_params", []):
            sp(pid, 0.0)
        time.sleep(0.02)

    # 1: Vowel Identity (A/E/I/O/U recognizable)
    print("\n  [1/4] Vowel Identity...")
    takes = []
    for vowel, (morph, _) in VOWELS.items():
        setup_formant(morph)
        adapter.note_on(60, 100)
        takes.append(record_and_load(ws_send, f"vocoder_vowel_{vowel}", 1.5))
        adapter.note_off(60)
    report(results, judge_vowels(takes))

    # 2: Formant band clarity
    print("\n  [2/4] Band Clarity...")
    setup_formant()  # vowel A
    adapter.note_on(60, 100)
    sig, sr = record_and_load(ws_send, CLARITY, 2.0)
    adapter.note_off(60)
    report(results, judge_clarity([(sig, sr)]))

    # 3: Harshness per band
    print("\n  [3/4] Band Harshness...")
    report(results, judge_harshness([(sig, sr)]))

    # 4: Click-free vowel transitions
    print("\n  [4/4] Click-free Transitions...")
    setup_formant()
    # Under a held sine: in the noise of the other tests no step can be told
    # from the noise, and the step detector found none whatever the filter did.
    sp(fixture.get("osc_engine", 10), 0)
    adapter.note_on(HELD_NOTE, 100)
    time.sleep(0.3)
    # Recorded while the vowels change: the sweep ran to its end before the
    # recording began, which then held one vowel at rest and could not fail
    # at any change (#538, A8).
    box = {}
    recorder = threading.Thread(target=lambda: box.update(got=record_and_load(ws_send, "vocoder_transitions", 2.0)))
    recorder.start()
    time.sleep(0.2)
    for step in range(10):
        sp(fixture.get("filter_morph", 39), step / 9)
        time.sleep(0.15)
    recorder.join()
    sig, sr = box["got"]
    adapter.note_off(HELD_NOTE)
    report(results, judge_transitions([(sig, sr)]))

    for result in results:
        result.setdefault("gate", "quality")  # without one neither Gate C nor Gate D reads it

    total = sum(r["objective_score"] for r in results)
    print(f"\n  Vocoder/Formant Suite: {total:.1f}/{len(results)*10}")
    return results
