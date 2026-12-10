"""The notes a metering frame says the engine plays (#539): a 128-bit mask after levels, spectrum, waveform and CPU."""
from audio_ears.core.ws import METERING_NOTES_AT, notes_playing


def frame_with(notes):
    data = bytearray(METERING_NOTES_AT + 16 + 64)
    for n in notes:
        data[METERING_NOTES_AT + n // 8] |= 1 << (n % 8)
    return bytes(data)


def test_the_mask_lies_after_levels_spectrum_waveform_and_cpu():
    assert METERING_NOTES_AT == 4116  # ws_server.zig: 4 levels, 512 fft, 512 waveform, cpu (f32 each)


def test_the_notes_come_back_in_order():
    assert notes_playing(frame_with([60, 0, 127, 64])) == [0, 60, 64, 127]
    assert notes_playing(frame_with([])) == []
    assert notes_playing(None) is None
