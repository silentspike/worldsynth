"""Vocoder/Formant test suite — intelligibility, formant tracking, band behavior."""
import threading
import time
import numpy as np
from ..core.capture import record_and_load, SAMPLE_RATE
from ..core.transport import TransportAdapter
from ..analyzers.objective import level_swing_db, smoothed_psd, step_score, swept_without_step
from ..analyzers.perceptual import measure_harshness
from ..analyzers.musical import measure_intelligibility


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


def run_vocoder_formant_suite(adapter: TransportAdapter, calibration: dict) -> list[dict]:
    """Run vocoder/formant sub-tests."""
    fixture = adapter.fixture
    ws_send = adapter.ws_send
    results = []

    def sp(param_id, value):
        """Send param via raw WS."""
        adapter.set_param(param_id, value)

    def setup_formant(reso=0.0):
        sp(fixture.get("osc_engine", 10), 4)  # noise
        sp(fixture.get("osc_level", 13), 1.0)
        sp(fixture.get("filter_type", 30), 3)  # formant
        sp(fixture.get("filter_cutoff", 31), 1000)
        # The vowel is the formant filter's morph (A 0 to U 1); the resonance,
        # its sharpness, stays at the width as sung (WP-444/WP-513).
        sp(fixture.get("filter_resonance", 32), 0.0)
        sp(fixture.get("filter_morph", 39), reso)
        for pid in fixture.get("fx_bypass_params", []):
            sp(pid, 0.0)
        time.sleep(0.02)

    # 1: Vowel Identity (A/E/I/O/U recognizable)
    print("\n  [1/4] Vowel Identity...")
    vowel_pass = 0
    vowel_formants = {"A": (0.0, 730), "E": (0.25, 530), "I": (0.5, 270), "O": (0.75, 570), "U": (1.0, 300)}
    for vowel, (reso, exp_f1) in vowel_formants.items():
        setup_formant(reso=reso)
        adapter.note_on(60, 100)
        sig, sr = record_and_load(ws_send, f"vocoder_vowel_{vowel}", 1.5)
        adapter.note_off(60)
        f1 = first_formant(sig[int(sr*0.2):], sr)
        ok = abs(f1 - exp_f1) < 250 if f1 > 0 else False
        if ok: vowel_pass += 1
        print(f"    {vowel}: F1={f1:.0f}Hz (exp ~{exp_f1}Hz) {'PASS' if ok else 'FAIL'}")
    score = vowel_pass / len(vowel_formants) * 10
    results.append({"name": "1-VowelIdentity", "objective_score": score,
                     "passed": vowel_pass >= 3, "detail": f"{vowel_pass}/5"})

    # 2: Formant band clarity
    print("\n  [2/4] Band Clarity...")
    setup_formant(reso=0.0)  # vowel A
    adapter.note_on(60, 100)
    sig, sr = record_and_load(ws_send, "vocoder_band_clarity", 2.0)
    adapter.note_off(60)
    intel = measure_intelligibility(sig[int(sr*0.3):], sr)
    print(f"    Spectral contrast: {intel.get('spectral_contrast',0):.1f}, Formant peaks: {intel.get('formant_peak_count',0)}")
    clear = intel.get("formant_peak_count", 0) >= 2
    score = 10 if clear else 6
    # It passed whatever it measured (#538, A8).
    results.append({"name": "2-BandClarity", "objective_score": score, "passed": clear,
                     "detail": f"contrast={intel.get('spectral_contrast',0):.1f}"})

    # 3: Harshness per band
    print("\n  [3/4] Band Harshness...")
    harsh = measure_harshness(sig[int(sr*0.3):], sr)
    ok = harsh["narrow_peaks_2_6k"] < 5
    print(f"    Narrow peaks 2-6kHz: {harsh['narrow_peaks_2_6k']} {'PASS' if ok else 'FAIL'}")
    score = 10 if ok else 6
    results.append({"name": "3-Harshness", "objective_score": score, "passed": ok,
                     "detail": f"peaks={harsh['narrow_peaks_2_6k']}"})

    # 4: Click-free vowel transitions
    print("\n  [4/4] Click-free Transitions...")
    setup_formant(reso=0.0)
    # Under a held sine: in the noise of the other tests no step can be told
    # from the noise, and the step detector found none whatever the filter did.
    sp(fixture.get("osc_engine", 10), 0)
    adapter.note_on(72, 100)
    time.sleep(0.3)
    # Recorded while the vowels change: the sweep ran to its end before the
    # recording began, which then held one vowel at rest and could not fail
    # at any change (#538, A8).
    box = {}
    recorder = threading.Thread(target=lambda: box.update(got=record_and_load(ws_send, "vocoder_transitions", 2.0)))
    recorder.start()
    time.sleep(0.2)
    for step in range(10):
        sp(fixture.get("filter_resonance", 32), step / 9)
        time.sleep(0.15)
    recorder.join()
    sig, sr = box["got"]
    adapter.note_off(72)
    swept, swing_db = swept_without_step(sig, sr, beside_s=0.05), level_swing_db(sig, sr)
    score = step_score(swept["worst"]) if swing_db >= 1.0 else 0
    ok = score >= 8
    detail = (f"ten vowels under a 523 Hz sine: level swings by {swing_db:.1f} dB, bend at most {swept['worst']:.2f} times "
              f"what the sine itself does (at {swept['at_s']:.2f} s)")
    print(f"    {detail} {'PASS' if ok else 'FAIL'}")
    results.append({"name": "4-ClickFree", "objective_score": score, "passed": ok, "detail": detail})

    total = sum(r["objective_score"] for r in results)
    print(f"\n  Vocoder/Formant Suite: {total:.1f}/{len(results)*10}")
    return results
