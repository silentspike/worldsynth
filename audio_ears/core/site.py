"""Where a run runs: on the appliance itself, or elsewhere with the appliance over ssh (#514).

There was one copy of the measuring chain for each: `audio_ears` for a
laptop and `audio_ears_appliance` for the appliance, and fixes made in
one copy were missing in the other. Now both start the one core, and
what differs between the two places is asked here: the recordings of
the engine and of the UR22 are on this machine, or they are fetched.

`WORLDSYNTH_EARS_SITE=appliance` or `=remote` says it explicitly. By
default the run is where the engine is: the engine it measures
(`WORLDSYNTH_WS_HOST`, the appliance by default) has an address of this
machine, and the measuring directory exists. The directory alone does
not say it: a development desktop has one as well (for an engine run
there), and a run from that desktop against the appliance's engine took
the desktop for the appliance.
"""
import os
import re
import socket
from pathlib import Path

# The machines are named in one place, private/site.env (KEY=VALUE, a local
# file, not in git), and the environment wins over it. Without either every
# value is this machine: a fresh checkout measures the engine it runs itself.
_REPO = Path(__file__).resolve().parents[2]
SITE_FILE = Path(os.environ.get("WORLDSYNTH_SITE_FILE", _REPO / "private" / "site.env"))


def _site_file(path: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    try:
        text = path.read_text()
    except OSError:
        return values
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, _, value = line.partition("=")
        values[key.strip()] = value.strip().strip('"').strip("'")
    return values


_SITE = _site_file(SITE_FILE)


def setting(key: str, default: str) -> str:
    """A setting of the site: the environment, else private/site.env, else `default`."""
    return os.environ.get(key) or _SITE.get(key) or default


APPLIANCE_HOST = setting("WORLDSYNTH_APPLIANCE_SSH", "localhost")
APPLIANCE_DIR = "/srv/ears"
APPLIANCE_ENGINE_HOST = setting("WORLDSYNTH_APPLIANCE_IP", "127.0.0.1")
APPLIANCE_NAME = setting("WORLDSYNTH_APPLIANCE_NAME", "localhost")
BUILD_SSH = setting("WORLDSYNTH_BUILD_SSH", "localhost")
BUILD_SSH_FROM_APPLIANCE = setting("WORLDSYNTH_BUILD_SSH_FROM_APPLIANCE", BUILD_SSH)
APPLIANCE_REPO = setting("WORLDSYNTH_APPLIANCE_REPO", str(_REPO))
APPLIANCE_NFS = setting("WORLDSYNTH_APPLIANCE_NFS", str(_REPO / "appliance"))
WORK_TMP = setting("WORLDSYNTH_WORK_TMP", "")  # "": the system's temp directory


def work_tmp() -> str | None:
    """The directory for temporary files (a large one on the development machines), or None for the system's."""
    return WORK_TMP if WORK_TMP and Path(WORK_TMP).is_dir() else None
# An engine started with `--instance NAME` records into /srv/ears/NAME
# (src/io/instance.zig, #536): several engines on one machine, one for
# each session on a development desktop. WORLDSYNTH_INSTANCE names the one measured.
INSTANCE_NAME = re.compile(r"[A-Za-z0-9_-]{1,32}")


def timing_not_decided(over_the_loop: bool) -> str:
    """Why what the engine counts of late blocks and gaps does not pass or fail this run; "" where it does.

    It does in every run over the UR22 loop, whatever the engine is called, and on the appliance, where one engine has the
    machine to itself. An instance runs beside others and beside builds: that its recordings are local files
    (`on_appliance`) says nothing of that.
    """
    if over_the_loop:
        return ""
    if name := os.environ.get("WORLDSYNTH_INSTANCE", "").strip():
        return f"instance {name} runs beside others"
    return "" if on_appliance() else "desktop"


def ears_dir() -> str:
    """Where the engine measured puts its recordings: /srv/ears, or /srv/ears/NAME of its instance."""
    name = os.environ.get("WORLDSYNTH_INSTANCE", "").strip()
    if not name:
        return APPLIANCE_DIR
    if not INSTANCE_NAME.fullmatch(name):
        raise ValueError(f"WORLDSYNTH_INSTANCE={name!r}: letters, digits, _ and -, up to 32 (as --instance)")
    return f"{APPLIANCE_DIR}/{name}"


def engine_is_here() -> bool:
    """Whether the engine measured (WORLDSYNTH_WS_HOST) runs on this machine."""
    host = os.environ.get("WORLDSYNTH_WS_HOST") or APPLIANCE_ENGINE_HOST
    try:
        address = socket.gethostbyname(host)
    except OSError:
        return False
    if address.startswith("127."):
        return True
    # An address of this machine is one a socket can be bound to.
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
            probe.bind((address, 0))
        return True
    except OSError:
        return False


def on_appliance(directory: str | None = None) -> bool:
    """Whether this run is on the appliance (its recordings are local files).

    `directory` stands for the measuring directory (tests point it elsewhere).
    """
    site = os.environ.get("WORLDSYNTH_EARS_SITE", "").strip().lower()
    if site in ("appliance", "local"):
        return True
    if site in ("remote", "laptop", "desktop"):
        return False
    return Path(directory or APPLIANCE_DIR).is_dir() and engine_is_here()


def appliance_command(command: str, ssh_options: tuple[str, ...] = ()) -> list[str]:
    """The argv that runs a shell `command` on the appliance: a shell there, ssh from elsewhere."""
    if on_appliance():
        return ["sh", "-c", command]
    return ["ssh", *ssh_options, APPLIANCE_HOST, command]
