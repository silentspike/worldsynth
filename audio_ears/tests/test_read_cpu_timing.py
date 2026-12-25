"""read_cpu_timing reads the engine's metering frames however TCP cuts them (#358 AC-QM-2).

On 2026-12-02 the CPU probe of AC-QM-2 on the appliance wrote no line for nine
minutes at 30 % CPU and was stopped. Read here: a WebSocket header that
arrives one byte at a time was dropped (`recv(2)` gave one byte, `continue`),
from then on payload was read as headers.
"""
import select
import socket
import struct
import threading
import unittest
from unittest import mock

from audio_ears.core import ws as W

FRAME_BYTES = 6764  # the engine's metering frame (ws_server.zig METERING_FRAME_SIZE, 8 bytes of stereo figures at its end)


def metering_frame(cpu_load: float, latency_us: int, size: int = FRAME_BYTES) -> bytes:
    payload = bytearray(size)
    struct.pack_into("<f", payload, 4112, cpu_load)
    struct.pack_into("<I", payload, 4132, latency_us)
    return bytes([0x82, 126]) + struct.pack(">H", len(payload)) + bytes(payload)


def text_frame(text: str) -> bytes:
    body = text.encode()
    return bytes([0x81, len(body)]) + body


class Pieces:
    """A connection that hands out at most `piece` bytes at a time, all of `data` sent; `closed`: by the other end."""

    def __init__(self, data: bytes, piece: int, closed: bool = False):
        self.s, self.other = socket.socketpair()
        self.piece = piece
        self.other.settimeout(30.0)  # `data` fits the socket's buffer; a test must not hang if it does not
        self.other.sendall(data)
        self.s.settimeout(30.0)  # a reader that blocks in recv ends with an error instead of hanging
        if closed:
            self.other.close()

    def recv(self, size: int) -> bytes:
        return self.s.recv(min(size, self.piece))

    def fileno(self) -> int:
        return self.s.fileno()

    def close(self):
        self.s.close()
        self.other.close()


class Clock:
    """Stands in for `time` and `select` in core/ws.py: a wait moves the clock on and takes no time.

    How long the reader waits is then exact, on a machine under load as well: a limit in seconds of
    the wall clock failed here twice with a reader that was right (4.52 s and 12.2 s of at most 4.5).
    """

    def __init__(self):
        self.now = 0.0
        self.calls = 0

    def count(self):
        self.calls += 1
        if self.calls > 1_000_000:
            raise AssertionError("the reader goes round for ever")

    def monotonic(self) -> float:
        self.count()
        return self.now

    def select(self, r, w, x, wait=0.0):
        self.count()
        ready = select.select(r, w, x, 0)
        if not any(ready):
            self.now += wait
        return ready


def read_from(connection: Pieces, read) -> tuple[object, float]:
    """What `read` returns or raises, and how long it waited."""
    clock = Clock()
    try:
        with mock.patch.multiple(W, time=clock, select=clock):
            try:
                return read(connection), clock.now
            except W.CpuTimingError as e:
                return e, clock.now
    finally:
        connection.close()


