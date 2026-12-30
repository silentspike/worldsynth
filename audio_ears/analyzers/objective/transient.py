"""Transient/click detection — 3-layer: sample-domain + essentia + onset_detect."""
import numpy as np

from ...core.levels import at_voice_gain, at_voice_level


def _rms(segment: np.ndarray) -> float:
    if segment.size == 0:
        return 0.0
    return float(np.sqrt(np.mean(segment.astype(np.float64) ** 2) + 1e-30))


def _local_transient_support(
    signal: np.ndarray,
    delta: np.ndarray,
    sr: int,
    center: int,
    median_delta: float,
    hp_signal: np.ndarray | None,
) -> bool:
    """Corroborate onset-detected clicks with local transient evidence.

    librosa onset detection is useful as a supplemental signal, but on steady
    tonal material it can otherwise fire periodically and massively overcount.
    A candidate onset is only accepted when there is local evidence of a true
    broadband/transient event.
    """
    local_radius = max(1, int(sr * 0.003))
    context_radius = max(local_radius + 1, int(sr * 0.02))

    d_lo = max(0, center - local_radius)
    d_hi = min(delta.size, center + local_radius)
    c_lo = max(0, center - context_radius)
    c_hi = min(delta.size, center + context_radius)

    local_delta = delta[d_lo:d_hi]
    context_delta = delta[c_lo:c_hi]
    if local_delta.size == 0 or context_delta.size == 0:
        return False

    local_delta_peak = float(np.max(local_delta))
    context_delta_median = float(np.median(context_delta))
    context_delta_p95 = float(np.percentile(context_delta, 95))
    delta_threshold = max(
        at_voice_gain(1e-4),
        median_delta * 12.0,
        context_delta_median * 6.0,
        context_delta_p95 * 1.5,
    )
    if local_delta_peak >= delta_threshold:
        return True

    s_lo = max(0, center - local_radius)
    s_hi = min(signal.size, center + local_radius + 1)
    seg = signal[s_lo:s_hi]
    seg_rms = _rms(seg)
    if seg_rms > 1e-10:
        crest = float(np.max(np.abs(seg)) / seg_rms)
        if crest >= 12.0:
            return True

    if hp_signal is not None:
        hp_local = _rms(hp_signal[s_lo:s_hi])
        hp_ctx = _rms(hp_signal[max(0, center - context_radius):max(0, center - local_radius)])
        if hp_local > max(at_voice_gain(3e-4), hp_ctx * 2.0):
            return True

    return False


# How long the click detector of essentia takes to have a past to predict from.
ESSENTIA_SETTLE_S = 0.1


