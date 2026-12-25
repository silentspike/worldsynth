"""The vocoder of the effect chain (WP-451): Classic (filter bank) and Clear
(linear prediction on a warped scale).

The modulator is a synthetic voice whose envelope is known (an impulse
train with a glottal tilt of -12 dB an octave through five formant
resonators, as in the models of WP-451), played into the engine's audio input
from a file (WS audio_in_file). The carrier is white noise from the
oscillator, so the output's spectrum is the envelope the vocoder put on it.
What the models gave (vocoder-models, issue WP-451) sets the limits, with room
for a real engine: the shape of a vowel under 4 kHz Classic 4.1 / 5.2 dB at
110 / 220 Hz, Clear 2.2 to 3.0 dB; the first formant after a shift of s
semitones at 2^(s/12) to 0.7 % (Clear).
"""
from __future__ import annotations

import json
import math
from pathlib import Path

import numpy as np
from scipy import signal as sg
from scipy.io import wavfile

from ..core import reference_take
from ..core.checks import Check, Rig, Takes, recording_map, run_checks
from ..core.reading import Reading, at_least, at_most, near
from ..core.transport import TransportAdapter

OSC_WAVE, OSC_LEVEL = 10, 13
FILTER_BYPASS = 28
AMP_ATTACK, AMP_DECAY, AMP_SUSTAIN, AMP_RELEASE = 40, 41, 42, 43
VOC_BANDS, VOC_MIX = 78, 79
VOC_MODE, VOC_FORMANT, VOC_RESPONSE = 297, 298, 299
VOC_SIBILANCE, VOC_FLATTEN = 370, 371
WAVE_SINE, WAVE_NOISE = 0, 4
CLASSIC, CLEAR = 0, 1
NOTE = 48
SECONDS = 2.0
SKIP_S = 0.4

VOWELS = {
    "a": ([730, 1090, 2440, 3300, 3750], [130, 70, 160, 250, 200]),
    "i": ([270, 2290, 3010, 3300, 3750], [60, 90, 200, 250, 200]),
    "u": ([300, 870, 2240, 3300, 3750], [65, 110, 140, 250, 200]),
}
WHERE_CLASSIC = "src/dsp/effects/vocoder_classic.zig"
WHERE_CLEAR = "src/dsp/effects/vocoder_clear.zig"


def _resonator(f, bw, sr):
    r = math.exp(-math.pi * bw / sr)
    a = [1.0, -2.0 * r * math.cos(2.0 * math.pi * f / sr), r * r]
    b = [sum(a)]  # unity at DC
    return b, a


# What the engine plays of a modulator file before it starts it again: the
# file is set before the take begins and runs on over it.
LOOP_S = SECONDS + 1.0
SETTLE_S = 1.0


def voice(vowel: str, f0: float, sr: int, seconds: float = LOOP_S, level: float = 0.1) -> np.ndarray:
    """The synthetic voice: impulses at f0, -12 dB an octave above 100 Hz,
    five formants. Settled and cut to whole periods, so that the engine plays
    it over again without a seam: a file of 2 s started again inside the
    take, the formants cut in their ringing, and the click filled /u/'s
    valley above 1 kHz (16.8 dB off in that stretch, 6.7 elsewhere)."""
    period = max(1, int(round(sr / f0)))
    settle = int(math.ceil(SETTLE_S * sr / period)) * period
    n = settle + int(math.ceil(seconds * sr / period)) * period
    x = np.zeros(n)
    x[::period] = 1.0
    x -= 1.0 / period
    for _ in range(2):
        x = sg.lfilter([1.0 - math.exp(-2 * math.pi * 100.0 / sr)], [1.0, -math.exp(-2 * math.pi * 100.0 / sr)], x)
    for f, bw in zip(*VOWELS[vowel]):
        b, a = _resonator(f, bw, sr)
        x = sg.lfilter(b, a, x)
    x = x[settle:]
    return x * level / np.sqrt(np.mean(x ** 2))


def true_db(vowel: str, freqs: np.ndarray, sr: int) -> np.ndarray:
    """The voice's envelope in dB at `freqs` (formants times the tilt)."""
    w = 2 * np.pi * freqs / sr
    h = np.ones_like(freqs, dtype=complex)
    for f, bw in zip(*VOWELS[vowel]):
        b, a = _resonator(f, bw, sr)
        _, hh = sg.freqz(b, a, worN=w)
        h *= hh
    tilt = 1.0 / (1.0 + (freqs / 100.0) ** 2)
    return 20 * np.log10(np.abs(h) * tilt + 1e-30)


# The floor of the shape measure under the vowel's strongest formant (dB).
FLOOR_DB = 60.0


