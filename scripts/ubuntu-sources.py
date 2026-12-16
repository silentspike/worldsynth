#!/usr/bin/env python3
"""Give apt the Ubuntu archive when a machine has no Ubuntu source at all.

Some CI runners come up with nothing but a vendor's source: `apt-get update`
succeeds, no package of Ubuntu is found, and trying again does not help. This
looks through the sources and, only if none of them is Ubuntu's, adds the
official archive for the release that runs, signed with the key the system
came with. With an Ubuntu source in place it changes nothing.

    sudo python3 scripts/ubuntu-sources.py [ROOT]

ROOT (default /) is the file system to look at, for the tests.
"""

from __future__ import annotations

import pathlib
import re
import sys
from urllib.parse import urlsplit

KEYRING = "/usr/share/keyrings/ubuntu-archive-keyring.gpg"
ADDED = "etc/apt/sources.list.d/ubuntu-archive.sources"


def source_uris(text: str, deb822: bool) -> list[str]:
    """The URIs of the binary package sources in `text` that are switched on."""
    lines = [line for line in text.splitlines() if not line.lstrip().startswith("#")]
    if not deb822:
        found = (re.match(r"\s*deb\s+(?:\[[^\]]*\]\s+)?(\S+)", line) for line in lines)
        return [match.group(1) for match in found if match]
    uris = []
    for stanza in re.split(r"\n\s*\n", "\n".join(lines)):
        fields: dict[str, str] = {}
        name = ""
        for line in stanza.splitlines():
            if line[:1].isspace():  # goes on from the line before
                fields[name] = fields.get(name, "") + " " + line.strip()
            elif ":" in line:
                name, _, value = line.partition(":")
                name = name.strip().lower()
                fields[name] = value.strip()
        if "deb" in fields.get("types", "").split() and fields.get("enabled", "yes").lower() not in ("no", "false", "0"):
            uris += fields.get("uris", "").split()
    return uris


def is_ubuntu(uri: str, root: pathlib.Path) -> bool:
    """Whether `uri` leads to Ubuntu's own packages (or a list of mirrors that do)."""
    if uri.startswith("mirror+file:"):
        mirrors = root / uri.removeprefix("mirror+file:").lstrip("/")
        if not mirrors.is_file():
            return False
        lines = (line.split("#")[0].split() for line in mirrors.read_text().splitlines())
        return any(is_ubuntu(words[0], root) for words in lines if words)
    host = urlsplit(uri).hostname or ""
    # archive.ubuntu.com, security.ubuntu.com, ports.ubuntu.com and the
    # clouds' mirrors under archive.ubuntu.com.
    return re.search(r"(^|\.)(archive|security|ports)\.ubuntu\.com$", host) is not None


def has_ubuntu_source(root: pathlib.Path) -> bool:
    apt = root / "etc/apt"
    files = [apt / "sources.list", *sorted((apt / "sources.list.d").glob("*"))]
    return any(
        is_ubuntu(uri, root)
        for file in files
        if file.is_file() and file.suffix in (".list", ".sources")
        for uri in source_uris(file.read_text(), file.suffix == ".sources")
    )


def add_archive(root: pathlib.Path) -> str:
    """Write the source of the official archive; returns the release's name."""
    release = dict(
        line.split("=", 1) for line in (root / "etc/os-release").read_text().splitlines() if "=" in line
    )
    if release.get("ID", "").strip('"') != "ubuntu":
        raise SystemExit("::error::ubuntu-sources: this system is not Ubuntu")
    code = release["VERSION_CODENAME"].strip('"')
    if not (root / KEYRING.lstrip("/")).is_file():
        raise SystemExit(f"::error::ubuntu-sources: no {KEYRING}; a source without its key is not added")
    stanza = "Types: deb\nURIs: {uri}\nSuites: {suites}\nComponents: main universe\nSigned-By: " + KEYRING + "\n"
    added = root / ADDED
    added.parent.mkdir(parents=True, exist_ok=True)
    added.write_text(
        stanza.format(uri="http://archive.ubuntu.com/ubuntu", suites=f"{code} {code}-updates")
        + "\n"
        + stanza.format(uri="http://security.ubuntu.com/ubuntu", suites=f"{code}-security")
    )
    return code


def main() -> None:
    root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else "/")
    if has_ubuntu_source(root):
        print("ubuntu-sources: the machine has an Ubuntu source, nothing added")
        return
    print(f"::notice::This machine has no Ubuntu package source; added the official archive ({add_archive(root)}).")


if __name__ == "__main__":
    main()