def detect_clicks(signal: np.ndarray, sr: int, notes: bool = True) -> dict:
    """3-layer click detector: delta-spikes + essentia ClickDetector + librosa onset_detect.

    Layer 1 (primary): Sample-domain — delta spikes, crest factor, HP energy
    Layer 2 (robust): essentia ClickDetector (LPC-based)
    Layer 3 (supplemental): librosa onset_detect (onset-strength envelope peaks)

    `notes=False`: without layer 3, for what holds no note (the difference of two recordings).
    """
    clicks = []

    # Layer 1: Sample-domain
    delta = np.abs(np.diff(signal))
    median_delta = np.median(delta)
    if median_delta > 1e-15:
        threshold = median_delta * 50
        for idx in np.where(delta > threshold)[0]:
            clicks.append({"sample": int(idx), "time_s": float(idx / sr),
                           "type": "delta_spike", "magnitude": float(delta[idx])})

    # Crest factor per 64-sample window
    hop = 64
    for i in range(0, len(signal) - hop, hop):
        block = signal[i:i + hop]
        peak = np.max(np.abs(block))
        rms = np.sqrt(np.mean(block ** 2))
        if rms > 1e-10 and peak / rms > 20:
            clicks.append({"sample": i, "time_s": float(i / sr),
                           "type": "crest_spike", "crest_factor": float(peak / rms)})

    # HP energy (>10kHz) — clicks have broadband energy
    hp = None
    if sr > 22000:
        try:
            from scipy.signal import butter, sosfilt

            sos = butter(4, 10000, btype='high', fs=sr, output='sos')
            hp = sosfilt(sos, signal)
            hp_rms_db = float(20 * np.log10(np.sqrt(np.mean(hp ** 2)) + 1e-30))
        except Exception:
            hp_rms_db = -200.0
    else:
        hp_rms_db = -200.0

    # Layer 2: essentia ClickDetector
    # The import is not inside the try: with the package missing this layer
    # used to be skipped without a word, and the same recording was judged
    # differently depending on which Python ran the suite (the system Python
    # has no essentia, /venv has).
    import essentia.standard as es
    try:
        # The detector skips frames below its silence threshold (-50 dB by
        # default). It is set here, 9 dB lower with the voice: otherwise a
        # release would be left out of the search earlier than it was.
        detector = es.ClickDetector(sampleRate=sr, silenceThreshold=int(round(at_voice_level(-50))))
        starts, ends = detector(signal.astype(np.float32))
    except Exception:
        starts, ends = [], []
    for s, e in zip(starts, ends):
        # The detector predicts each sample from the ones before. At the
        # start of a recording there are none, and it reports the first
        # steep edge of whatever wave is playing: cut the recording
        # anywhere and the report moves with the cut. As with the onsets
        # below, nothing in the first tenth of a second counts; a step
        # there is still found by the first layer.
        if s <= ESSENTIA_SETTLE_S:
            continue
        clicks.append({"sample": int(s * sr), "time_s": float(s),
                       "type": "essentia_click", "end_s": float(e)})

    # Layer 3: librosa onset_detect (supplemental)
    try:
        import librosa
        onsets = librosa.onset.onset_detect(
            y=signal.astype(np.float32), sr=sr, backtrack=False, units='time') if notes else []
        hard_click_times = [
            float(c["time_s"])
            for c in clicks
            if c["type"] != "onset_unexpected"
        ]
        for t in onsets:
            if t > 0.1:  # skip initial attack
                center = int(t * sr)
                near_hard_click = any(abs(ht - t) <= 0.012 for ht in hard_click_times)
                if near_hard_click or _local_transient_support(signal, delta, sr, center, median_delta, hp):
                    clicks.append({"sample": center, "time_s": float(t),
                                   "type": "onset_unexpected"})
    except Exception:
        pass

    # Deduplicate (merge clicks within 5ms)
    clicks.sort(key=lambda c: c["time_s"])
    deduped = []
    for c in clicks:
        if not deduped or c["time_s"] - deduped[-1]["time_s"] > 0.005:
            deduped.append(c)

    return {
        "click_count": len(deduped),
        "clicks": deduped[:50],
        "hp_energy_db": hp_rms_db,
        "has_clicks": len(deduped) > 0,
    }


def measure_decay_rate(signal: np.ndarray, sr: int, start_time: float = 0.05) -> dict:
    """Measure exponential decay (for Karplus-Strong, reverb tails)."""
    import librosa
    from scipy.optimize import curve_fit

    rms = librosa.feature.rms(y=signal.astype(np.float32), frame_length=1024, hop_length=256)[0]
    times = librosa.frames_to_time(np.arange(len(rms)), sr=sr, hop_length=256)
    start_idx = np.argmin(np.abs(times - start_time))
    t = times[start_idx:] - times[start_idx]
    y = rms[start_idx:]
    y = y[y > 1e-10]
    t = t[:len(y)]

    if len(y) < 5:
        return {"tau_s": 0, "rt60_s": 0, "error": "insufficient data"}

    def exp_decay(t, A, tau):
        return A * np.exp(-t / tau)

    try:
        popt, _ = curve_fit(exp_decay, t, y, p0=[y[0], 0.5], maxfev=2000)
        return {
            "amplitude": float(popt[0]),
            "tau_s": float(popt[1]),
            "rt60_s": float(popt[1] * np.log(1000)),
        }
    except Exception:
        return {"tau_s": 0, "rt60_s": 0, "error": "curve_fit failed"}