def shape_off_db(take: np.ndarray, sr: int, vowel: str, lo: float = 150.0, hi: float = 4000.0) -> float:
    """RMS dB of the output's smoothed spectrum against the true envelope (mean taken out), lo..hi."""
    # Bins of 4 Hz at most: the quarter tone around 150 Hz is 8.7 Hz wide
    # (4096 at 48 kHz left it without a bin, and its mean no number).
    nperseg = 1 << int(np.ceil(np.log2(sr / 4.0)))
    f, p = sg.welch(take, fs=sr, nperseg=min(nperseg, len(take)))
    grid = np.geomspace(lo, hi, 200)
    out = []
    for g in grid:
        band = (f >= g * 2 ** (-1 / 24)) & (f <= g * 2 ** (1 / 24))
        out.append(10 * np.log10(np.mean(p[band]) + 1e-30))
    out = np.array(out)
    true = true_db(vowel, grid, sr)
    # Both held over a floor 60 dB under the vowel's strongest formant: a
    # level so far under it is not heard beside it, and the design of Clear
    # (its noise correction of -60 dB, model of WP-451, clear_model_run.log)
    # was chosen on that floor. Without it /u/'s valley above 1.5 kHz, 60 to
    # 110 dB down, weighed most (Clear 6.1 dB, the model alike). Output over
    # the floor where the voice lies under it still counts in full.
    out = out - np.mean(out - true)
    floor = true.max() - FLOOR_DB
    d = np.maximum(out, floor) - np.maximum(true, floor)
    d -= d.mean()
    return float(np.sqrt(np.mean(d ** 2)))


def log_envelope(take: np.ndarray, sr: int, lo: float = 300.0, hi: float = 3500.0, step_ct: float = 5.0):
    """The output's level in dB on a grid of `step_ct` cents, each point the
    mean over a sixth of an octave."""
    nperseg = 1 << int(np.ceil(np.log2(sr / 4.0)))
    f, p = sg.welch(take, fs=sr, nperseg=min(nperseg, len(take)))
    grid = lo * 2.0 ** (np.arange(0.0, 1200.0 * math.log2(hi / lo), step_ct) / 1200.0)
    return np.array([10 * np.log10(np.mean(p[(f >= g * 2 ** (-1 / 12)) & (f <= g * 2 ** (1 / 12))]) + 1e-30) for g in grid])


def envelope_shift_cents(shifted: np.ndarray, base: np.ndarray, sr: int, step_ct: float = 5.0, reach_ct: float = 1200.0) -> float:
    """How far the shifted output's envelope lies from the unshifted one: the
    lag of the best fit of the two over 300 Hz to 3.5 kHz. The first peak
    alone stood for it, and /a/ at 110 Hz has its second harmonic 1.1 dB
    under its first formant: the peak jumped between 228 and 730 Hz."""
    a = log_envelope(shifted, sr, step_ct=step_ct)
    b = log_envelope(base, sr, step_ct=step_ct)
    reach = int(reach_ct / step_ct)
    best, best_lag = -np.inf, 0
    for lag in range(-reach, reach + 1):
        x = a[max(0, lag):len(a) + min(0, lag)]
        y = b[max(0, -lag):len(b) + min(0, -lag)]
        if len(x) < len(a) // 3:
            continue
        x = x - x.mean()
        y = y - y.mean()
        c = float(np.dot(x, y) / (np.linalg.norm(x) * np.linalg.norm(y) + 1e-30))
        if c > best:
            best, best_lag = c, lag
    return best_lag * step_ct


def first_peak_hz(take: np.ndarray, sr: int, lo: float = 200.0, hi: float = 1500.0) -> float:
    f, p = sg.welch(take, fs=sr, nperseg=8192)
    band = (f >= lo) & (f <= hi)
    sm = np.convolve(p[band], np.ones(9) / 9, mode="same")
    return float(f[band][int(np.argmax(sm))])


def modulator_file(name: str, x: np.ndarray, sr: int) -> str:
    from ..core.capture import WAV_DIR
    path = Path(WAV_DIR) / f"{name}.wav"
    path.parent.mkdir(parents=True, exist_ok=True)
    wavfile.write(path, sr, x.astype(np.float32))
    return str(path.resolve())


def _ask(cmd: dict, answer_has: str, timeout_s: float = 3.0) -> dict:
    """A command on a connection of its own, and the engine's reply to it."""
    import time

    from ..core import ws
    sock = ws.ws_connect()
    try:
        ws.ws_send_text(sock, json.dumps(cmd))
        end = time.monotonic() + timeout_s
        while time.monotonic() < end:
            msg = ws.ws_recv(sock)
            text = msg.decode() if isinstance(msg, (bytes, bytearray)) else str(msg or "")
            if answer_has in text:
                return json.loads(text)
    finally:
        sock.close()
    raise RuntimeError(f"no reply to {cmd['cmd']} within {timeout_s} s")


_RATE: int | None = None