class ReadCpuTiming(unittest.TestCase):
    def test_frames_in_one_piece(self):
        data = b"".join(metering_frame(0.25, 2666) for _ in range(5))
        result, waited = read_from(Pieces(data, len(data)), lambda s: W.read_cpu_timing(s, n_frames=5, timeout=2.0))
        self.assertEqual(0.0, waited)
        self.assertAlmostEqual(0.25, result["cpu_load_avg"], places=6)
        self.assertAlmostEqual(2666, result["latency_us_avg"])

    def test_the_frame_of_an_older_and_of_a_newer_engine_is_read(self):
        # A field is only ever added at the end: the CPU and the latency stay where they are, what is
        # behind the last field known is passed over, and the next frame begins where this one ends.
        for size in (W.METERING_FRAME_MIN, 6756, FRAME_BYTES, FRAME_BYTES + 8, FRAME_BYTES + 1024):
            with self.subTest(size=size):
                data = metering_frame(0.25, 2666, size) + metering_frame(0.75, 2666, size)
                result, waited = read_from(Pieces(data, 1000), lambda s: W.read_cpu_timing(s, n_frames=2, timeout=2.0))
                self.assertIsInstance(result, dict, repr(result))
                self.assertEqual(0.0, waited, "every byte had come")
                self.assertEqual((0.5, 0.75, 2666.0), (result["cpu_load_avg"], result["cpu_load_max"], result["latency_us_avg"]))

    def test_a_frame_too_short_for_the_latency_is_none(self):
        data = metering_frame(0.25, 2666, W.METERING_FRAME_MIN)[4:-1]  # the body, a byte short
        data = bytes([0x82, 126]) + struct.pack(">H", len(data)) + data
        result, _ = read_from(Pieces(data, len(data)), lambda s: W.read_cpu_timing(s, n_frames=1, timeout=1.0))
        self.assertIsInstance(result, W.CpuTimingError, repr(result))
        self.assertIn("1 other frame(s)", str(result))

    def test_frames_one_byte_at_a_time_and_text_between_them(self):
        data = b"".join(metering_frame(0.1 * (k + 1), 2666) + text_frame('{"cmd":"ack"}') for k in range(5))
        result, waited = read_from(Pieces(data, 1), lambda s: W.read_cpu_timing(s, n_frames=5, timeout=4.0))
        self.assertIsInstance(result, dict, repr(result))
        self.assertEqual(0.0, waited, "every byte had come")
        self.assertAlmostEqual(0.3, result["cpu_load_avg"], places=6, msg=str(result))
        self.assertAlmostEqual(0.5, result["cpu_load_max"], places=6, msg=str(result))

    def test_a_second_call_reads_on_where_the_first_stopped(self):
        # The probe calls it again and again on one socket. One recv takes more than the frames
        # asked for; what is left belongs to the next call, or that call starts inside a frame
        # (a 2 MB "header" read once at 32 voices is suspected to be this).
        data = b"".join(metering_frame(0.1 * (k + 1), 2666) + text_frame('{"cmd":"ack"}') for k in range(4))
        (first, second), _ = read_from(Pieces(data, len(data)), lambda s: [W.read_cpu_timing(s, n_frames=2, timeout=2.0)
                                                                           for _ in range(2)])
        self.assertAlmostEqual(0.15, first["cpu_load_avg"], places=6, msg=str(first))
        self.assertAlmostEqual(0.35, second["cpu_load_avg"], places=6, msg=str(second))

    def test_a_frame_cut_off_is_an_error_with_its_reason_within_the_timeout(self):
        # No complete answer in time is an error that says why, not a hang.
        data = metering_frame(0.5, 2666)[:3000]
        result, waited = read_from(Pieces(data, 7), lambda s: W.read_cpu_timing(s, n_frames=3, timeout=1.0))
        self.assertIsInstance(result, W.CpuTimingError, repr(result))
        self.assertAlmostEqual(1.0, waited, places=6, msg="a frame cut off holds the reader for its timeout, no longer")
        self.assertIn("no complete metering frame: 1.0 s passed after 3000 bytes", str(result))
        self.assertIn("3000 byte(s) of an unfinished one", str(result))

    def test_a_closed_connection_is_an_error_at_once(self):
        result, waited = read_from(Pieces(text_frame('{"cmd":"ack"}'), 64, closed=True),
                                   lambda s: W.read_cpu_timing(s, n_frames=3, timeout=5.0))
        self.assertIsInstance(result, W.CpuTimingError, repr(result))
        self.assertIn("the connection closed", str(result))
        self.assertIn("1 other frame(s)", str(result))
        self.assertEqual(0.0, waited, "of the 5 s it may wait")


class OneReader(unittest.TestCase):
    """Every reader of core/ws.py takes whole frames through one buffer, so each leaves the next at a frame's start."""

    def test_the_newest_metering_frame_comes_whole_out_of_single_bytes(self):
        data = metering_frame(0.1, 1) + text_frame('{"cmd":"ack"}') + metering_frame(0.2, 2)
        got, _ = read_from(Pieces(data, 1), lambda s: W.ws_recv_metering(s, wait=1.5, timeout=4.0))
        self.assertIsNotNone(got)
        self.assertEqual(FRAME_BYTES, len(got))
        self.assertAlmostEqual(0.2, struct.unpack_from("<f", got, 4112)[0], places=6)

    def test_a_text_comes_whole_out_of_single_bytes_behind_a_metering_frame(self):
        got, _ = read_from(Pieces(metering_frame(0.1, 1) + text_frame('{"cmd":"ack"}'), 1), lambda s: W.ws_recv(s, timeout=4.0))
        self.assertEqual(b'{"cmd":"ack"}', got)

    def test_sending_inside_a_frame_leaves_the_reader_at_a_frame_s_start(self):
        # Before a send what has come is thrown away. Half a frame had come: its other half was then
        # read as a header.
        first, second = metering_frame(0.1, 1), metering_frame(0.2, 2)
        a, b = socket.socketpair()
        try:
            b.sendall(first[:3000])
            W.ws_send_text(a, '{"cmd":"note_on"}')
            b.sendall(first[3000:] + second)
            result = W.read_cpu_timing(a, n_frames=2, timeout=2.0)
        finally:
            a.close()
            b.close()
        self.assertAlmostEqual(0.15, result["cpu_load_avg"], places=6, msg=str(result))

    def test_sending_on_a_connection_the_engine_closed_ends(self):
        a, b = socket.socketpair()
        b.close()
        worker = threading.Thread(target=self.send_ignoring_errors, args=(a,), daemon=True)
        worker.start()
        worker.join(5.0)
        a.close()
        self.assertFalse(worker.is_alive(), "the drain before a send read the end of the connection for ever")

    @staticmethod
    def send_ignoring_errors(s: socket.socket):
        try:
            W.ws_send_text(s, '{"cmd":"note_on"}', max_retries=1)
        except OSError:
            pass


if __name__ == "__main__":
    unittest.main()
