"""Musical stimuli — notes, chords, riffs, arps, scales via synth commands."""
import time
from ..core.transport import fire_and_forget, note_on_ui, note_off_ui

MIDI_TO_HZ = lambda m: 440.0 * (2.0 ** ((m - 69) / 12.0))
NOTE_NAMES = ['C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B']


def play_note(client, note: int = 60, velocity: int = 100, duration_s: float = 1.0):
    """Play a single note for a duration."""
    note_on_ui(client, note, velocity)
    time.sleep(duration_s)
    note_off_ui(client, note)


def play_chord(client, notes: list[int], velocity: int = 100, duration_s: float = 1.0):
    """Play a chord (multiple simultaneous notes)."""
    for n in notes:
        note_on_ui(client, n, velocity, delay=0.005)
    time.sleep(duration_s)
    for n in notes:
        note_off_ui(client, n, delay=0.005)


def play_scale(client, root: int = 60, scale_type: str = "chromatic",
               velocity: int = 100, note_dur: float = 0.3):
    """Play a scale. Types: chromatic, major, minor."""
    intervals = {
        "chromatic": list(range(13)),
        "major": [0, 2, 4, 5, 7, 9, 11, 12],
        "minor": [0, 2, 3, 5, 7, 8, 10, 12],
    }
    for i in intervals.get(scale_type, intervals["chromatic"]):
        note_on_ui(client, root + i, velocity)
        time.sleep(note_dur)
        note_off_ui(client, root + i)
        time.sleep(0.05)


def play_arp(client, notes: list[int], velocity: int = 100, note_dur: float = 0.2, cycles: int = 2):
    """Play an arpeggio pattern."""
    for _ in range(cycles):
        for n in notes:
            note_on_ui(client, n, velocity)
            time.sleep(note_dur)
            note_off_ui(client, n)
            time.sleep(0.02)


# Common chord definitions
CHORDS = {
    "cmaj": [60, 64, 67],
    "cmin": [60, 63, 67],
    "cmaj7": [60, 64, 67, 71],
    "c7": [60, 64, 67, 70],
    "am": [57, 60, 64],
    "fmaj": [53, 57, 60],
    "gmaj": [55, 59, 62],
}
