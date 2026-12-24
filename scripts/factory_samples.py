#!/usr/bin/env python3
"""The recordings the factory presets play. They are not in the repository; presets/factory/samples.lock.json names the
archive of a release that holds them and the checksum of every file.

    python3 scripts/factory_samples.py fetch            download what is missing or not the file of the list
    python3 scripts/factory_samples.py fetch --from A   the same out of an archive that is already here
    python3 scripts/factory_samples.py check            exit 1 when a file is missing, another one or not of the list
    python3 scripts/factory_samples.py check --at DIR   the same in the presets/factory of an installation

Only the standard library; nothing is written before its checksum is right.
"""
import argparse
import hashlib
import http.client
import io
import json
import sys
import tarfile
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path, PurePosixPath

ROOT = Path(__file__).resolve().parent.parent / "presets/factory"
BLOCK = 1 << 20
TRIES, REST_S = 3, 5.0
KINDS = (".wav", ".txt")  # as build.zig installs them
INSIDE = "samples/"  # the folder of the archive; README.txt, which says where the recordings come from, lies beside it


def stop(words: str) -> SystemExit:
    return SystemExit(f"factory_samples: {words}")


def sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def wrong(root: Path, files: dict[str, str]) -> list[str]:
    """The files of the list that are missing or not what the list says."""
    return [n for n, want in files.items() if not (root / "samples" / n).is_file() or sha256(root / "samples" / n) != want]


def besides(root: Path, files: dict[str, str]) -> list[str]:
    """What lies there and is not of the list, as after a list that names others: a build would install it too."""
    there = (p for p in (root / "samples").rglob("*") if p.is_file() and p.suffix in KINDS)
    return sorted(n for p in there if (n := p.relative_to(root / "samples").as_posix()) not in files)


def load(url: str, size: int, out: io.BufferedIOBase) -> None:
    with urllib.request.urlopen(url, timeout=60) as reply:  # noqa: S310 - https only, see download
        got = 0
        while block := reply.read(BLOCK):
            got += len(block)
            if got > size:
                raise stop(f"the archive is larger than the {size} bytes of the list")
            out.write(block)
    if got < size:  # a connection that closes early ends the reading without an error
        raise ConnectionError(f"{got} of {size} bytes came")


def download(url: str, size: int, out: io.BufferedIOBase) -> None:
    """The archive into `out`. A connection that goes is tried again, an archive that is another one is not."""
    if not url.startswith("https://"):
        raise stop(f"{url} is not https")
    for left in reversed(range(TRIES)):
        out.seek(0)
        out.truncate()
        try:
            return load(url, size, out)
        except (OSError, http.client.HTTPException) as why:  # refused, lost, timed out, cut off
            gone = isinstance(why, urllib.error.HTTPError) and why.code < 500
            if gone or left == 0:
                raise stop(f"{url}: {why}") from why
            time.sleep(REST_S)


def unpack(archive: Path, files: dict[str, str], root: Path) -> None:
    """Each file of the list, by its name in the list: what else the archive holds, and where it wants to go, does not
    matter. All are read and checked before the first is written."""
    found: dict[str, bytes] = {}
    with tarfile.open(archive, "r:xz") as tar:
        for member in tar:
            name = member.name.removeprefix(INSIDE)
            if not member.isreg() or name not in files or name in found:
                continue
            found[name] = tar.extractfile(member).read()
            if hashlib.sha256(found[name]).hexdigest() != files[name]:
                raise stop(f"{name} in the archive is not the file of the list")
    if left := files.keys() - found.keys():
        raise stop(f"the archive lacks {', '.join(sorted(left))}")
    for name, data in found.items():
        target = root / "samples" / name
        target.parent.mkdir(parents=True, exist_ok=True)
        part = target.with_name(target.name + ".part")
        part.write_bytes(data)
        part.replace(target)


def fetch(root: Path, lock: dict, given: Path | None) -> int:
    files = lock["files"]
    missing = wrong(root, files)
    if not missing:
        print(f"all {len(files)} files are there")
        return 0
    with tempfile.TemporaryDirectory() as work:
        archive = given
        if archive is None:
            archive = Path(work) / "archive"
            with archive.open("wb") as out:
                download(lock["url"], lock["bytes"], out)
        if (held := sha256(archive)) != lock["sha256"]:
            raise stop(f"the archive has the checksum {held}, the list says {lock['sha256']}")
        unpack(archive, {n: files[n] for n in missing}, root)
    print(f"{len(missing)} of {len(files)} files written to {root / 'samples'}")
    return 0


def read_lock(root: Path) -> dict:
    path = root / "samples.lock.json"
    if not path.is_file():
        raise stop(f"{path} is missing: it names the archive with the recordings and the checksum of every file")
    lock = json.loads(path.read_text())
    if not lock["files"]:
        raise stop(f"{path} names no file")
    for name in lock["files"]:
        path = PurePosixPath(name)
        if path.is_absolute() or ".." in path.parts or path.suffix not in KINDS:
            raise stop(f"the list names {name!r}")
    return lock


def main(argv: list[str] | None = None, root: Path = ROOT) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="what", required=True)
    sub.add_parser("fetch").add_argument("--from", dest="given", type=Path)
    sub.add_parser("check").add_argument("--at", type=Path, default=root)
    args = ap.parse_args(argv)
    lock = read_lock(root)
    if args.what == "fetch":
        return fetch(root, lock, args.given)
    faults = [f"missing or another file: {n}" for n in wrong(args.at, lock["files"])]
    faults += [f"not of the list, delete it: {n}" for n in besides(args.at, lock["files"])]
    print("\n".join(faults) or f"all {len(lock['files'])} files are there, and no other")
    return 1 if faults else 0


if __name__ == "__main__":
    sys.exit(main())
