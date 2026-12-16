"""The recordings of the factory presets: only the files of the list get in, and only as the list has them."""
import hashlib
import io
import json
import shutil
import sys
import tarfile
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent / "scripts"))
import factory_samples as fs  # noqa: E402


HELD = {"README.txt": b"where they come from", "samples/b.wav": b"b" * 7000, "samples/keys/a.wav": b"a" * 5000}


@pytest.fixture
def bank(tmp_path):
    """(the folder, the folder of the presets): an archive x.tar.xz of three files, and the list that names them."""
    root, archive = tmp_path / "factory", tmp_path / "x.tar.xz"
    root.mkdir()
    with tarfile.open(archive, "w:xz") as tar:
        for name, data in HELD.items():
            info = tarfile.TarInfo(name)
            info.size = len(data)
            tar.addfile(info, io.BytesIO(data))
    files = {name.removeprefix("samples/"): hashlib.sha256(data).hexdigest() for name, data in HELD.items()}
    lock = {"url": "https://example.org/x", "sha256": fs.sha256(archive), "bytes": archive.stat().st_size, "files": files}
    (root / "samples.lock.json").write_text(json.dumps(lock))
    return tmp_path, root


def give(monkeypatch, data: bytes, asked: list):
    def opened(url, timeout):
        asked.append(url)
        return io.BytesIO(data)

    monkeypatch.setattr(fs.urllib.request, "urlopen", opened)


def test_fetch_brings_what_is_missing_and_asks_the_network_once(bank, monkeypatch):
    tmp, root = bank
    asked = []
    give(monkeypatch, (tmp / "x.tar.xz").read_bytes(), asked)
    assert fs.main(["check"], root) == 1
    assert fs.main(["fetch"], root) == 0
    assert fs.main(["check"], root) == 0
    assert (root / "samples/keys/a.wav").read_bytes() == HELD["samples/keys/a.wav"]
    assert (root / "samples/README.txt").read_bytes() == HELD["README.txt"]
    assert not list(root.rglob("*.part"))
    assert fs.main(["check", "--at", str(tmp / "installed")], root) == 1
    shutil.copytree(root, tmp / "installed")
    assert fs.main(["check", "--at", str(tmp / "installed")], root) == 0
    assert fs.main(["fetch"], root) == 0
    assert asked == ["https://example.org/x"]
    (root / "samples/b.wav").write_bytes(b"c")
    assert fs.main(["check"], root) == 1
    assert fs.main(["fetch", "--from", str(tmp / "x.tar.xz")], root) == 0
    assert fs.main(["check"], root) == 0


def test_a_connection_that_goes_is_tried_again_and_one_that_stays_away_is_said(bank, monkeypatch):
    tmp, root = bank
    monkeypatch.setattr(fs.time, "sleep", lambda _: None)
    data, replies = (tmp / "x.tar.xz").read_bytes(), []

    class Torn(io.BytesIO):
        def read(self, size=-1):
            if self.tell():
                raise TimeoutError("timed out")
            return super().read(50)

    def opened(url, timeout):
        if isinstance(reply := replies.pop(0), Exception):
            raise reply
        return reply
    monkeypatch.setattr(fs.urllib.request, "urlopen", opened)
    for torn in (Torn(data), io.BytesIO(data[:-10]), fs.http.client.IncompleteRead(b"")):
        replies[:] = [fs.urllib.error.URLError("no route"), torn, io.BytesIO(data)]
        assert fs.main(["fetch"], root) == 0 and fs.main(["check"], root) == 0
        (root / "samples/b.wav").unlink()
    replies[:] = [io.BytesIO(data[:-10]) for _ in range(3)]
    with pytest.raises(SystemExit, match=f"{len(data) - 10} of {len(data)} bytes came"):
        fs.main(["fetch"], root)
    replies[:] = [fs.urllib.error.URLError("no route")] * 3
    with pytest.raises(SystemExit, match="https://example.org/x: .*no route"):
        fs.main(["fetch"], root)
    replies[:] = [fs.urllib.error.HTTPError("https://example.org/x", 404, "Not Found", None, None), io.BytesIO(data)]
    with pytest.raises(SystemExit, match="404"):
        fs.main(["fetch"], root)
    assert len(replies) == 1, "what is not there is not asked for again"