def bend_over_level(signal: np.ndarray) -> float:
    """Sharpest bend of a signal over its highest sample.

    A sine of level A bends by A times the square of its frequency (in
    radians a sample) and no more, however many copies of it an effect adds
    up. A step in the signal bends it many times more: 30 to 150 times where
    a control of the delay or the reverb was jumped to under a held sine.
    """
    signal = np.asarray(signal, dtype=np.float64)
    top = float(np.abs(signal).max())
    if top <= 0.0 or len(signal) < 3:
        return 0.0
    return float(np.abs(np.diff(signal, 2)).max() / top)


def sine_bend(hz: float, sr: int) -> float:
    """What `bend_over_level` reads of a sine of `hz` at most: the second difference of its samples at the top, over that top."""
    return float((2.0 * np.sin(np.pi * hz / sr)) ** 2)


def turned_without_step(signal: np.ndarray, sr: int, turned_at_s, pitch_factors=None,
                        steady_s=(0.2, 0.85), window_s: float = 1.0, lead_s: float = 0.1,
                        steady: float | None = None) -> dict:
    """Controls turned under a held sine: how sharply the sound bends against the steady sound.

    `turned_at_s` are the moments (in the recording) at which a control was
    turned in one go; `pitch_factors` say by how much each may raise the
    pitch while it goes over (a gliding delay time: 1.5), 1 for the rest.
    Each window starts a little before its moment, as the moments are known
    to a few hundredths of a second only. `steady` is the bend of the sound
    where it is known (`sine_bend`); without it, it is read from `steady_s`,
    which has to be as loud as what comes after: a quiet stretch over the
    floor of a loop bends more, and everything is held against that. Returns
    the steady measure, the measure of each window against what is allowed,
    and the worst of them.
    """
    signal = np.asarray(signal, dtype=np.float64)
    if steady is None:
        steady = bend_over_level(signal[int(steady_s[0] * sr): int(steady_s[1] * sr)])
    factors = list(pitch_factors) if pitch_factors is not None else [1.0] * len(turned_at_s)
    against = []
    for at, factor in zip(turned_at_s, factors):
        piece = signal[int(max(at - lead_s, 0.0) * sr): int((at - lead_s + window_s) * sr)]
        allowed = steady * factor * factor
        against.append(bend_over_level(piece) / allowed if allowed > 0.0 else float("inf"))
    return {"steady": steady, "against": against, "worst": max(against) if against else 0.0}


def step_score(worst: float) -> int:
    """10 where nothing bends more than the steady sound allows (15 % for the measurement), 0 where a step shows."""
    return 10 if worst <= 1.15 else 9 if worst <= 1.5 else 8 if worst <= 2.5 else 5 if worst <= 10.0 else 0


def swept_without_step(signal: np.ndarray, sr: int, window_s: float = 0.004, beside_s: float | None = None) -> dict:
    """A control swept under a held sine: how sharply the sound bends against its level at that moment.

    While a filter is swept the level of the sine changes by tens of dB, and
    quickly: neither one measure over the whole recording nor the highest
    sample of a longer window is the level at the place of a bend. So every
    bend is held against the envelope of the sound at that very sample (the
    magnitude of the analytic signal). For a sine that ratio rises to the
    square of its frequency once in every half period, whatever its level
    does; the middle of what windows of 4 ms show is that square, and a step
    stands out of it. Returns that middle, the worst window against it, and
    where it lies.

    `beside_s`: hold each window against the middle of those this close to it
    on both sides, not against that of the whole recording. For a control that
    changes the waveform itself (a drive): partials bend with the square of
    their number, and the middle of the recording is right for none of it.
    A fault that lasts longer than `beside_s` raises the measure it is held
    against, and reads smaller than it is.
    """
    from scipy.signal import hilbert

    signal = np.asarray(signal, dtype=np.float64)
    envelope = np.abs(hilbert(signal))
    bend = np.abs(np.diff(signal, 2))
    level = envelope[1:-1]
    # Where there is next to nothing, the ratio measures noise.
    ratio = np.where(level > level.max() * 1e-3, bend / np.maximum(level, 1e-12), 0.0)
    size = int(window_s * sr)
    # The ends of the recording are where the analytic signal is least exact.
    edge = int(0.02 * sr)
    tops = [ratio[start:start + size].max() for start in range(edge, len(ratio) - size - edge, size)]
    if not tops:
        return {"middle": 0.0, "worst": float("inf"), "at_s": 0.0}
    middle = float(np.median(tops))
    if middle <= 0.0:
        return {"middle": middle, "worst": float("inf"), "at_s": (edge + int(np.argmax(tops)) * size) / sr}
    if beside_s is None:
        against = np.full(len(tops), middle)
    else:
        reach = max(2, int(round(beside_s / window_s)))
        against = np.array([np.median(tops[max(0, i - reach):i + reach + 1]) for i in range(len(tops))])
    off = np.array(tops) / np.maximum(against, 1e-12)
    worst_i = int(np.argmax(off))
    return {"middle": middle, "worst": float(off[worst_i]), "at_s": (edge + worst_i * size) / sr}