def engine_rate() -> int:
    """The engine's sample rate: the modulator file is refused at another
    (it was written at 44.1 kHz for an engine at 48, and every take was
    silent)."""
    global _RATE
    if _RATE is None:
        _RATE = int(_ask({"cmd": "engine_info"}, '"sample_rate"')["sample_rate"])
    return _RATE


def feed(rig: Rig, path: str | None) -> None:
    reply = _ask({"cmd": "audio_in_file", "path": path if path else "off"}, "audio_in_file")
    if not reply.get("ok"):
        raise RuntimeError(f"the engine refused the modulator: {reply.get('error')}")
    rig.settle(0.2)


def prepare(rig: Rig) -> None:
    rig.set(OSC_WAVE, WAVE_NOISE)
    rig.set(OSC_LEVEL, 1.0)
    rig.set(FILTER_BYPASS, 1.0)
    rig.set(AMP_ATTACK, 0.005)
    rig.set(AMP_SUSTAIN, 1.0)
    rig.set(AMP_RELEASE, 0.05)
    for pid in rig.fixture.get("fx_bypass_params", []):
        rig.set(pid, 0.0)
    rig.set(VOC_MIX, 1.0)
    rig.set(VOC_BANDS, 20)
    rig.set(VOC_FORMANT, 0.0)
    rig.set(VOC_RESPONSE, 10.0)
    rig.set(VOC_SIBILANCE, 0.0)
    rig.set(VOC_FLATTEN, 1.0)


def take(rig: Rig, name: str, mod: np.ndarray, sr: int) -> None:
    feed(rig, modulator_file(f"{name}_mod", mod, sr))
    rig.record(name, SECONDS, during=lambda started: (rig.note_on(NOTE, 110)), from_onset=False)
    rig.note_off(NOTE)
    feed(rig, None)


def steady(takes: Takes, name: str) -> tuple[np.ndarray, int]:
    mono, sr = takes.mono(name)
    return mono[int(SKIP_S * sr):], sr


# ── 1, 2: the shape of a vowel ────────────────────────────────────────

SHAPE_TAKES = [(v, f0) for v in "aiu" for f0 in (110.0, 220.0)]


def play_shape(mode: int, tag: str):
    def play(rig: Rig) -> None:
        rig.set(VOC_MODE, mode)
        rig.settle(0.1)
        for v, f0 in SHAPE_TAKES:
            take(rig, f"voc_{tag}_{v}_{int(f0)}", voice(v, f0, engine_rate()), engine_rate())
    return play


def judge_shape(tag: str, nine: float, ten: float, where: str):
    def judge(takes: Takes) -> list[Reading]:
        readings = []
        for v, f0 in SHAPE_TAKES:
            sig, sr = steady(takes, f"voc_{tag}_{v}_{int(f0)}")
            readings.append(at_most(f"/{v}/ at {f0:g} Hz: the output's envelope against the voice's, 150 Hz to 4 kHz",
                                    shape_off_db(sig, sr, v), nine=nine, ten=ten, unit="dB", where=where))
        return readings
    return judge


# ── 3: the formants shifted (Clear: by the warp of the synthesis) ──────

SHIFTS = (-5.0, 5.0)


SHIFT_KINDS = ((CLEAR, "", WHERE_CLEAR), (CLASSIC, "classic_", WHERE_CLASSIC))


def play_shift(rig: Rig) -> None:
    for mode, tag, _ in SHIFT_KINDS:
        rig.set(VOC_MODE, mode)
        for s in SHIFTS:
            rig.set(VOC_FORMANT, s)
            rig.settle(0.1)
            take(rig, f"voc_shift_{tag}{int(s):+d}", voice("a", 110.0, engine_rate()), engine_rate())
        rig.set(VOC_FORMANT, 0.0)
        rig.settle(0.1)
        take(rig, f"voc_shift_{tag}0", voice("a", 110.0, engine_rate()), engine_rate())


def judge_shift(takes: Takes) -> list[Reading]:
    readings = []
    for _, tag, where in SHIFT_KINDS:
        base, sr = steady(takes, f"voc_shift_{tag}0")
        for s in SHIFTS:
            sig, sr = steady(takes, f"voc_shift_{tag}{int(s):+d}")
            readings.append(near(f"{tag or 'clear_'}shift {s:+g} semitones: the envelope against unshifted (300 Hz to 3.5 kHz)",
                                 envelope_shift_cents(sig, base, sr), 100 * s, nine=50.0, ten=20.0, unit="ct", where=where))
    return readings


# ── 4: silence in, silence out ─────────────────────────────────────────

def play_silence(rig: Rig) -> None:
    for mode, tag in ((CLASSIC, "classic"), (CLEAR, "clear")):
        rig.set(VOC_MODE, mode)
        rig.settle(0.1)
        take(rig, f"voc_silence_{tag}", np.zeros(int(LOOP_S * engine_rate())), engine_rate())