@pytest.mark.parametrize("change, word", [
    (lambda d: d[:-20] + b"x" * 20, "checksum"),
    (lambda d: d + b"x", "larger than"),
])
def test_another_archive_writes_nothing(bank, monkeypatch, change, word):
    tmp, root = bank
    give(monkeypatch, change((tmp / "x.tar.xz").read_bytes()), [])
    with pytest.raises(SystemExit, match=word):
        fs.main(["fetch"], root)
    assert not (root / "samples").exists()


def test_only_the_files_of_the_list_come_out_of_an_archive(bank):
    """An archive made to harm, under a list that fits its checksum: a way out of the folder, a link in place of a file, a file nobody asked for."""
    tmp, root = bank
    with tarfile.open(tmp / "bad.tar.xz", "w:xz") as tar:
        for name in ("samples/../../out.wav", "samples/more.wav"):
            info = tarfile.TarInfo(name)
            info.size = 3
            tar.addfile(info, io.BytesIO(b"bad"))
        link = tarfile.TarInfo("samples/b.wav")
        link.type, link.linkname = tarfile.SYMTYPE, "/etc/hostname"
        tar.addfile(link)
    lock = json.loads((root / "samples.lock.json").read_text())
    (root / "samples.lock.json").write_text(json.dumps(lock | {"sha256": fs.sha256(tmp / "bad.tar.xz")}))
    with pytest.raises(SystemExit, match="lacks README.txt, b.wav, keys/a.wav"):
        fs.main(["fetch", "--from", str(tmp / "bad.tar.xz")], root)
    assert not (root / "samples").exists() and not (tmp / "out.wav").exists()


def test_one_file_that_is_another_keeps_all_of_them_out(bank):
    tmp, root = bank
    lock = json.loads((root / "samples.lock.json").read_text())
    lock["files"]["keys/a.wav"] = "0" * 64
    (root / "samples.lock.json").write_text(json.dumps(lock))
    with pytest.raises(SystemExit, match="keys/a.wav in the archive is not the file of the list"):
        fs.main(["fetch", "--from", str(tmp / "x.tar.xz")], root)
    assert not (root / "samples").exists()


@pytest.mark.parametrize("name", ["../x.wav", "/tmp/x.wav", "x.sh"])
def test_a_list_cannot_name_a_place_outside(bank, name):
    _, root = bank
    (root / "samples.lock.json").write_text(json.dumps({"url": "https://x", "sha256": "", "bytes": 1, "files": {name: ""}}))
    with pytest.raises(SystemExit, match="the list names"):
        fs.main(["check"], root)


def test_a_file_the_list_no_longer_names_is_told(bank, capsys):
    tmp, root = bank
    fs.main(["fetch", "--from", str(tmp / "x.tar.xz")], root)
    (root / "samples/keys/old.wav").write_bytes(b"of the list before")
    (root / "samples/keys/a.wav.part").write_bytes(b"not installed")
    capsys.readouterr()
    assert fs.main(["check"], root) == 1
    assert capsys.readouterr().out == "not of the list, delete it: keys/old.wav\n"


def test_a_list_without_files_is_no_list(bank):
    _, root = bank
    (root / "samples.lock.json").write_text(json.dumps({"url": "https://x", "sha256": "", "bytes": 1, "files": {}}))
    with pytest.raises(SystemExit, match="names no file"):
        fs.main(["check"], root)


def test_without_the_list_it_says_what_is_missing(tmp_path):
    for what in (["fetch"], ["check"]):
        with pytest.raises(SystemExit, match=r"samples\.lock\.json is missing: it names the archive"):
            fs.main(what, tmp_path)


def test_only_https(bank):
    _, root = bank
    lock = json.loads((root / "samples.lock.json").read_text())
    (root / "samples.lock.json").write_text(json.dumps(lock | {"url": "http://example.org/x"}))
    with pytest.raises(SystemExit, match="not https"):
        fs.main(["fetch"], root)
