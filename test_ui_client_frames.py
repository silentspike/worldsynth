#!/usr/bin/env python3
"""The UI test client reads whole frames, however the bytes arrive, and takes only objects for messages.

Run: python3 -m unittest test_ui_client_frames -v
"""
import json
import socket
import struct
import threading
import time
import unittest
from unittest import mock

import ui_test
from ui_test import UITestClient


def frame(payload: bytes, opcode: int = 0x01) -> bytes:
    head = bytes([0x80 | opcode])
    if len(payload) < 126:
        return head + bytes([len(payload)]) + payload
    return head + bytes([126]) + struct.pack(">H", len(payload)) + payload


class Trickle:
    """A socket that hands out its bytes a few at a time."""

    def __init__(self, data: bytes, piece: int):
        self.data, self.piece = data, piece

    def recv(self, count: int) -> bytes:
        if not self.data:
            raise socket.timeout()
        out, self.data = self.data[:min(count, self.piece)], self.data[min(count, self.piece):]
        return out


def client(data: bytes, piece: int) -> UITestClient:
    c = UITestClient.__new__(UITestClient)
    c._sock = Trickle(data, piece)
    return c


class Frames(unittest.TestCase):
    def test_frames_that_arrive_byte_by_byte_are_read_whole(self):
        first = {"cmd": "ui_test_result", "action": "draw", "ok": True, "pad": "x" * 300}
        second = {"cmd": "ui_test_result", "action": "click", "ok": True}
        stream = frame(json.dumps(first).encode()) + frame(b"\x00" * 40, opcode=0x02) + frame(json.dumps(second).encode())
        for piece in (1, 3, 4096):
            c = client(stream, piece)
            self.assertEqual(c._ws_recv(), first)
            self.assertIsNone(c._ws_recv())       # the binary frame is skipped
            self.assertEqual(c._ws_recv(), second)
            self.assertIsNone(c._ws_recv())       # nothing more: the timeout is not an error

    def test_json_that_is_not_an_object_is_not_a_message(self):
        c = client(frame(b"5") + frame(b'"text"') + frame(b"[1, 2]") + frame(b'{"cmd": "x"}'), 4096)
        self.assertIsNone(c._ws_recv())
        self.assertIsNone(c._ws_recv())
        self.assertIsNone(c._ws_recv())
        self.assertEqual(c._ws_recv(), {"cmd": "x"})


class Endless:
    """A socket that always has another frame waiting: a stream that never pauses.

    (A second thread that floods a real socket does not make such a stream.
    It has to get the interpreter from the reader first, and on a busy
    machine the reader found the socket empty and stopped, as it should,
    after 0, 2 and 44 frames in three runs of twelve.)
    """

    def __init__(self, most: int):
        # `most` frames and no more, so that a reader without an end fails its test and does not hang it.
        self.given, self._most = 0, most
        # select() asks the descriptor: one byte waits on it and is never read.
        self._ours, self._theirs = socket.socketpair()
        self._theirs.sendall(b"\x00")
        self._piece = frame(b"\x00" * 4000, opcode=0x02)
        self._data = b""

    def fileno(self) -> int:
        return self._ours.fileno()

    def recv(self, count: int) -> bytes:
        if not self._data:
            if self.given == self._most:
                raise OSError(f"{self._most} frames read and no end")
            self.given += 1
            self._data = self._piece
        out, self._data = self._data[:count], self._data[count:]
        return out

    def close(self) -> None:
        self._ours.close()
        self._theirs.close()


def connected() -> tuple[UITestClient, socket.socket]:
    """A client on one end of a real socket pair, the 'engine' on the other."""
    ours, theirs = socket.socketpair()
    c = UITestClient.__new__(UITestClient)
    c._io_lock = threading.RLock()
    c._stop_reader = threading.Event()
    c._sock = ours
    c._sock.settimeout(0.5)
    return c, theirs


