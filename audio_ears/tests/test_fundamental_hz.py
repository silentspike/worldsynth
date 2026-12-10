"""fundamental_hz measures to a fraction of a cent and leans towards nothing (#538, A5)."""
import numpy as np

from audio_ears.analyzers.objective import fundamental_hz, pitch_track

SR = 48000


def _saw(hz, seconds=1.0):
    t = np.arange(int(SR * seconds)) / SR
    k = np.arange(1, int(SR / 2 / hz) + 1)
    return (-2 / np.pi * np.sum(np.sin(2 * np.pi * np.outer(t, k * hz)) / k, axis=1)).astype(np.float32)


def test_a_saw_off_by_a_few_cents_reads_those_cents():
    # The cases pyin got wrong: A4 exact read +5.00, C4 and C2 at +6 read 4.97 and 4.90.
    for target, off in ((440.0, 0.0), (261.626, 6.0), (65.406, 6.0), (65.406, 0.0), (261.626, 1.0)):
        true_hz = target * 2 ** (off / 1200)
        found = fundamental_hz(_saw(true_hz), SR, target)
        assert abs(found["cents_off"] - off) < 0.05, (target, off, found)


def test_pyin_steps_in_tenths_of_a_semitone():
    # Why it is not used for cents: an exact A4 reads 5 cents sharp.
    assert abs(pitch_track(_saw(440.0), SR, 440.0)["cents_error"] - 5.0) < 0.5


def test_nothing_near_the_target_is_said_so():
    found = fundamental_hz(_saw(440.0 * 1.5), SR, 440.0)
    assert found["hz"] == 0.0 and found["share_db"] < -30.0


def test_a_comb_on_noise_is_read_from_the_period_of_its_peaks():
    from scipy.signal import lfilter
    from audio_ears.analyzers.objective import comb_pitch_hz
    rng = np.random.default_rng(5)
    noise = rng.standard_normal(SR * 2)
    period = SR / 440.0
    d = int(period)
    frac = period - d
    # A feedback comb at 440 Hz (the fraction of its delay linearly interpolated).
    a = np.zeros(d + 2)
    a[0] = 1.0
    a[d] -= 0.57 * (1 - frac)
    a[d + 1] -= 0.57 * frac
    y = lfilter([1.0], a, noise)
    true_peak = SR / period
    found = comb_pitch_hz(y, SR, 440.0)
    assert abs(1200 * np.log2(found["hz"] / true_peak)) < 2.0, found