def level_swing_db(signal: np.ndarray, sr: int) -> float:
    """How far the level of a held sine goes up and down: whether a sweep reached the sound at all."""
    from scipy.signal import hilbert
    level = np.abs(hilbert(np.asarray(signal, dtype=np.float64)))[int(0.1 * sr):-int(0.1 * sr)]
    return float(20.0 * np.log10(level.max() / max(level.min(), 1e-9))) if len(level) else 0.0


# A burst counts as a click when it stands this far over the level above
# HP_BURST_HZ on both sides of it and is no more than this far under the
# signal: 60 dB under a signal heard at 80 dB SPL is about 20 dB SPL between
# 6 and 20 kHz, near the threshold of hearing there.
HP_BURST_HZ = 6000.0
BURST_OVER_CONTEXT_DB = 20.0
BURST_UNDER_SIGNAL_DB = 60.0


def hf_bursts(
    signal: np.ndarray,
    sr: int,
    hp_hz: float = HP_BURST_HZ,
    win_ms: float = 1.0,
    context_ms: float = 20.0,
    over_context_db: float = BURST_OVER_CONTEXT_DB,
    under_signal_db: float = BURST_UNDER_SIGNAL_DB,
) -> list[dict]:
    """Short bursts above `hp_hz` in material that has little there.

    For tones whose partials lie under `hp_hz` (a sine chord through a
    filter): a jump of the wave, as when a filter is switched without a
    crossfade, spreads over the whole spectrum. Each 1 ms window of the
    high-passed signal is held against the median of the 20 ms before and
    after it, the larger of the two, so that a change of the steady level
    from one sound to the next is no click. Returns one entry per burst
    (time, its level under the signal in dB).
    """
    from scipy.signal import butter, sosfiltfilt

    x = np.asarray(signal, dtype=np.float64)
    win = max(1, int(round(sr * win_ms / 1000.0)))
    n = len(x) // win
    if n < 8:
        return []
    sos = butter(6, hp_hz, btype="high", fs=sr, output="sos")
    hp = sosfiltfilt(sos, x)
    env = np.sqrt(np.mean(hp[: n * win].reshape(n, win) ** 2, axis=1) + 1e-30)
    sig_rms = float(np.sqrt(np.mean(x ** 2) + 1e-30))
    floor = sig_rms * 10 ** (-under_signal_db / 20.0)
    over = 10 ** (over_context_db / 20.0)
    ctx = max(2, int(round(context_ms / win_ms)))
    gap = 2  # windows left out next to the candidate: a click is 1-3 ms
    hot = np.zeros(n, dtype=bool)
    for i in range(ctx + gap, n - ctx - gap):
        if env[i] <= floor:
            continue
        before = np.median(env[i - gap - ctx: i - gap])
        after = np.median(env[i + gap + 1: i + gap + 1 + ctx])
        hot[i] = env[i] > over * max(before, after)
    bursts = []
    i = 0
    while i < n:
        if not hot[i]:
            i += 1
            continue
        j = i
        while j + 1 < n and hot[j + 1]:
            j += 1
        peak = float(np.max(env[i: j + 1]))
        bursts.append({"time_s": float((i * win) / sr),
                       "under_signal_db": float(20 * np.log10(sig_rms / peak))})
        i = j + 1
    return bursts
