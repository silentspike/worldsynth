"""The arecord process that records the UR22 loopback for a whole run.

While the engine has the interface open, the capture side gets the buffer of
the engine and nothing else: two periods, 256 frames (5.3 ms) at a period of
128. (Measured on 2026-11-20: 24000 frames with the engine stopped, 256 with
it running; both directions of the UR22 share one clock, and the kernel
holds the second stream to the layout of the first.) So arecord has to be
served every 2.7 ms, and whatever keeps it away for 5 ms costs samples.

arecord used to write straight into a file on disk; whenever that write
stalled for longer than the buffer, samples were lost without any trace
(stderr went to /dev/null) and every later segment sat earlier in the
session than its timestamp said. One run lost about 350 ms that way.

Now arecord runs with a real-time priority just under that of the engine's
audio thread and writes into a pipe of 1 MiB (3.6 s of audio); a second
process takes the data out of the pipe, also with a real-time priority, and
moves it to the session file from a thread without one. What arecord got as
its buffer, the priority it runs with and every overrun (when, and how long
at least) are in its log; overruns are counted, reported, and fail Gate D.
"""
from __future__ import annotations

import re

from .ur22_kept import COPIER_PID

STOP_PATTERN = "arecord.*ears_ur22"
PIPE_BYTES = 1 << 20  # /proc/sys/fs/pipe-max-size default
# The engine's audio thread runs with SCHED_FIFO 80. The recorder stays under
# it and over everything else: with 5 it was over the ordinary processes
# only on paper, because the process it hands its data to was one of them
# (see the copier).
ARECORD_RT_PRIORITY = 70
COPIER_RT_PRIORITY = 60
# The copier also notes "<wall-clock time> <bytes received>" every 20 ms, so
# that the position of a moment in the session is known exactly even when
# samples were lost on the way in.
#
# Reading and writing are two threads. The copier used to read a piece and
# write it before reading the next. When a write blocked (the session lay on
# the disk of the container, and that disk stood still for up to 24 s at a
# time on 2026-11-20), nothing was read, the pipe of 1 MB was full after 3.6 s
# and arecord dropped what came after: 66 s of a recording of 499 s, with the
# engine playing on without a single xrun. Now the reader only takes what
# arrives, stamps it and queues it; whatever the writer waits for, the pipe
# stays empty. The queue is memory: 288 kB for every second the writer is
# behind.
#
# The reading thread has a real-time priority of its own. A read holds the
# lock of the pipe while it copies; a reader without priority can be put
# aside in that moment, and arecord, whatever its own priority, then waits
# in its write for a process that is not running, with 5 ms of buffer behind
# it. The writing thread is started before the priority is set and keeps the
# ordinary one.
# F_SETPIPE_SZ = 1031.
def copier_source(reader_priority: int | None = COPIER_RT_PRIORITY) -> str:
    """Source of the copier; `reader_priority` None leaves the reader an ordinary thread."""
    raise_reader = "" if reader_priority is None else f"""try:
    os.sched_setscheduler(0, os.SCHED_FIFO, os.sched_param({reader_priority}))
except (OSError, AttributeError):
    pass
"""
    return _COPIER_HEAD + raise_reader + _COPIER_LOOP


_COPIER_HEAD = f"""import collections, fcntl, os, sys, threading, time
fcntl.fcntl(0, 1031, {PIPE_BYTES})
out = open(sys.argv[1], "wb", buffering=0)
clock = open(sys.argv[1] + ".clock", "w", buffering=1)
# Which process this is, and when it began: whoever makes room asks whether it still runs (ur22_kept).
with open(sys.argv[1] + "{COPIER_PID}", "w") as own, open("/proc/self/stat") as stat:
    own.write("%d %s" % (os.getpid(), stat.read().rsplit(")", 1)[1].split()[19]))
queue = collections.deque()
arrived = threading.Event()
state = {{"done": False}}

def write_out():
    while True:
        arrived.wait(0.05)
        arrived.clear()
        finished = state["done"]
        while queue:
            chunk, stamp = queue.popleft()
            out.write(chunk)
            if stamp:
                clock.write(stamp)
        if finished:
            return

writer = threading.Thread(target=write_out)
writer.start()
"""

_COPIER_LOOP = """received = 0
last = 0.0
while True:
    chunk = os.read(0, 65536)
    if not chunk:
        break
    received += len(chunk)
    now = time.time()
    stamp = None
    if now - last >= 0.02:
        stamp = "%.6f %d\\n" % (now, received)
        last = now
    queue.append((chunk, stamp))
    arrived.set()
queue.append((b"", "%.6f %d\\n" % (time.time(), received)))
state["done"] = True
arrived.set()
writer.join()
"""

