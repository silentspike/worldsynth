"""The engine's WebSocket token (#536).

The engine lets in only who brings its token, as the query parameter
`token` of the URL. It makes the token on its first start and keeps it in
~/.config/worldsynth/ws-token (only its user can read it). On the engine's
host a client reads that file; on another machine (the laptop) it reads a
copy, fetched once over ssh from the engine's host, and fetches it again
when the engine refuses the copy.

The copy is kept beside the file, one for each host (ws-token.HOST).
It was kept in the file itself: on a development desktop, which runs an engine of
its own as well, a run against the appliance wrote the appliance's token
over the desktop engine's, and every UI started there after it was
refused (401).
"""
import os
import pathlib
import re
import subprocess

TOKEN_RE = re.compile(r"[0-9a-f]{32}")
# The engine's host as ssh knows it (~/.ssh/config): WORLDSYNTH_ENGINE_SSH, else the
# appliance of private/site.env (audio_ears/core/site.py), else this machine.
from . import site as _site
ENGINE_SSH = os.environ.get("WORLDSYNTH_ENGINE_SSH") or _site.APPLIANCE_NAME
LOCAL_HOSTS = ("localhost", "127.0.0.1", "::1")


def token_file(host: str | None = None) -> pathlib.Path:
    """Where the token is kept: $XDG_CONFIG_HOME/worldsynth/ws-token, else ~/.config/…

    With the `host` of an engine on another machine: the copy of its token.
    """
    config = os.environ.get("XDG_CONFIG_HOME") or str(pathlib.Path.home() / ".config")
    own = pathlib.Path(config) / "worldsynth" / "ws-token"
    if host is None or host in LOCAL_HOSTS:
        return own
    return own.with_name("ws-token." + re.sub(r"[^A-Za-z0-9_.-]", "_", host))


def _read(path: pathlib.Path) -> str | None:
    try:
        token = path.read_text().strip()
    except (FileNotFoundError, PermissionError):
        return None
    return token if TOKEN_RE.fullmatch(token) else None


def _keep(path: pathlib.Path, token: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        os.write(fd, (token + "\n").encode())
    finally:
        os.close(fd)
    os.chmod(path, 0o600)


def fetch(ssh_host: str = ENGINE_SSH, runner=subprocess.run, host: str | None = None) -> str | None:
    """The token as the engine's host has it, kept here as the copy for `host`; None if not to be had."""
    try:
        result = runner(
            ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", ssh_host,
             'cat "${XDG_CONFIG_HOME:-$HOME/.config}/worldsynth/ws-token"'],
            capture_output=True, text=True, timeout=20)
    except (OSError, subprocess.TimeoutExpired):
        return None
    token = (result.stdout or "").strip()
    if result.returncode != 0 or not TOKEN_RE.fullmatch(token):
        return None
    _keep(token_file(host or ssh_host), token)
    return token


def engine_token(host: str, refresh: bool = False, runner=subprocess.run) -> str:
    """The token for the engine at `host`.

    WORLDSYNTH_WS_TOKEN if set; else the file; for an engine on another
    machine the copy fetched from it (again when `refresh`: the engine
    refused the copy).
    """
    env = os.environ.get("WORLDSYNTH_WS_TOKEN", "").strip()
    if env:
        return env
    remote = host not in LOCAL_HOSTS
    # Refused: a copy from the engine's host first. On that host itself the
    # fetch finds no way there, and the file is what counts.
    if refresh and remote:
        token = fetch(runner=runner, host=host)
        if token:
            return token
    # A copy for this host; else the file (the engine's own on its host,
    # and on a laptop the copy as it was kept before there were copies).
    token = (_read(token_file(host)) if remote else None) or _read(token_file())
    if token:
        return token
    if remote and not refresh:
        token = fetch(runner=runner, host=host)
        if token:
            return token
    raise RuntimeError(
        f"no WebSocket token for the engine at {host}: the engine makes it on its first start "
        f"({token_file()} on its host); from another machine it is fetched with "
        f"ssh {ENGINE_SSH} (or set WORLDSYNTH_WS_TOKEN)")


def ws_path(host: str, refresh: bool = False) -> str:
    """The path of the WebSocket request, with the token: '/?token=…'."""
    return f"/?token={engine_token(host, refresh=refresh)}"


def ws_url(host: str, port: int, refresh: bool = False) -> str:
    """The whole URL, for clients that take one."""
    return f"ws://{host}:{port}{ws_path(host, refresh=refresh)}"


def handshake_refused(response: bytes) -> str | None:
    """None if the server switched protocols; else its status line."""
    status = response.split(b"\r\n", 1)[0].decode(errors="replace")
    return None if " 101 " in f"{status} " else status
