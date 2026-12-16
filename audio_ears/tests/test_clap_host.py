"""The structures of the host without a window (audio_ears/core/clap_host.py)
laid out as the CLAP headers lay them out on x86-64 (System V): a field one
place off sends the plugin a wrong value without any error (a parameter
event whose value lands in the padding sets the parameter to 0).

The offsets are written out from include/clap/events.h, audio-buffer.h and
process.h (CLAP 1.2), not computed from the ctypes classes they check."""
from __future__ import annotations

import ctypes as C
import unittest

from audio_ears.core import clap_host as H


def layout(cls) -> dict[str, int]:
    return {name: getattr(cls, name).offset for name, *_ in cls._fields_}


@unittest.skipUnless(C.sizeof(C.c_void_p) == 8, "the offsets are those of a 64-bit target")
class TestClapLayout(unittest.TestCase):
    def test_event_header(self):
        # uint32 size, uint32 time, uint16 space_id, uint16 type, uint32 flags
        self.assertEqual(C.sizeof(H.EventHeader), 16)
        self.assertEqual(layout(H.EventHeader), {"size": 0, "time": 4, "space_id": 8, "type": 10, "flags": 12})

    def test_note_event(self):
        # header, int32 note_id, int16 port_index, int16 channel, int16 key, double velocity
        self.assertEqual(C.sizeof(H.NoteEvent), 40)
        self.assertEqual(layout(H.NoteEvent), {"header": 0, "note_id": 16, "port_index": 20, "channel": 22,
                                               "key": 24, "velocity": 32})

    def test_param_value_event(self):
        # header, clap_id param_id, void *cookie, int32 note_id, int16 port_index,
        # int16 channel, int16 key, double value
        self.assertEqual(C.sizeof(H.ParamValueEvent), 56)
        self.assertEqual(layout(H.ParamValueEvent), {"header": 0, "param_id": 16, "cookie": 24, "note_id": 32,
                                                     "port_index": 36, "channel": 38, "key": 40, "value": 48})

    def test_audio_buffer(self):
        # float **data32, double **data64, uint32 channel_count, uint32 latency, uint64 constant_mask
        self.assertEqual(C.sizeof(H.AudioBuffer), 32)
        self.assertEqual(layout(H.AudioBuffer), {"data32": 0, "data64": 8, "channel_count": 16, "latency": 20,
                                                 "constant_mask": 24})

    def test_process(self):
        # int64 steady_time, uint32 frames_count, transport*, audio_inputs*, audio_outputs*,
        # uint32 audio_inputs_count, uint32 audio_outputs_count, in_events*, out_events*
        self.assertEqual(C.sizeof(H.Process), 64)
        self.assertEqual(layout(H.Process), {"steady_time": 0, "frames_count": 8, "transport": 16,
                                             "audio_inputs": 24, "audio_outputs": 32, "audio_inputs_count": 40,
                                             "audio_outputs_count": 44, "in_events": 48, "out_events": 56})

    def test_the_event_types_of_the_core_space(self):
        # CLAP_EVENT_NOTE_ON 0, NOTE_OFF 1, PARAM_VALUE 5 (events.h), space 0 (CLAP_CORE_EVENT_SPACE_ID)
        self.assertEqual((H.NOTE_ON, H.NOTE_OFF, H.PARAM_VALUE, H.CORE_EVENT_SPACE), (0, 1, 5, 0))

    def test_a_param_event_carries_its_value_where_the_plugin_reads_it(self):
        header = H.EventHeader(C.sizeof(H.ParamValueEvent), 0, H.CORE_EVENT_SPACE, H.PARAM_VALUE, 0)
        ev = H.ParamValueEvent(header, 271, None, -1, -1, -1, -1, 1.0)
        raw = bytes(ev)
        self.assertEqual(int.from_bytes(raw[0:4], "little"), 56)
        self.assertEqual(int.from_bytes(raw[10:12], "little"), 5)
        self.assertEqual(int.from_bytes(raw[16:20], "little"), 271)
        self.assertEqual(C.c_double.from_buffer_copy(raw[48:56]).value, 1.0)


if __name__ == "__main__":
    unittest.main()