COPIER_SOURCE = copier_source()

# Overruns of the most recent session; None until a session has been stopped
# and its log could be read.
last_overruns: int | None = None


def log_path(session_path: str) -> str:
    return f"{session_path}.log"


def pid_path(session_path: str) -> str:
    return f"{session_path}.pid"


def start_stamp_path(session_path: str) -> str:
    return f"{session_path}.start"


def clock_path(session_path: str) -> str:
    return f"{session_path}.clock"


def copier_path(session_path: str) -> str:
    return f"{session_path}.copier.py"


def install_copier_command(session_path: str) -> str:
    """Shell command that writes the copier script next to the session file."""
    return f"cat > {copier_path(session_path)} <<'EARS_COPIER_EOF'\n{COPIER_SOURCE}EARS_COPIER_EOF"


def capture_command(device: str, sample_rate: int, max_seconds: int, session_path: str,
                    priority: int = ARECORD_RT_PRIORITY) -> str:
    """Shell command that records until arecord gets SIGINT or `max_seconds` pass.

    The copier script has to be installed first (`install_copier_command`).
    The start stamp is written right before arecord starts. The pid file is
    passed so that the arecord command line still names the session
    (`STOP_PATTERN` matches it) although the audio goes to stdout.

    arecord is verbose: what it was given as its buffer is the first thing in
    its log. Every line of the log gets the time it was written (an overrun
    is reported the moment it happens), and after a second the scheduling of
    the running process is added.
    """
    log = log_path(session_path)
    pid = pid_path(session_path)
    return (
        f"PRIO=$(chrt -f {priority} true 2>/dev/null && echo 'chrt -f {priority}'); "
        f": > {log}; "
        f"date +%s.%N > {start_stamp_path(session_path)}; "
        f"(sleep 1; chrt -p $(cat {pid}) 2>&1 | sed \"s/^/$(date +%s.%N) /\" >> {log}) > /dev/null 2>&1 & "
        f"{{ $PRIO arecord -v -D {device} -f S24_3LE -c 2 -r {sample_rate} -d {max_seconds} -t raw "
        f"--process-id-file {pid} 2>&1 1>&3 "
        f"| while IFS= read -r line; do echo \"$(date +%s.%N) $line\"; done >> {log}; }} 3>&1 "
        f"| python3 {copier_path(session_path)} {session_path}"
    )


def stop_command() -> str:
    return f"pkill -INT -f '{STOP_PATTERN}'"


_OVERRUN_RE = re.compile(r"\boverrun\b", re.IGNORECASE)


def count_overruns(log_text: str) -> int:
    """Number of overruns arecord reported ("overrun!!! (at least … ms long)")."""
    return sum(1 for line in log_text.splitlines() if _OVERRUN_RE.search(line))


_OVERRUN_LINE_RE = re.compile(r"^(\d+\.\d+) .*\boverrun\b", re.IGNORECASE)
_AT_LEAST_RE = re.compile(r"at least ([\d.]+) ms")
_BUFFER_RE = re.compile(r"\bbuffer_size\s*:\s*(\d+)")
_POLICY_RE = re.compile(r"scheduling policy: (\S+)")
_PRIORITY_RE = re.compile(r"scheduling priority: (\d+)")


def describe_log(log_text: str, sample_rate: int) -> list[str]:
    """What the log says about the recorder, one line each: buffer and priority, then every overrun.

    Overruns are placed against the first line of the log, which arecord
    writes when it starts.
    """
    lines = []
    first = re.match(r"(\d+\.\d+) ", log_text)
    started = float(first.group(1)) if first else None
    buffer = _BUFFER_RE.search(log_text)
    policy = _POLICY_RE.search(log_text)
    priority = _PRIORITY_RE.search(log_text)
    parts = []
    if buffer:
        frames = int(buffer.group(1))
        parts.append(f"buffer {frames} frames ({1000.0 * frames / sample_rate:.1f} ms)")
    if policy and priority:
        parts.append(f"{policy.group(1)} {priority.group(1)}")
    if parts:
        lines.append("recorder: " + ", ".join(parts))
    for line in log_text.splitlines():
        found = _OVERRUN_LINE_RE.match(line)
        if not found:
            continue
        at = float(found.group(1))
        when = f"+{at - started:.1f} s" if started is not None else f"at {at:.3f}"
        length = _AT_LEAST_RE.search(line)
        long = f"at least {length.group(1)} ms" if length else "length not reported"
        lines.append(f"overrun {when}: {long}")
    return lines


def record_log(log_text: str | None) -> int | None:
    """Store the overrun count of a finished session; None if there is no log."""
    global last_overruns
    last_overruns = None if log_text is None else count_overruns(log_text)
    return last_overruns
