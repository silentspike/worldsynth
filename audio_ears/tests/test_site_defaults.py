"""The machines of the setup come from private/site.env or the environment, never from the code.

private/site.env is a local file, not in git: without it audio_ears must start
and point at this machine (localhost, 127.0.0.1). Each case runs in a fresh
interpreter, since the values are read when site.py is imported.
"""
import json
import os
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
PROBE = (
    "import json; from audio_ears.core import site, ws, engine_token, capture;"
    "print(json.dumps({'ssh': site.APPLIANCE_HOST, 'ip': site.APPLIANCE_ENGINE_HOST, 'name': site.APPLIANCE_NAME,"
    " 'build': site.BUILD_SSH, 'ws': ws.WS_HOST, 'token_ssh': engine_token.ENGINE_SSH, 'nfs': str(capture.NFS_DIR),"
    " 'tmp': site.work_tmp()}))"
)


def clean_env(**extra):
    env = {k: v for k, v in os.environ.items() if not k.startswith("WORLDSYNTH_")}
    env.update(extra)
    return env


def probe(env):
    out = subprocess.run([sys.executable, "-c", PROBE], cwd=ROOT, env=env, capture_output=True, text=True, timeout=60)
    assert out.returncode == 0, out.stderr
    return json.loads(out.stdout.strip().splitlines()[-1])


def test_without_a_site_file_everything_is_this_machine(tmp_path):
    values = probe(clean_env(WORLDSYNTH_SITE_FILE=str(tmp_path / "absent.env")))
    assert values["ssh"] == "localhost" and values["name"] == "localhost" and values["build"] == "localhost"
    assert values["ip"] == "127.0.0.1" and values["ws"] == "127.0.0.1" and values["token_ssh"] == "localhost"
    assert values["nfs"] == str(ROOT / "appliance")
    assert values["tmp"] is None


def test_audio_ears_starts_without_a_site_file(tmp_path):
    out = subprocess.run([sys.executable, "-m", "audio_ears", "--help"], cwd=ROOT, capture_output=True, text=True, timeout=120,
                         env=clean_env(WORLDSYNTH_SITE_FILE=str(tmp_path / "absent.env")))
    assert out.returncode == 0, out.stderr
    assert "--suite" in out.stdout


def test_the_site_file_names_the_machines_and_the_environment_wins(tmp_path):
    site_file = tmp_path / "site.env"
    site_file.write_text("# a comment\nWORLDSYNTH_APPLIANCE_SSH=player@192.0.2.73\nWORLDSYNTH_APPLIANCE_IP=192.0.2.73\n"
                         "WORLDSYNTH_APPLIANCE_NAME=appliance-test\nWORLDSYNTH_BUILD_SSH=builder-test\n")
    values = probe(clean_env(WORLDSYNTH_SITE_FILE=str(site_file)))
    assert values["ssh"] == "player@192.0.2.73" and values["ip"] == "192.0.2.73" and values["ws"] == "192.0.2.73"
    assert values["name"] == "appliance-test" and values["token_ssh"] == "appliance-test" and values["build"] == "builder-test"
    values = probe(clean_env(WORLDSYNTH_SITE_FILE=str(site_file), WORLDSYNTH_WS_HOST="127.0.0.1", WORLDSYNTH_APPLIANCE_NAME="other"))
    assert values["ws"] == "127.0.0.1" and values["name"] == "other"


def test_the_scripts_read_the_same_file_and_the_environment_wins(tmp_path):
    site_file = tmp_path / "site.env"
    site_file.write_text("WORLDSYNTH_APPLIANCE_NAME=appliance-test\nWORLDSYNTH_BUILD_SSH=builder-test\n")
    show = '. scripts/site.sh; echo "$WORLDSYNTH_APPLIANCE_NAME $WORLDSYNTH_BUILD_SSH"'
    out = subprocess.run(["bash", "-c", show], cwd=ROOT, capture_output=True, text=True, timeout=30,
                         env=clean_env(WORLDSYNTH_SITE_FILE=str(site_file)))
    assert out.stdout.split() == ["appliance-test", "builder-test"], out.stderr
    out = subprocess.run(["bash", "-c", show], cwd=ROOT, capture_output=True, text=True, timeout=30,
                         env=clean_env(WORLDSYNTH_SITE_FILE=str(site_file), WORLDSYNTH_BUILD_SSH="mine"))
    assert out.stdout.split() == ["appliance-test", "mine"]