class ConnectionEnd(unittest.TestCase):
    """The engine drops a client that leaves its frames unread. Scene morph
    over the UI hung on that for 25 minutes: the end of the stream read as
    'no message', and draining the socket never came to an end."""

    def test_a_closed_connection_is_an_error_not_an_endless_drain(self):
        c, engine = connected()
        engine.sendall(frame(b"\x00" * 40, opcode=0x02) + frame(b'{"cmd": "x"}'))
        engine.close()
        started = time.time()
        with self.assertRaises(ConnectionError):
            c._drain_buffer()
        self.assertLess(time.time() - started, 1.0)
        c._sock.close()

    def test_draining_ends_while_frames_keep_coming(self):
        # On a clock of the test: a millisecond goes by with each frame, in whole nanoseconds. Against the real
        # clock this measured how busy the machine was (2.0 s, and up to 9.1 s when the process got no core).
        c = UITestClient.__new__(UITestClient)
        c._sock = Endless(most=5000)
        clock = mock.Mock(wraps=time)
        clock.monotonic_ns = lambda: c._sock.given * 1_000_000
        with mock.patch.object(ui_test, "time", clock):
            drained = c._drain_buffer()
        c._sock.close()
        # It ends by its own limit of two seconds, not sooner and not never.
        self.assertEqual(drained, 2000)

    def test_an_idle_client_keeps_reading(self):
        c, engine = connected()
        c._start_idle_reader()
        # 4 MB of metering frames: more than the socket buffers hold, so a
        # client that does not read would stall the sender for good.
        piece = frame(b"\x00" * 4096, opcode=0x02)
        sent = [0]
        done = threading.Event()

        def send_all():
            for _ in range(1000):
                engine.sendall(piece)
                sent[0] += len(piece)
            done.set()

        # Waited for until it is through, not for a fixed time a send: each
        # send had 0.5 s, and on a loaded CI runner the reader's thread did
        # not get the processor in time (TimeoutError, #592's CI).
        threading.Thread(target=send_all, daemon=True).start()
        self.assertTrue(done.wait(30.0), f"the sender stood still after {sent[0]} bytes: the client does not read")
        # A command still gets its answer afterwards. It is sent from a
        # thread of its own while this one holds the client's lock and
        # reads: sent under the lock from here, it waited on a full buffer
        # that only the locked-out reader would have emptied.
        answer = {"cmd": "ui_test_result", "action": "get_state", "ok": True}
        with c._io_lock:
            threading.Thread(target=engine.sendall, args=(frame(json.dumps(answer).encode()),), daemon=True).start()
            got = None
            deadline = time.time() + 10.0
            while got is None and time.time() < deadline:
                got = c._ws_recv()
        c.close()
        engine.close()
        self.assertEqual(sent[0], 1000 * len(piece))
        self.assertEqual(got, answer)


class FakeEngine(threading.Thread):
    """The other end of a connection: sends metering frames all the time and answers every command."""

    def __init__(self, sock: socket.socket):
        super().__init__(daemon=True)
        self.sock = sock
        self.stop = threading.Event()
        self.answered = 0
        self.send_lock = threading.Lock()

    def read(self, count: int) -> bytes:
        data = b""
        while len(data) < count:
            chunk = self.sock.recv(count - len(data))
            if not chunk:
                raise ConnectionError
            data += chunk
        return data

    def flood(self):
        piece = frame(b"\x00" * 4000, opcode=0x02)
        while not self.stop.is_set():
            with self.send_lock:
                try:
                    self.sock.sendall(piece)
                except OSError:
                    return
            time.sleep(0.001)

    def run(self):
        threading.Thread(target=self.flood, daemon=True).start()
        try:
            while not self.stop.is_set():
                head = self.read(2)
                length = head[1] & 0x7F
                if length == 126:
                    length = struct.unpack(">H", self.read(2))[0]
                key = self.read(4)
                payload = bytes(b ^ key[i % 4] for i, b in enumerate(self.read(length)))
                command = json.loads(payload)
                answer = {"cmd": "ui_test_result", "action": command["action"], "seq": command["seq"], "ok": True}
                with self.send_lock:
                    self.sock.sendall(frame(json.dumps(answer).encode()))
                self.answered += 1
        except (OSError, ConnectionError):
            pass


class Together(unittest.TestCase):
    def test_commands_get_their_answers_while_the_idle_reader_runs(self):
        # The idle reader and a command want the same socket: no answer may be
        # read away by the reader, and nothing may wait for ever.
        c, engine_sock = connected()
        c._seq = 1000
        c._event_log = []
        engine = FakeEngine(engine_sock)
        engine.start()
        c._start_idle_reader()
        started = time.time()
        for _ in range(40):
            result = c._send_and_wait("get_state", timeout=2.0)
            self.assertTrue(result["ok"])
            time.sleep(0.004)   # the idle reader gets its turn in between
        took = time.time() - started
        self.assertEqual(engine.answered, 40)
        self.assertLess(took, 8.0)
        # Closed and connected again (here: the same pair), the reader reads again.
        c._stop_reader.set()
        c._reader.join(timeout=2.0)
        self.assertFalse(c._reader.is_alive())
        c._start_idle_reader()
        self.assertTrue(c._reader.is_alive())
        self.assertTrue(c._send_and_wait("get_state", timeout=2.0)["ok"])
        engine.stop.set()
        c.close()
        engine_sock.close()


if __name__ == "__main__":
    unittest.main()