def judge_silence(takes: Takes) -> list[Reading]:
    readings = []
    for tag, where in (("classic", WHERE_CLASSIC), ("clear", WHERE_CLEAR)):
        sig, _ = steady(takes, f"voc_silence_{tag}")
        level = 20 * math.log10(float(np.sqrt(np.mean(sig ** 2))) + 1e-12)
        readings.append(at_most(f"{tag}: a silent modulator under a sounding carrier", level,
                                nine=-80.0, ten=-90.0, unit="dBFS", where=where))
    return readings


# ── 5: the level: the carrier's, the modulator at its nominal level ───

# The modulator's nominal level, -18 dBFS RMS (EBU R68 alignment; the
# vocoders' MOD_REF). The output is the carrier times the modulator against
# it: at it, the vocoded sound stands at the dry carrier's level, so the mix
# knob blends two sounds of one loudness and a note's own envelope stays.
# (Asked against the voice before: Classic gave the carrier times the
# modulator, Clear the modulator's within 12 dB; the two kinds 8 dB apart.)
MOD_REF_DBFS = -18.0


def play_level(rig: Rig) -> None:
    level = 10 ** (MOD_REF_DBFS / 20)
    rig.set(VOC_MIX, 0.0)
    rig.settle(0.1)
    take(rig, "voc_level_dry", voice("a", 110.0, engine_rate(), level=level), engine_rate())
    rig.set(VOC_MIX, 1.0)
    for mode, tag in ((CLASSIC, "classic"), (CLEAR, "clear")):
        rig.set(VOC_MODE, mode)
        rig.settle(0.1)
        take(rig, f"voc_level_{tag}", voice("a", 110.0, engine_rate(), level=level), engine_rate())


def judge_level(takes: Takes) -> list[Reading]:
    dry, _ = steady(takes, "voc_level_dry")
    carrier = 20 * math.log10(float(np.sqrt(np.mean(dry ** 2))) + 1e-30)
    readings = []
    for tag, where in (("classic", WHERE_CLASSIC), ("clear", WHERE_CLEAR)):
        sig, sr = steady(takes, f"voc_level_{tag}")
        out = 20 * math.log10(float(np.sqrt(np.mean(sig ** 2))) + 1e-30)
        readings.append(near(f"{tag}: the output's level against the dry carrier's, the modulator at {MOD_REF_DBFS:g} dBFS",
                             out - carrier, 0.0, nine=3.0, ten=1.5, unit="dB", where=where))
    return readings



# ── 6: a low note's onset after silence, and its level from period to period ──

# A saw at C2 (a period longer than Clear's hop of 128) under a steady
# modulator: a note, silence, the note again. Clear's first impulse after
# silence came out 24 dB loud (WP-451); the unit test holds -0.24 dB. Here the
# whole engine: its envelope, its blocks, the chain.
WAVE_SAW = 1
ONSET_NOTE = 36
ONSET_TIMES = (0.2, 1.2, 1.6)  # on, off, on again
ONSET_SECONDS = 3.0


NOISE_HOP = 128


def noise_modulator(sr: int, seconds: float) -> np.ndarray:
    """Noise at the modulator's nominal level (-18 dBFS RMS) in every hop of
    NOISE_HOP samples, the vocoder's analysis hop.

    The onset is judged period by period against the held note. White noise
    holds its own swing: its power over a period of C2 scatters with a
    standard deviation of 0.23 dB, from -0.81 to +0.69 dB over 392 periods
    (seed 451, 44.1 and 48 kHz), and the vocoder follows its modulator.
    Brought to one level per hop it scatters 0.05 dB (at most 0.22), and
    what is left over the held note is the vocoder's own.
    """
    rng = np.random.default_rng(451)
    x = rng.standard_normal(int(seconds * sr))
    level = 10 ** (MOD_REF_DBFS / 20)
    for start in range(0, len(x), NOISE_HOP):
        hop = x[start:start + NOISE_HOP]
        hop *= level / np.sqrt(np.mean(hop * hop))
    return x.astype(np.float32)


def play_onset(rig: Rig) -> None:
    rig.set(OSC_WAVE, WAVE_SAW)
    rig.set(AMP_RELEASE, 0.005)
    sr = engine_rate()
    for mode, tag in ((CLASSIC, "classic"), (CLEAR, "clear")):
        rig.set(VOC_MODE, mode)
        rig.settle(0.1)
        feed(rig, modulator_file(f"voc_onset_{tag}_mod", noise_modulator(sr, ONSET_SECONDS + 2.0), sr))

        def during(started: float) -> None:
            first, off, again = ONSET_TIMES
            rig.at(started, first)
            rig.play_keys([(0.0, ONSET_NOTE, 110), (off - first, ONSET_NOTE, None), (again - first, ONSET_NOTE, 110)])

        rig.record(f"voc_onset_{tag}", ONSET_SECONDS, during=during, from_onset=True)
        rig.note_off(ONSET_NOTE)
        feed(rig, None)
    rig.set(OSC_WAVE, WAVE_NOISE)
    rig.set(AMP_RELEASE, 0.05)


