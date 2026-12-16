"""A connection a window test holds open is read while the test is busy at the window.

The engine sends 20 metering frames a second to every client. One that takes none for 500 ms is dropped, and the next
command of the test ends in a broken pipe. No engine needed: a partner here sends and drops the way the engine does.
"""
import ast
import collections
import os
import pathlib
import socket
import struct
import threading
import time
import unittest
from unittest import mock

from audio_ears.core import ws

ROOT = pathlib.Path(__file__).resolve().parents[2]
READERS = {"ws_recv", "ws_recv_metering", "read_cpu_timing"}


class Partner:
    """Sends numbered binary frames to every client, drops one that takes nothing for 500 ms, keeps the text it gets."""

    def __init__(self, size: int, every: float):
        self.size, self.every = size, every
        self.sent: list[int] = []
        self.texts: list[list[str]] = []
        self.dropped: list[threading.Event] = []
        self.over = threading.Event()
        self.server = socket.create_server(("127.0.0.1", 0))
        # Small, so that the buffers of this machine do not hide a client that reads nothing.
        self.server.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 16384)
        self.port = self.server.getsockname()[1]
        threading.Thread(target=self._accept, daemon=True).start()

    def _accept(self):
        while True:
            try:
                conn, _ = self.server.accept()
            except OSError:
                return
            request = b""
            while b"\r\n\r\n" not in request:
                request += conn.recv(4096)
            conn.sendall(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n")
            number = len(self.sent)
            self.sent.append(0)
            self.texts.append([])
            self.dropped.append(threading.Event())
            threading.Thread(target=self._send, args=(conn, number), daemon=True).start()
            threading.Thread(target=self._read, args=(conn.dup(), number), daemon=True).start()

    def _send(self, conn, number):
        conn.settimeout(0.5)
        with conn:
            while not self.over.wait(self.every):
                data = struct.pack(">I", self.sent[number]) + bytes(self.size - 4)
                try:
                    conn.sendall(b"\x82\x7f" + struct.pack(">Q", len(data)) + data)
                except OSError:
                    self.dropped[number].set()
                    try:
                        conn.shutdown(socket.SHUT_RDWR)
                    except OSError:
                        pass
                    return
                self.sent[number] += 1

    def _read(self, conn, number):
        buf = bytearray()
        with conn:
            while True:
                try:
                    chunk = conn.recv(65536)
                except TimeoutError:
                    continue
                except OSError:
                    return
                if not chunk:
                    return
                buf += chunk
                while (frame := ws.take_frame(buf)) is not None:
                    self.texts[number].append(frame.data.decode())

    def close(self):
        self.over.set()
        self.server.close()


def until(what, seconds):
    end = time.monotonic() + seconds
    while not what() and time.monotonic() < end:
        time.sleep(0.02)
    return what()


class HeldConnection(unittest.TestCase):
    def setUp(self):
        token = mock.patch.dict(os.environ, {"WORLDSYNTH_WS_TOKEN": "5a" * 16})
        token.start()
        self.addCleanup(token.stop)

    def partner(self, **how):
        partner = Partner(**how)
        self.addCleanup(partner.close)
        return partner

    def connect(self, partner):
        s = ws.ws_connect("127.0.0.1", partner.port)
        self.addCleanup(s.close)
        return s

    def test_the_one_that_is_read_stands_when_the_other_is_dropped(self):
        # 20 frames a second as the engine sends them, larger ones, so that the buffers fill in seconds and not in a minute.
        partner = self.partner(size=200_000, every=0.05)
        silent = self.connect(partner)
        read = self.connect(partner)
        ws.start_drain(read)
        self.assertTrue(partner.dropped[0].wait(20), "the partner kept a client that read nothing: this test proves nothing")
        time.sleep(1.0)
        self.assertFalse(partner.dropped[1].is_set(), "the connection that is read was dropped")
        ws.ws_send_text(read, "still there")
        self.assertTrue(until(lambda: partner.texts[1] == ["still there"], 5), partner.texts[1])
        with self.assertRaises(OSError):
            for _ in range(5):
                ws._read_frame(silent, 0.0)
                ws.ws_send_text(silent, "gone", max_retries=1)
                time.sleep(0.05)
            while ws._read_frame(silent, 1.0) is not None:
                pass

    def test_sending_while_the_connection_is_read_loses_no_frame_either_way(self):
        # ws_send_text empties the connection too: two readers on one socket.
        partner = self.partner(size=9000, every=0.0005)
        taken = []
        whole = ws.take_frame

        def noted(buf):
            frame = whole(buf)
            if frame is not None and frame.opcode == 2:
                taken.append((struct.unpack_from(">I", frame.data)[0], len(frame.data)))
            return frame

        with mock.patch.object(ws, "take_frame", noted):
            s = self.connect(partner)
            ws.start_drain(s)
            texts = [f"command {i}" for i in range(400)]
            for text in texts:
                ws.ws_send_text(s, text)
                time.sleep(0.001)
            self.assertTrue(until(lambda: len(partner.texts[0]) == len(texts), 10), len(partner.texts[0]))
            partner.over.set()
            self.assertTrue(until(lambda: len(taken) >= partner.sent[0], 5), f"{len(taken)} of {partner.sent[0]} frames")
        self.assertEqual(texts, partner.texts[0])
        self.assertGreater(len(taken), 100)
        self.assertEqual([(i, 9000) for i in range(len(taken))], taken)

    def test_two_readers_never_take_from_one_buffer_at_once(self):
        # They rarely meet by themselves: taking a frame is made slow here, so that without the lock they do every time.
        # A frame every 10 ms: no more than two slow readers take, or the partner drops them.
        partner = self.partner(size=100, every=0.01)
        inside, met = [], []
        whole = ws.take_frame

        def slow(buf):
            me = threading.get_ident()
            met.extend(other for other in inside if other != me)
            inside.append(me)
            try:
                time.sleep(0.002)
                return whole(buf)
            finally:
                inside.remove(me)

        s = self.connect(partner)
        mine = ws._PENDING.setdefault(s, bytearray())
        reads = collections.Counter()

        def counted(buf):
            if buf is not mine:  # the reader of a test before, on its way out
                return whole(buf)
            reads[threading.get_ident()] += 1
            return slow(buf)

        with mock.patch.object(ws, "take_frame", counted):
            ws.start_drain(s)
            # Until both have had their turns, however busy the machine is: a lock owes nobody the next one.
            end = time.monotonic() + 30.0
            while (len(reads) < 2 or min(reads.values()) < 20) and time.monotonic() < end:
                ws._read_frame(s, 0.0)
                time.sleep(0.001)
        self.assertEqual(2, len(reads), "only one of the two has read: this test proves nothing")
        self.assertGreaterEqual(min(reads.values()), 20, "one of the two hardly read: this test proves nothing")
        self.assertEqual([], met)


def held(source: str) -> list[str]:
    """What is wrong with the connections a test file keeps in an attribute: opened and not read, or read by the test
    itself beside the reader in the background, which takes its frames."""
    wrong = []
    tree = ast.parse(source)
    calls = [n for n in ast.walk(tree) if isinstance(n, ast.Call) and isinstance(n.func, ast.Name)]
    drained = {n.args[0].attr for n in calls if n.func.id == "start_drain" and isinstance(n.args[0], ast.Attribute)}
    for node in ast.walk(tree):
        if isinstance(node, ast.Assign) and isinstance(node.value, ast.Call) and getattr(node.value.func, "id", "") == "ws_connect":
            wrong += [f"line {node.lineno}: {t.attr} is held and nobody reads it, start_drain after ws_connect"
                      for t in node.targets if isinstance(t, ast.Attribute) and t.attr not in drained]
    wrong += [f"line {n.lineno}: {n.func.id} on {n.args[0].attr}, whose frames the reader in the background takes"
              for n in calls if n.func.id in READERS and n.args and isinstance(n.args[0], ast.Attribute) and n.args[0].attr in drained]
    return wrong


class TheWindowTests(unittest.TestCase):
    def test_every_connection_they_hold_is_read(self):
        files = sorted(ROOT.glob("test_ui_*.py"))
        self.assertGreater(len(files), 20)
        self.assertGreater(sum("start_drain(" in path.read_text() for path in files), 10)
        self.assertEqual({}, {path.name: wrong for path in files if (wrong := held(path.read_text()))})

    def test_a_connection_nobody_reads_is_found(self):
        self.assertEqual(1, len(held("cls.sock = ws_connect()\nws_send_text(cls.sock, '')")))
        self.assertEqual(1, len(held("cls.sock = ws_connect()\nstart_drain(cls.sock)\nws_recv_metering(cls.sock)")))
        self.assertEqual([], held("cls.sock = ws_connect()\nstart_drain(cls.sock)\ns = ws_connect()\nws_recv(s)"))


if __name__ == "__main__":
    unittest.main()
