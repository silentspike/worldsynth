#!/usr/bin/env python3
"""How late the audio thread wakes after a period becomes free (#543, AC-2).

For each period size, runs of a fixed length: the distribution of the
lateness from the engine's rt_stats (median, P99, P99.9, largest), the
entries into the deepest C-state per second on the CPU of the audio thread,
and the XRuns of the engine and of the device. Prints a Markdown table.
The lateness runs from the moment the driver moved the pointer to the
thread running (deep sleep states, the scheduler). "Pointer past period"
is how far the driver moved it at once (USB: a URB), "Probe" what the
measurement costs the audio thread. "Stale" counts wakes whose stamp was
older than the buffer (stamps off): it must be 0, or nothing is measured.

Run on the appliance, beside the engine, from the root of the repository:

    python3 scripts/wake-lateness.py [--sizes 128,32] [--runs 5] [--seconds 90] [--cpu 3]
"""
import argparse
import json
import pathlib
import sys
import time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
from audio_ears.core import ws as wsm  # noqa: E402

BUCKETS_PER_OCTAVE = 4


def bucket_upper_ns(bucket: int) -> int:
    """The upper edge of a bucket of rt_stats (durationBucketUpperNs)."""
    if bucket == 0:
        return 1000
    octave = (bucket - 1) // BUCKETS_PER_OCTAVE
    quarter = (bucket - 1) % BUCKETS_PER_OCTAVE
    return ((1 << octave) * 1000 * (BUCKETS_PER_OCTAVE + quarter + 1)) // BUCKETS_PER_OCTAVE


def percentile_us(counts: list[int], q: float) -> float:
    """The upper edge of the bucket in which the q-th share of the wakes lies (us)."""
    total = sum(counts)
    if total == 0:
        return 0.0
    need = q * total
    running = 0
    for bucket, count in enumerate(counts):
        running += count
        if running >= need:
            return bucket_upper_ns(bucket) / 1000.0
    return bucket_upper_ns(len(counts) - 1) / 1000.0


def cstates(cpu: int) -> dict[str, int]:
    """Entries per C-state of a CPU so far."""
    out = {}
    for state in sorted(pathlib.Path(f"/sys/devices/system/cpu/cpu{cpu}/cpuidle").glob("state*")):
        out[(state / "name").read_text().strip()] = int((state / "usage").read_text())
    return out


def ask(command: dict, answer_type: str | None = None, timeout: float = 3.0) -> dict:
    """Send a command on a connection of its own and wait for its answer.
    One connection held over a run fills with the metering frames the engine
    pushes (4 kB, thirty a second) faster than an answer can be found in them."""
    sock = wsm.ws_connect("127.0.0.1", wsm.WS_PORT)
    try:
        return _ask(sock, command, answer_type, timeout)
    finally:
        sock.close()


def _ask(sock, command: dict, answer_type: str | None, timeout: float) -> dict:
    wsm.ws_send_text(sock, json.dumps(command))
    deadline = time.time() + timeout
    while time.time() < deadline:
        raw = wsm.ws_recv(sock, timeout=max(0.05, deadline - time.time()))
        if raw is None:
            break
        try:
            message = json.loads(raw)
        except (ValueError, TypeError):
            continue
        if not isinstance(message, dict):
            continue
        if answer_type is None and (message.get("ok") is not None or message.get("error") is not None):
            return message
        if answer_type is not None and message.get("type") == answer_type:
            return message
    raise RuntimeError(f"no answer to {command}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--sizes", default="128,32")
    parser.add_argument("--runs", type=int, default=5)
    parser.add_argument("--seconds", type=int, default=90)
    parser.add_argument("--cpu", type=int, default=3)
    args = parser.parse_args()

    deepest = list(cstates(args.cpu))[-1]
    print(f"| Frames | Run | Wakes | Median µs | P99 µs | P99.9 µs | Max µs | Stale | Pointer past period, max frames | Probe mean/max ns | {deepest}/s mean | {deepest}/s max | XRuns | Device XRuns |")
    print("|---|---|---|---|---|---|---|---|---|---|---|---|---|---|", flush=True)
    for size in [int(s) for s in args.sizes.split(",")]:
        ask({"cmd": "set_buffer_size", "val": size})
        time.sleep(3.0)
        for run in range(1, args.runs + 1):
            before = ask({"cmd": "metering"}, "metering")
            ask({"cmd": "rt_stats_reset"})
            per_second = []
            last = cstates(args.cpu)[deepest]
            for _ in range(args.seconds):
                time.sleep(1.0)
                now = cstates(args.cpu)[deepest]
                per_second.append(now - last)
                last = now
            stats = ask({"cmd": "rt_stats"}, "rt_stats")
            after = ask({"cmd": "metering"}, "metering")
            counts = stats.get("wake_counts", [])
            print(
                f"| {size} | {run} | {stats.get('wakes_timed', 0)} | {percentile_us(counts, 0.5):.0f} | "
                f"{percentile_us(counts, 0.99):.0f} | {percentile_us(counts, 0.999):.0f} | {stats.get('wake_max_us', 0)} | {stats.get('wakes_stale', 0)} | "
                f"{stats.get('wake_beyond_max_frames', 0)} | {stats.get('wake_probe_mean_ns', 0)}/{stats.get('wake_probe_max_ns', 0)} | "
                f"{sum(per_second) / len(per_second):.0f} | {max(per_second)} | "
                f"{after.get('xruns', 0) - before.get('xruns', 0)} | {after.get('device_xruns', 0) - before.get('device_xruns', 0)} |",
                flush=True,
            )
    ask({"cmd": "set_buffer_size", "val": 128})
    return 0


if __name__ == "__main__":
    sys.exit(main())