def first_onset(x: np.ndarray) -> int:
    """Where the first note starts: the first sound of the take."""
    return int(np.nonzero(np.abs(x) > 1e-3 * (float(np.max(np.abs(x))) + 1e-30))[0][0])


def second_onset(x: np.ndarray, sr: int) -> int:
    """Where the second note starts: the first sound after the silence between the notes."""
    quiet_from = first_onset(x) + int((ONSET_TIMES[1] - ONSET_TIMES[0] + 0.1) * sr)
    peak = float(np.max(np.abs(x))) + 1e-30
    loud = np.nonzero(np.abs(x[quiet_from:]) > 1e-3 * peak)[0]
    if len(loud) == 0:
        raise RuntimeError("no second note in the take")
    return quiet_from + int(loud[0])


def judge_onset(takes: Takes) -> list[Reading]:
    readings = []
    for tag, where in (("classic", WHERE_CLASSIC), ("clear", WHERE_CLEAR)):
        x, sr = takes.mono(f"voc_onset_{tag}")
        x = x.astype(np.float64)
        start = second_onset(x, sr)
        period = int(round(sr / (440.0 * 2 ** ((ONSET_NOTE - 69) / 12))))
        def rms(a: np.ndarray) -> float:
            return float(np.sqrt(np.mean(a ** 2))) + 1e-30
        settled = start + int(0.15 * sr)
        tail = x[settled:len(x) - period]
        steady_level = rms(tail)
        per = [rms(tail[i:i + period]) for i in range(0, len(tail) - period, period)]
        first = max(rms(x[i:i + period]) for i in range(start, start + int(0.05 * sr) - period + 1, period))
        readings.append(at_most(f"{tag}: the loudest period of the first 50 ms after silence against the note's steady level",
                                20 * math.log10(first / steady_level), nine=1.0, ten=0.5, unit="dB", where=where))
        readings.append(at_most(f"{tag}: the level from period to period of the held note (C2), max over min",
                                20 * math.log10(max(per) / min(per)), nine=1.5, ten=1.0, unit="dB", where=where))
        # The take's first note: the vocoder woke (Classic) or its kind
        # changed in silence (Clear), so it starts from rest, with nothing
        # held from a note before. No jump up, and from its second period
        # (the first holds the attack) to 150 ms no hole.
        start0 = first_onset(x)
        loud0 = max(rms(x[i:i + period]) for i in range(start0, start0 + int(0.05 * sr) - period + 1, period))
        hole0 = min(rms(x[i:i + period]) for i in range(start0 + period, start0 + int(0.15 * sr) - period + 1, period))
        readings.append(at_most(f"{tag}: the first note from rest, the loudest period of its first 50 ms against the steady level",
                                20 * math.log10(loud0 / steady_level), nine=1.0, ten=0.5, unit="dB", where=where))
        readings.append(at_least(f"{tag}: the first note from rest, the quietest period from its second to 150 ms against the steady level",
                                 20 * math.log10(hole0 / steady_level), nine=-1.0, ten=-0.5, unit="dB", where=where))
    return readings


# ── 7: a change of kind and of the number of bands under sound ─────────

# The level over stretches of 1024 samples and the largest step from
# sample to sample, over the change against what each setting has of its
# own (the unit test: the change within 0.6 dB). The change is sent at
# SWITCH_AT_S; its window allows for the way over WS and the fade (warming
# up to 150 ms, then 30 ms).
SWITCH_AT_S = 1.2
SWITCH_SECONDS = 2.6
BEFORE = (0.5, 1.1)
CHANGE = (1.15, 1.75)
AFTER = (1.9, 2.5)


def play_switch(rig: Rig) -> None:
    sr = engine_rate()
    for name, first, second in (("voc_switch_kind", (VOC_MODE, CLASSIC), (VOC_MODE, CLEAR)),
                                ("voc_switch_bands", (VOC_BANDS, 20), (VOC_BANDS, 40))):
        rig.set(VOC_MODE, CLASSIC)
        rig.set(*first)
        rig.settle(0.1)
        feed(rig, modulator_file(f"{name}_mod", voice("a", 110.0, sr, seconds=SWITCH_SECONDS + 2.0), sr))

        def during(started: float, second=second) -> None:
            rig.note_on(NOTE, 110)
            rig.at(started, SWITCH_AT_S)
            rig.set(*second)

        rig.record(name, SWITCH_SECONDS, during=during, from_onset=False)
        rig.note_off(NOTE)
        feed(rig, None)
    rig.set(VOC_MODE, CLASSIC)
    rig.set(VOC_BANDS, 20)


