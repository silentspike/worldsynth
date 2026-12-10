"""A folder of its own for each session of the UR22, and where it is kept.

Every suite recorded into the same file and deleted the one before. A run of
many suites was judged and then only the last recording was left: what a test
had failed on could not be listened to or measured again.

Now a session lies in a folder `<time>-<suite>-<commit>`. It is recorded into
memory, as before (a disk that stands still must not reach the recording), and
moves to the disk when the run has ended. On the disk the oldest go when all
of them together are over a size, or when little is free. In memory only the
session of the run itself is left: it is shared with the engine.

Both places are on the appliance. This file imports nothing of ours, so that a
run from elsewhere can send it there as it is (`python3 - new|keep …`).
"""
from __future__ import annotations

import os
import re
import shutil
import sys
import time
from pathlib import Path

# A session is 288 KB a second. All the suites once through the analog path are about 100 minutes, 1.7 GB: two such
# runs stay, the one to judge and the one before it.
KEEP_BYTES = 4 * 10**9
# Less than this free on the disk, and the oldest go as well: it holds the system and the measurements too.
FREE_BYTES = 10**9
# The copier writes its process number here, and when that process began, for as long as the folder exists.
COPIER_PID = ".copier.pid"
# A session on its way to the disk: no session until it is complete.
PART = ".part-"
_FOLDER = re.compile(r"\d{8}-\d{6}-[A-Za-z0-9_.-]+")


def folder_name(when: float, label: str, commit: str) -> str:
    def plain(text: str) -> str:
        return re.sub(r"[^A-Za-z0-9_.]+", "-", text or "").strip("-.") or "unknown"
    return f"{time.strftime('%Y%m%d-%H%M%S', time.localtime(when))}-{plain(label)[:40]}-{plain(commit)[:13]}"


def sessions(root: Path) -> list[Path]:
    """The folders of sessions under `root`, the oldest first. Nothing else that lies there is one."""
    try:
        return sorted(p for p in root.iterdir() if _FOLDER.fullmatch(p.name) and p.is_dir() and not p.is_symlink())
    except OSError:
        return []


def size(folder: Path) -> int:
    return sum(p.stat().st_size for p in folder.rglob("*") if p.is_file())


def recording(folder: Path) -> bool:
    """Whether the copier of this session still runs: the process it was, not another that got its number later.

    A folder without a number is one a run is just setting up, for a minute.
    """
    numbers = list(folder.glob(f"*{COPIER_PID}"))
    if not numbers:
        return time.time() - folder.stat().st_mtime < 60.0
    for path in numbers:
        try:
            pid, began = path.read_text().split()
            stat = Path(f"/proc/{int(pid)}/stat").read_text()
        except (OSError, ValueError):
            continue  # ended
        state, *rest = stat.rsplit(")", 1)[1].split()
        if rest[18] == began and state not in "ZX":  # field 22 of /proc/PID/stat
            return True
    return False


def in_memory(path: Path, mounts: str = "/proc/self/mountinfo") -> bool:
    """Whether `path` lies in a file system that is memory."""
    real, best, kind = os.path.realpath(path), "", ""
    for line in Path(mounts).read_text().splitlines():
        left, _, right = line.partition(" - ")
        point = left.split()[4]
        if (real == point or real.startswith(point.rstrip("/") + "/")) and len(point) >= len(best):
            best, kind = point, right.split()[0]
    return kind in ("tmpfs", "ramfs")


def make_room(root: Path, keep: int = KEEP_BYTES, free: int = FREE_BYTES, *, free_now=None) -> list[str]:
    """Deletes the oldest sessions under `root` until the rest is within `keep` and `free` bytes are free; what went."""
    free_now = free_now or (lambda: shutil.disk_usage(root).free)
    folders = [(folder, size(folder)) for folder in sessions(root)]
    total, gone = sum(n for _, n in folders), []
    for folder, n in folders:
        if total <= keep and free_now() >= free:
            break
        shutil.rmtree(folder)
        total -= n
        gone.append(folder.name)
    return gone


def keep_ended(memory: Path, disk: Path, *, on_disk=lambda path: not in_memory(path)) -> list[str]:
    """Moves every ended session from memory to the disk; one line for each, and for each that went for it."""
    said = []
    for part in disk.glob(f"{PART}*"):  # what a run that was killed while it copied left
        if time.time() - part.stat().st_mtime > 3600.0:
            shutil.rmtree(part, ignore_errors=True)
    for folder in sessions(memory):
        if recording(folder):
            said.append(f"still being recorded, the next run moves it to the disk: {folder.name}")
            continue
        part = disk / f"{PART}{folder.name}"
        try:
            disk.mkdir(parents=True, exist_ok=True)
            if not on_disk(disk):
                raise OSError(f"{disk} is memory, not a disk")
            need = size(folder)
            gone = make_room(disk, KEEP_BYTES - need, FREE_BYTES + need)
            if shutil.disk_usage(disk).free < FREE_BYTES + need:
                raise OSError(f"less than {FREE_BYTES // 10**9} GB would be free on the disk")
            shutil.rmtree(part, ignore_errors=True)  # of this very session, left by a run killed while it copied
            shutil.copytree(folder, part)
            part.rename(disk / folder.name)
            said += [f"deleted for it: {name}" for name in gone] + [f"kept: {disk / folder.name}"]
        except OSError as e:
            shutil.rmtree(part, ignore_errors=True)
            said.append(f"NOT KEPT, the recording is gone: {folder.name}: {e}")
        shutil.rmtree(folder)  # the memory is needed either way
    return said


def new_folder(memory: Path, label: str, commit: str, *, now: float | None = None) -> Path:
    """A new empty folder in memory for a session."""
    memory.mkdir(parents=True, exist_ok=True)
    name = folder_name(time.time() if now is None else now, label, commit)
    for n in range(1, 100):
        folder = memory / (name if n == 1 else f"{name}-{n}")
        try:
            folder.mkdir()
            return folder
        except FileExistsError:
            continue
    raise RuntimeError(f"no folder for a session under {memory}")


if __name__ == "__main__":
    what, *places = sys.argv[1:]
    if what == "keep":
        print("\n".join(keep_ended(Path(places[0]), Path(places[1]))))
    elif what == "new":
        # What a run that broke off left in memory goes to the disk before the next begins.
        for line in keep_ended(Path(places[0]), Path(places[1])):
            print(line, file=sys.stderr)
        print(new_folder(Path(places[0]), places[2], places[3]))
