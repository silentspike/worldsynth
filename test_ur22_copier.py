#!/usr/bin/env python3
"""The copier of the UR22 session keeps reading while its output stands still.

The recorder is `arecord | copier`. What reaches the copier has to be taken at
once: the pipe between the two holds 3.6 s of sound, and when it is full,
arecord drops what the interface delivers. Here a producer stands in for
arecord (288 kB/s in pieces of 20 ms) and the output of the copier is a FIFO
whose reader stops reading for six seconds.

Run: python3 -m unittest test_ur22_copier -v
"""
import os
import subprocess
import sys
import tempfile
import threading
import time
import unittest

from audio_ears.core import ur22_session

RATE = 48000 * 2 * 3      # bytes per second: 48 kHz, two channels, 24 bit
PIECE = RATE // 50        # 20 ms
SECONDS = 10.0
STALL_AT, STALL_FOR = 2.0, 6.0

# The copier as it was: read a piece, write it, read the next.
BLOCKING_COPIER = f"""import fcntl, os, sys, time
fcntl.fcntl(0, 1031, {ur22_session.PIPE_BYTES})
out = open(sys.argv[1], "wb", buffering=0)
clock = open(sys.argv[1] + ".clock", "w", buffering=1)
received = 0
last = 0.0
while True:
    chunk = os.read(0, 65536)
    if not chunk:
        break
    received += len(chunk)
    now = time.time()
    out.write(chunk)
    if now - last >= 0.02:
        clock.write("%.6f %d\\n" % (now, received))
        last = now
clock.write("%.6f %d\\n" % (time.time(), received))
"""


def run_copier(source: str) -> dict:
    """Feed the copier for ten seconds while its output stands still for six."""
    with tempfile.TemporaryDirectory() as folder:
        script = os.path.join(folder, "copier.py")
        fifo = os.path.join(folder, "session.raw")
        with open(script, "w") as handle:
            handle.write(source)
        os.mkfifo(fifo)
        drained = {"bytes": 0}

        def drain():
            started = time.monotonic()
            stalled = False
            with open(fifo, "rb", buffering=0) as stream:
                while True:
                    if not stalled and time.monotonic() - started >= STALL_AT:
                        time.sleep(STALL_FOR)  # the disk stands still
                        stalled = True
                    chunk = stream.read(65536)
                    if not chunk:
                        return
                    drained["bytes"] += len(chunk)

        reader = threading.Thread(target=drain)
        reader.start()
        copier = subprocess.Popen([sys.executable, script, fifo], stdin=subprocess.PIPE)
        piece = bytes(PIECE)
        sent = 0
        sent_at = []  # (time, bytes sent by then), on the clock the copier stamps with
        longest = 0.0
        # The producer writes without waiting, as far as the pipe takes it:
        # each time it finds no room counts. That is when arecord would have
        # to wait, and with its own buffer full, lose sound. How long a write
        # takes is the processor's allotment, not the pipe's (0.25 s on a
        # loaded CI runner with the pipe nearly empty).
        refused = 0
        fd = copier.stdin.fileno()
        os.set_blocking(fd, False)
        started = time.monotonic()
        deadline = started
        while time.monotonic() - started < SECONDS:
            before = time.monotonic()
            view = memoryview(piece)
            while view:
                try:
                    view = view[os.write(fd, view):]
                except BlockingIOError:
                    refused += 1
                    time.sleep(0.001)
            longest = max(longest, time.monotonic() - before)
            sent += len(piece)
            sent_at.append((time.time(), sent))
            deadline += 0.02
            wait = deadline - time.monotonic()
            if wait > 0:
                time.sleep(wait)
        copier.stdin.close()
        copier.wait(timeout=30)
        reader.join(timeout=30)
        with open(fifo + ".clock") as handle:
            stamps = [(float(a), int(b)) for a, b in (line.split() for line in handle)]
        gaps = [later[0] - earlier[0] for earlier, later in zip(stamps, stamps[1:])]
        # What was in the pipe at each stamp: sent by then, less received.
        backlog = 0
        i = 0
        for at, received in stamps:
            while i < len(sent_at) and sent_at[i][0] <= at:
                i += 1
            backlog = max(backlog, (sent_at[i - 1][1] if i else 0) - received)
        return {"sent": sent, "written": drained["bytes"], "longest_write_s": longest, "refused": refused,
                "largest_gap_s": max(gaps), "largest_backlog_bytes": backlog, "last_count": stamps[-1][1]}


class Copier(unittest.TestCase):
    def test_a_stall_of_the_output_does_not_reach_the_input(self):
        result = run_copier(ur22_session.COPIER_SOURCE)
        print(f"\n  two threads: longest write of the producer {result['longest_write_s'] * 1000:.1f} ms, "
              f"most in the pipe {result['largest_backlog_bytes'] / RATE * 1000:.0f} ms of sound, "
              f"largest gap in the arrival log {result['largest_gap_s'] * 1000:.0f} ms, "
              f"{result['written']} of {result['sent']} bytes written, the pipe full {result['refused']} times")
        # What would cost arecord sound, and only that: the pipe full (it
        # waits, and the interface overruns), or bytes not arriving. The pipe
        # always had room, never ran full, and everything sent was written.
        self.assertEqual(result["refused"], 0)
        self.assertLess(result["largest_backlog_bytes"], ur22_session.PIPE_BYTES)
        self.assertEqual(result["written"], result["sent"])
        self.assertEqual(result["last_count"], result["sent"])
        # How much stood in the pipe is the scheduler's, not the copier's: it
        # is printed, not judged. A tenth of the pipe was judged, and the test
        # failed one run in three or four on a loaded desktop with nothing
        # lost (692 ms in the pipe, gaps of 926 ms and once 3430 ms: the
        # copier's thread got no processor for that long, 2026-12-02); 0.1 s
        # between two stamps was judged before that (0.12 s on the CI runner).

    def test_the_copier_as_it_was_blocks_its_input(self):
        # The proof that this test sees the fault: six seconds of stall are
        # 2.4 s more than the pipe holds.
        result = run_copier(BLOCKING_COPIER)
        print(f"\n  read-then-write: longest write of the producer {result['longest_write_s'] * 1000:.0f} ms, "
              f"largest gap in the arrival log {result['largest_gap_s'] * 1000:.0f} ms")
        # The producer found the pipe full again and again.
        self.assertGreater(result["refused"], 0)
        self.assertGreater(result["largest_gap_s"], 5.0)
        # The pipe ran (all but the piece the copier holds) full: arecord would lose sound.
        self.assertGreater(result["largest_backlog_bytes"], 0.5 * ur22_session.PIPE_BYTES)


if __name__ == "__main__":
    unittest.main()
