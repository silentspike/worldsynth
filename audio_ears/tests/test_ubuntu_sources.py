"""scripts/ubuntu-sources.py: the archive is added where no source is Ubuntu's, and only there."""

from __future__ import annotations

import pathlib
import subprocess
import sys

import pytest

SCRIPT = pathlib.Path(__file__).resolve().parents[2] / "scripts" / "ubuntu-sources.py"
ADDED = "etc/apt/sources.list.d/ubuntu-archive.sources"
KEYRING = "usr/share/keyrings/ubuntu-archive-keyring.gpg"

VENDOR = "deb [arch=amd64 signed-by=/usr/share/keyrings/vendor.gpg] https://packages.example.com/ubuntu/26.04/prod resolute main\n"
MIRRORS = "Types: deb\nURIs: mirror+file:/etc/apt/apt-mirrors.txt\nSuites: resolute\nComponents: main universe\n"
ARCHIVE = "Types: deb\nURIs: http://archive.ubuntu.com/ubuntu\nSuites: resolute\nComponents: main universe\n"


def system(root: pathlib.Path, files: dict[str, str], keyring: bool = True) -> subprocess.CompletedProcess:
    (root / "etc/apt/sources.list.d").mkdir(parents=True)
    (root / "etc/os-release").write_text('ID=ubuntu\nVERSION_ID="26.04"\nVERSION_CODENAME=resolute\n')
    if keyring:
        (root / KEYRING).parent.mkdir(parents=True)
        (root / KEYRING).write_bytes(b"key")
    for name, text in files.items():
        (root / name).write_text(text)
    return subprocess.run([sys.executable, str(SCRIPT), str(root)], capture_output=True, text=True)


@pytest.mark.parametrize(
    "files",
    [
        {},
        {"etc/apt/sources.list.d/vendor.list": VENDOR},
        # Switched off, commented out, and a list of mirrors that is not there.
        {"etc/apt/sources.list.d/ubuntu.sources": ARCHIVE + "Enabled: no\n"},
        {"etc/apt/sources.list": "# deb http://archive.ubuntu.com/ubuntu resolute main\n"},
        {"etc/apt/sources.list.d/ubuntu.sources": MIRRORS},
        # A file apt does not read.
        {"etc/apt/sources.list.d/ubuntu.sources.save": ARCHIVE},
    ],
    ids=["nothing", "vendor only", "switched off", "commented out", "mirror list missing", "not read by apt"],
)
def test_without_an_ubuntu_source_the_archive_is_added(tmp_path, files):
    done = system(tmp_path, files)
    assert done.returncode == 0, done.stderr
    assert done.stdout.startswith("::notice::")
    text = (tmp_path / ADDED).read_text()
    assert "Suites: resolute resolute-updates\n" in text
    assert "Suites: resolute-security\n" in text
    assert text.count("Components: main universe\n") == 2
    assert text.count(f"Signed-By: /{KEYRING}\n") == 2
    # What it wrote is an Ubuntu source: a second run adds nothing.
    again = subprocess.run([sys.executable, str(SCRIPT), str(tmp_path)], capture_output=True, text=True)
    assert "nothing added" in again.stdout
    assert (tmp_path / ADDED).read_text() == text


@pytest.mark.parametrize(
    "files",
    [
        {"etc/apt/sources.list.d/ubuntu.sources": "# a comment\n" + ARCHIVE},
        {"etc/apt/sources.list": "deb http://region.ec2.archive.ubuntu.com/ubuntu/ resolute main universe\n"},
        {
            "etc/apt/sources.list.d/ubuntu.sources": MIRRORS,
            "etc/apt/apt-mirrors.txt": "http://azure.archive.ubuntu.com/ubuntu/\tpriority:1\n",
        },
        {"etc/apt/sources.list.d/vendor.list": VENDOR, "etc/apt/sources.list.d/ubuntu.sources": ARCHIVE},
    ],
    ids=["deb822", "one line", "mirror list", "beside a vendor"],
)
def test_with_an_ubuntu_source_nothing_is_added(tmp_path, files):
    done = system(tmp_path, files)
    assert done.returncode == 0, done.stderr
    assert "nothing added" in done.stdout
    assert not (tmp_path / ADDED).exists()


def test_without_the_key_nothing_is_added(tmp_path):
    done = system(tmp_path, {}, keyring=False)
    assert done.returncode != 0
    assert "without its key" in done.stderr
    assert not (tmp_path / ADDED).exists()
