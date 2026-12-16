"""The level of the instrument, for everything in the suites that is written against it.

Since 2026-11-21 a voice leaves 12 dB of room (#444): one oscillator at full level and full velocity,
one voice, master volume 1, comes out a quarter of full scale. The suites were written when the same
voice was 9.1 dB louder. Whatever compares what a single voice makes with an absolute level moved with
it: a peak of the spectrum that counts from -30 dB counts from -39.1 dB now, and a noise floor that had
to stay below -60 dB has to stay below -69.1 dB. The first keeps a test from failing for the level
alone; the second keeps it from getting 9 dB easier without anybody having decided that.

Chords are another matter: the gain that turned every voice down by the number of voices sounding is
gone, so four voices together are 0.8 dB lower than they were and eight are 2.4 dB higher.
"""

# One saw, one voice, full velocity, master volume 1 (measured on the engine, capture of its output).
PLAIN_VOICE_PEAK_DB = -12.0
PLAIN_VOICE_RMS_DB = -17.0
# The same voice when the suites were written.
PLAIN_VOICE_RMS_DB_THEN = -7.9

# What a single voice is lower by than it was.
VOICE_LEVEL_SHIFT_DB = PLAIN_VOICE_RMS_DB - PLAIN_VOICE_RMS_DB_THEN


# The same as a factor on a linear amplitude (a DC offset, a step between two samples).
VOICE_LEVEL_GAIN = 10.0 ** (VOICE_LEVEL_SHIFT_DB / 20.0)


def at_voice_level(db_then: float) -> float:
    """A level that was written against a single voice of then, as it stands against a voice of now."""
    return db_then + VOICE_LEVEL_SHIFT_DB


def at_voice_gain(amplitude_then: float) -> float:
    """A linear amplitude that was written against a single voice of then, against a voice of now."""
    return amplitude_then * VOICE_LEVEL_GAIN

# What counts as silent on a copy that came back over the loop. With nothing playing the loop itself is
# 10 dB under this; a note of a voice is more than 70 dB over it.
LOOP_SILENT_DB = -90.0
