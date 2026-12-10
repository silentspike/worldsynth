"""MIDI to the engine as a device sends it: on any channel, with pressure, RPN and the velocity prefix.

The JSON commands of the engine carry no channel (`note_on`, `pitch_bend`,
`control_change` all go out on channel 1), and there is none for pressure.
The engine takes a binary WebSocket frame of one to three bytes whose first
is a status byte as MIDI from a device (src/io/ws_server.zig,
processCommandFrom), stamped on arrival like every other message (#537).
That is how MPE, polyphonic aftertouch and controller 88 reach it here.

The frames go over a connection of their own: the start files of the
laptop and of the appliance each send text through their own `ws` module,
and neither has a binary frame. Everything of one check that is MIDI goes
over this connection, so its order holds; controls set over the other one
are settled (`Rig.settle`) before a note is played.

Channels are numbered 1 to 16, as on a keyboard.
"""
from __future__ import annotations

import os
import threading


def _channel(channel: int) -> int:
    if not 1 <= channel <= 16:
        raise ValueError(f"a MIDI channel is 1 to 16, not {channel}")
    return channel - 1


def _seven(value: int, what: str) -> int:
    value = int(value)
    if not 0 <= value <= 127:
        raise ValueError(f"{what} is 0 to 127, not {value}")
    return value


def note_on(channel: int, key: int, velocity: int) -> bytes:
    return bytes([0x90 | _channel(channel), _seven(key, "a key"), _seven(velocity, "a velocity")])


def note_off(channel: int, key: int, velocity: int = 0) -> bytes:
    return bytes([0x80 | _channel(channel), _seven(key, "a key"), _seven(velocity, "a velocity")])


def control(channel: int, number: int, value: int) -> bytes:
    return bytes([0xB0 | _channel(channel), _seven(number, "a controller"), _seven(value, "a controller value")])


def channel_pressure(channel: int, value: int) -> bytes:
    return bytes([0xD0 | _channel(channel), _seven(value, "a pressure")])


def poly_pressure(channel: int, key: int, value: int) -> bytes:
    return bytes([0xA0 | _channel(channel), _seven(key, "a key"), _seven(value, "a pressure")])


def pitch_bend(channel: int, value: int) -> bytes:
    """A bend of 14 bits, 8192 in the middle."""
    value = int(value)
    if not 0 <= value <= 16383:
        raise ValueError(f"a pitch bend is 0 to 16383, not {value}")
    return bytes([0xE0 | _channel(channel), value & 0x7F, (value >> 7) & 0x7F])


def bend_value(semitones: float, range_semitones: float) -> int:
    """The 14-bit bend for `semitones` at a range of `range_semitones`
    (8191 steps up, 8192 down, as the engine reads them: src/engine/mpe.zig)."""
    share = semitones / range_semitones
    if not -1.0 <= share <= 1.0:
        raise ValueError(f"{semitones} semitones lie outside a range of {range_semitones}")
    steps = round(share * (8191 if share >= 0 else 8192))
    return 8192 + steps


def bend_semitones(value: int, range_semitones: float) -> float:
    """What a 14-bit bend is in semitones, read as the engine reads it."""
    from_middle = int(value) - 8192
    return from_middle / (8191.0 if from_middle >= 0 else 8192.0) * range_semitones


def rpn(channel: int, msb: int, lsb: int, value_msb: int, value_lsb: int | None = None) -> list[bytes]:
    """A registered parameter set, then deselected (101/100 to 127)."""
    messages = [control(channel, 101, msb), control(channel, 100, lsb), control(channel, 6, value_msb)]
    if value_lsb is not None:
        messages.append(control(channel, 38, value_lsb))
    messages += [control(channel, 101, 127), control(channel, 100, 127)]
    return messages


def mpe_configuration(manager_channel: int, members: int) -> list[bytes]:
    """The MPE Configuration Message (RPN 6) on a manager channel: 1 for the
    lower zone, 16 for the upper; `members` member channels (0: no zone)."""
    if manager_channel not in (1, 16):
        raise ValueError("an MPE zone is managed from channel 1 or 16")
    return rpn(manager_channel, 0, 6, _seven(members, "the number of member channels"))


def velocity_prefix(channel: int, low_bits: int) -> bytes:
    """Controller 88 (CA-031): the seven low bits of the next note's velocity on this channel."""
    return control(channel, 88, low_bits)


def frame(data: bytes) -> bytes:
    """A masked binary WebSocket frame (a client masks what it sends)."""
    if not 1 <= len(data) <= 3 or not data[0] & 0x80:
        raise ValueError("the engine reads one to three bytes beginning with a status byte as MIDI")
    mask = os.urandom(4)
    return bytes([0x82, 0x80 | len(data)]) + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(data))


class MidiWire:
    """A connection to the engine that carries MIDI only."""

    def __init__(self, send_bytes):
        self._send = send_bytes
        self._lock = threading.Lock()

    @classmethod
    def connect(cls) -> "MidiWire":
        from .ws import start_drain, ws_connect
        sock = ws_connect()
        # The engine sends metering to every client; it is read and dropped.
        start_drain(sock)
        return cls(sock.sendall)

    def send(self, *messages) -> None:
        """Each message (bytes, or a list of them) as a frame of its own, in order."""
        with self._lock:
            for message in messages:
                for one in (message if isinstance(message, list) else [message]):
                    self._send(frame(one))


_SHARED: MidiWire | None = None


def shared() -> MidiWire:
    """The one MIDI connection of a run, opened when it is first needed."""
    global _SHARED
    if _SHARED is None:
        _SHARED = MidiWire.connect()
    return _SHARED


def use(wire: MidiWire | None) -> None:
    """Put a wire in place of the shared connection (a test's stand-in; None: connect again when needed)."""
    global _SHARED
    _SHARED = wire