def stretch_levels(x: np.ndarray) -> np.ndarray:
    n = (len(x) // 1024) * 1024
    if n == 0:
        return np.array([1e-30])
    return np.sqrt(np.mean(x[:n].reshape(-1, 1024) ** 2, axis=1)) + 1e-30


def judge_switch(takes: Takes) -> list[Reading]:
    readings = []
    for name, what in (("voc_switch_kind", "Classic to Clear"), ("voc_switch_bands", "Classic 20 to 40 bands")):
        x, sr = takes.mono(name)
        x = x.astype(np.float64)
        part = lambda span: x[int(span[0] * sr):int(span[1] * sr)]
        before, change, after = (stretch_levels(part(s)) for s in (BEFORE, CHANGE, AFTER))
        dip = 20 * math.log10(change.min() / min(before.min(), after.min()))
        bump = 20 * math.log10(change.max() / max(before.max(), after.max()))
        step = lambda a: float(np.max(np.abs(np.diff(a)))) + 1e-30
        click = 20 * math.log10(step(part(CHANGE)) / max(step(part(BEFORE)), step(part(AFTER))))
        readings.append(at_least(f"{what}: the quietest 1024 samples of the change against the quietest of either setting",
                                 dip, nine=-1.0, ten=-0.5, unit="dB", where="src/engine/fx_vocoder.zig"))
        readings.append(at_most(f"{what}: the loudest 1024 samples of the change against the loudest of either setting",
                                bump, nine=1.0, ten=0.5, unit="dB", where="src/engine/fx_vocoder.zig"))
        readings.append(at_most(f"{what}: the largest step from sample to sample of the change against either setting's",
                                click, nine=3.0, ten=1.5, unit="dB", where="src/engine/fx_vocoder.zig"))
    return readings


# ── 8: sibilance: a sibilant turns to hiss, a vowel stays ──────────────

# A saw at C3 as carrier, an /s/ (noise above 4 kHz) as modulator. Both kinds
# whiten or flatten the carrier, so its band 4 to 10 kHz has the /s/'s level
# with or without sibilance: what sibilance changes is what the band is made
# of, the saw's partials or noise (Clear puts noise in place of the whitened
# carrier; Classic adds high-passed noise). The measure: the power at the
# partials over the power between them in that band, 0 dB for noise. (Asked
# as more power in the band, both kinds read -1 dB: the measure did not fit
# what they do.) A vowel must not trigger it.
SIB_NOTE = 48
SIB_BAND = (4000.0, 10000.0)


def s_modulator(sr: int, seconds: float) -> np.ndarray:
    rng = np.random.default_rng(4510)
    x = rng.standard_normal(int(seconds * sr))
    sos = sg.butter(4, [SIB_BAND[0], min(SIB_BAND[1], 0.45 * sr)], btype="bandpass", fs=sr, output="sos")
    x = sg.sosfilt(sos, x)
    x *= 10 ** (MOD_REF_DBFS / 20) / (np.sqrt(np.mean(x ** 2)) + 1e-30)
    return x.astype(np.float32)


def play_sibilance(rig: Rig) -> None:
    rig.set(OSC_WAVE, WAVE_SAW)
    sr = engine_rate()
    mods = {"s": s_modulator(sr, LOOP_S), "a": voice("a", 110.0, sr, level=10 ** (MOD_REF_DBFS / 20))}
    for mode, tag in ((CLASSIC, "classic"), (CLEAR, "clear")):
        rig.set(VOC_MODE, mode)
        for what, mod in mods.items():
            for sib in (0, 1):
                rig.set(VOC_SIBILANCE, float(sib))
                rig.settle(0.1)
                take(rig, f"voc_sib_{tag}_{what}_{sib}", mod, sr)
    rig.set(VOC_SIBILANCE, 0.0)
    rig.set(OSC_WAVE, WAVE_NOISE)


def band_db(x: np.ndarray, sr: int, lo: float, hi: float) -> float:
    spec = np.abs(np.fft.rfft(x * np.hanning(len(x)))) ** 2
    freqs = np.fft.rfftfreq(len(x), 1.0 / sr)
    sel = (freqs >= lo) & (freqs <= min(hi, 0.45 * sr))
    return 10 * math.log10(float(np.sum(spec[sel])) + 1e-30)


def partials_over_noise_db(x: np.ndarray, sr: int, f0: float, lo: float, hi: float) -> float:
    """The power within 8 % of a partial's spacing of the partials of `f0`, over the power more than 30 % from them, between `lo` and `hi`."""
    spec = np.abs(np.fft.rfft(x * np.hanning(len(x)))) ** 2
    freqs = np.fft.rfftfreq(len(x), 1.0 / sr)
    sel = (freqs >= lo) & (freqs <= min(hi, 0.45 * sr))
    k = freqs[sel] / f0
    off = np.abs(k - np.round(k))
    near, far = spec[sel][off < 0.08], spec[sel][off > 0.3]
    if len(near) == 0 or len(far) == 0:
        return 0.0
    return 10 * math.log10((float(np.mean(near)) + 1e-30) / (float(np.mean(far)) + 1e-30))


def judge_sibilance(takes: Takes) -> list[Reading]:
    readings = []
    f0 = 440.0 * 2 ** ((SIB_NOTE - 69) / 12)
    level = lambda a: 20 * math.log10(float(np.sqrt(np.mean(a.astype(np.float64) ** 2))) + 1e-30)
    for tag, where in (("classic", WHERE_CLASSIC), ("clear", WHERE_CLEAR)):
        on, sr = steady(takes, f"voc_sib_{tag}_s_1")
        off, _ = steady(takes, f"voc_sib_{tag}_s_0")
        # Without sibilance the band carries the saw's partials: the measure can tell.
        readings.append(at_least(f"{tag}: an /s/ without sibilance, the saw's partials over the noise between them, {SIB_BAND[0]:g} to {SIB_BAND[1]:g} Hz",
                                 partials_over_noise_db(off, sr, f0, *SIB_BAND), nine=10.0, ten=15.0, unit="dB", where=where))
        readings.append(at_most(f"{tag}: an /s/ with sibilance, the partials over the noise between them (noise: 0 dB), {SIB_BAND[0]:g} to {SIB_BAND[1]:g} Hz",
                                partials_over_noise_db(on, sr, f0, *SIB_BAND), nine=6.0, ten=3.0, unit="dB", where=where))
        on, _ = steady(takes, f"voc_sib_{tag}_a_1")
        off, _ = steady(takes, f"voc_sib_{tag}_a_0")
        readings.append(at_most(f"{tag}: a vowel with sibilance against without (no hiss on a voiced sound)",
                                abs(level(on) - level(off)), nine=1.0, ten=0.5, unit="dB", where=where))
    return readings


# Switched off and on under a held tone, as the suites fx_mix and
# chorus_flanger_phaser ask it of the other effects: a sine, with a sine at the
# same pitch as the modulator, so that the vocoded sound is a sine too and
# whatever lies far from it is a click.
ONOFF_NOTE = 83
ONOFF_HZ = 440.0 * 2.0 ** ((ONOFF_NOTE - 69) / 12.0)
ONOFF_SECONDS = 5.0
ONOFF_FROM_S = 1.0
ONOFF_TURNS = (1.5, 2.3, 3.1, 3.9)  # off, on, off, on
ONOFF_GUARD_HZ = 500.0
# So far under the reference that off and on have levels of their own in either
# kind: a take in which nothing was switched is not taken for a quiet one.
ONOFF_MOD_DBFS = -30.0
ONOFF_STEP_DB = 2.0
ONOFF_RESPONSE_MS = 100.0


def far_from_tone_db(x: np.ndarray, sr: int, hz: float) -> float:
    """Energy further than ONOFF_GUARD_HZ from a tone against the whole from 20 Hz up, in dB, under a Nuttall window."""
    turn = 2.0 * np.pi * np.arange(len(x)) / len(x)
    window = 0.355768 - 0.487396 * np.cos(turn) + 0.144232 * np.cos(2 * turn) - 0.012604 * np.cos(3 * turn)
    power = np.abs(np.fft.rfft(np.asarray(x, dtype=np.float64) * window)) ** 2
    freqs = np.fft.rfftfreq(len(x), 1.0 / sr)
    heard = freqs > 20.0
    far = power[heard & (np.abs(freqs - hz) > ONOFF_GUARD_HZ)].sum()
    return float(10.0 * np.log10(far / (power[heard].sum() + 1e-30) + 1e-30))


def play_onoff(rig: Rig) -> None:
    sr = engine_rate()
    rig.set(OSC_WAVE, WAVE_SINE)
    # At 10 ms the bands of Classic follow the sine's own swing: the held tone
    # alone has -58 dB beside it, over what the judge takes for a tone at rest,
    # and a click of -61 dB went under it. At 100 ms it has -78 dB. (The same
    # switching at 10 ms is in the engine's own test.)
    rig.set(VOC_RESPONSE, ONOFF_RESPONSE_MS)
    # The engine plays the file again from its start: long enough that this
    # falls behind the take at a window too, and of the number of periods that
    # comes closest to a whole number of samples.
    least = math.ceil((ONOFF_SECONDS + 5.0) * ONOFF_HZ)
    periods = min(range(least, least + 500), key=lambda k: abs(k * sr / ONOFF_HZ - round(k * sr / ONOFF_HZ)))
    n = np.arange(int(round(periods * sr / ONOFF_HZ)))
    mod = 10 ** (ONOFF_MOD_DBFS / 20) * math.sqrt(2.0) * np.sin(2.0 * np.pi * ONOFF_HZ * n / sr)
    for mode, tag in ((CLASSIC, "classic"), (CLEAR, "clear")):
        for switched in (False, True):
            rig.set(VOC_MODE, mode)
            rig.set(VOC_MIX, 1.0)
            rig.settle(0.1)
            name = f"voc_onoff_{tag}_{'switched' if switched else 'held'}"
            feed(rig, modulator_file(f"{name}_mod", mod, sr))

            def during(started: float, switched=switched) -> None:
                rig.note_on(ONOFF_NOTE, 110)
                if switched:
                    for at, mix in zip(ONOFF_TURNS, (0.0, 1.0, 0.0, 1.0)):
                        rig.at(started, at)
                        rig.set(VOC_MIX, mix)

            rig.record(name, ONOFF_SECONDS, during=during, from_onset=False)
            rig.note_off(ONOFF_NOTE)
            feed(rig, None)
    rig.set(VOC_MODE, CLASSIC)
    rig.set(VOC_RESPONSE, 10.0)
    rig.set(OSC_WAVE, WAVE_NOISE)


def judge_onoff(takes: Takes) -> list[Reading]:
    readings = []
    level = lambda a: 10 * math.log10(float(np.mean(a ** 2)) + 1e-30)
    for tag in ("classic", "clear"):
        *held, sr = takes.stereo(f"voc_onoff_{tag}_held")
        *switched, _ = takes.stereo(f"voc_onoff_{tag}_switched")
        for side, at_rest, moving in zip(("left", "right"), held, switched):
            part = lambda a, span: a[int(span[0] * sr):int(span[1] * sr)]
            whole = (ONOFF_FROM_S, ONOFF_SECONDS)
            steps = [abs(level(part(moving, (off + 0.2, on - 0.05))) - level(part(moving, (on + 0.4, on + 0.75))))
                     for off, on in (ONOFF_TURNS[:2], ONOFF_TURNS[2:])]
            readings.append(at_least(f"{tag}, {side}: the level while off against the level while on (it was switched)",
                                     min(steps), nine=ONOFF_STEP_DB, ten=ONOFF_STEP_DB + 1.0, unit="dB", where="src/engine/fx_vocoder.zig"))
            beside, rest = (far_from_tone_db(part(a, whole), sr, ONOFF_HZ) for a in (moving, at_rest))
            why = reference_take.blind([(part(at_rest, whole), sr)], (part(moving, whole), sr), ONOFF_HZ, rest)
            # The limit of the other effects' suites for the full score (reference_take.moved_score).
            over = beside - max(rest + 3.0, -70.0) if why is None else 99.0
            what = f"{tag}, {side}: switched off and on under a held tone, what lies far from it over the limit ({beside:.1f} dB, held {rest:.1f} dB)"
            readings.append(at_most(what if why is None else f"{what}; no tone to judge by: {why}",
                                    over, nine=0.0, ten=-3.0, unit="dB", where="src/engine/fx_vocoder.zig"))
    return readings


CHECKS = (
    Check("1-ShapeClassic", "quality", play_shape(CLASSIC, "classic"), judge_shape("classic", 6.0, 4.5, WHERE_CLASSIC),
          tuple(f"voc_classic_{v}_{int(f)}" for v, f in SHAPE_TAKES)),
    Check("2-ShapeClear", "quality", play_shape(CLEAR, "clear"), judge_shape("clear", 4.0, 3.0, WHERE_CLEAR),
          tuple(f"voc_clear_{v}_{int(f)}" for v, f in SHAPE_TAKES)),
    Check("3-FormantShift", "quality", play_shift, judge_shift,
          tuple(f"voc_shift_{tag}{s}" for _, tag, _ in SHIFT_KINDS for s in ("-5", "+5", "0"))),
    Check("4-Silence", "hard", play_silence, judge_silence, ("voc_silence_classic", "voc_silence_clear")),
    Check("5-Level", "quality", play_level, judge_level, ("voc_level_dry", "voc_level_classic", "voc_level_clear")),
    Check("6-Onset", "quality", play_onset, judge_onset, ("voc_onset_classic", "voc_onset_clear")),
    Check("7-Switch", "quality", play_switch, judge_switch, ("voc_switch_kind", "voc_switch_bands")),
    Check("8-Sibilance", "quality", play_sibilance, judge_sibilance,
          tuple(f"voc_sib_{tag}_{what}_{sib}" for tag in ("classic", "clear") for what in ("s", "a") for sib in (0, 1))),
    Check("9-OnOff", "quality", play_onoff, judge_onoff,
          tuple(f"voc_onoff_{tag}_{how}" for tag in ("classic", "clear") for how in ("held", "switched"))),
)


def get_result_recording_map() -> dict[str, list[str]]:
    return recording_map(CHECKS)


def run_vocoder_suite(adapter: TransportAdapter, calibration: dict, test_filter: set[str] | None = None) -> list[dict]:
    return run_checks(adapter, calibration, CHECKS, test_filter=test_filter, prepare=prepare)
