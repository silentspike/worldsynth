#!/usr/bin/env bash
set -euo pipefail

# Run Audio-Ears suites on the audio appliance itself, detached from this
# machine: the internal path and the UR22 loop need neither the laptop nor
# the tunnel to it. A suite that takes five minutes through a VPN takes a
# minute and a half there, and a laptop that runs short of memory or loses
# its connection does not end the run.
#
#   scripts/suites-on-appliance.sh start suite [suite ...]   copy the code, start the chain
#   scripts/suites-on-appliance.sh start --ui suite [...]    the same through the UI
#   scripts/suites-on-appliance.sh start delay:4-CharactersDecay   one test of a suite again
#                                                            (several: suite:TestA,TestB)
#   scripts/suites-on-appliance.sh status                    what has finished, what is running
#   scripts/suites-on-appliance.sh fetch DIR [STALLS]        copy logs and summaries to DIR; STALLS: what watched the
#                                                            window's machine (after --ui, see scripts/ui-lateness.py)
#
# With --ui each suite drives the UI instead (`audio_ears --via-ui --path
# ui`). The UI window stays on the laptop, connected to the engine; the
# test client speaks to the engine's WebSocket, and the engine hands its
# commands to the UI. Recording and analysis run here: nothing of a suite
# runs on the laptop (it took a core of it for 40 minutes on 2026-11-23).
# Nothing may be built or measured on the appliance while the chain runs.

. "$(dirname "$0")/site.sh"   # private/site.env: the machines of the setup
HOST="${WS_APPLIANCE:-${WORLDSYNTH_APPLIANCE_NAME:-localhost}}"
ROOT="${WS_SUITES_DIR:-/tmp/ws-suites}"
HERE="$(cd "$(dirname "$0")/.." && pwd)"

# What became of the last chain, in a word: none, done, running or died. Its log alone does not tell the last two apart:
# a chain that was killed leaves the log of one that runs. One runs while it, or a suite it began, works in its copy of the code.
chain_state() {
  ssh -o BatchMode=yes "${HOST}" "bash -s -- ${ROOT}" <<'STATE'
grep -qs '^START' "$1/out/chain.log" || { echo none; exit; }
! grep -qs '^CHAIN DONE' "$1/out/chain.log" || { echo done; exit; }
for p in $(pgrep -f '[c]hain\.sh|[a]udio_ears(_appliance)? --suite'); do
  [ ! "/proc/$p/cwd" -ef "$1/synth" ] || { echo running; exit; }
done
echo died
STATE
}

case "${1:-}" in
  start)
    shift
    mode=internal
    if [[ "${1:-}" == --ui ]]; then mode=ui; shift; fi
    [[ $# -gt 0 ]] || { echo "name at least one suite" >&2; exit 2; }
    state=$(chain_state)
    if [[ "$state" == running ]]; then
      echo "A chain is running on ${HOST}; see '$0 status'." >&2
      exit 2
    fi
    [[ "$state" != died ]] || echo "The last chain on ${HOST} ended before its last suite; its log goes with this start."
    ssh -o BatchMode=yes "${HOST}" "mkdir -p ${ROOT}/synth ${ROOT}/bin && rm -rf ${ROOT}/out && mkdir -p ${ROOT}/out"
    # The Python side of the repository and the committed results; no
    # recordings, no build output, nothing of the UI or the engine source.
    # What is a link out of the tree here (the baselines) arrives as files.
    rsync -a --delete --copy-unsafe-links \
      --exclude=/.git/ --exclude=/zig-out/ --exclude=/.zig-cache/ --exclude=/zig-cache/ \
      --exclude=/ui/ --exclude=/src/ --exclude=/clap-sdk/ --exclude=/design/ --exclude=/designs/ \
      --exclude=/docs/ --exclude=/plan/ --exclude=/presets/ --exclude=/.claude/ --exclude=/.playwright-cli/ \
      --exclude=__pycache__/ --exclude='*.pyc' --exclude='*.png' --exclude='*.wav' --exclude='*.raw' \
      --exclude=/quality_results/wav/ --exclude=/quality_results/archive/ --exclude='/quality_results/*.html' \
      "${HERE}/" "${HOST}:${ROOT}/synth/"
    # The table of the parameters: what the engine has to hold after INIT is read from it (audio_ears/core/engine_defaults.py).
    (cd "${HERE}" && rsync -aR src/engine/param.zig ui/src/lib/audio/wav.ts "${HOST}:${ROOT}/synth/")
    ssh -o BatchMode=yes "${HOST}" "rsync -a --delete --exclude=/wav/ ${ROOT}/synth/quality_results/ ${ROOT}/quality_results.pristine/"

    # The suites reach the appliance through ssh in many places. On the
    # appliance that ssh is this stand-in: what is meant for the appliance
    # runs in a shell here, as sshd would run it; any other host gets the
    # real ssh.
    ssh -o BatchMode=yes "${HOST}" "cat > ${ROOT}/bin/ssh && chmod +x ${ROOT}/bin/ssh" <<'SHIM'
#!/bin/bash
original=("$@")
while [ $# -gt 0 ]; do
  case "$1" in
    -F|-o|-i|-p|-l|-E|-c|-m|-b|-e|-L|-R|-D|-W|-J|-S|-Q|-O|-w|-B|-I) shift 2 ;;
    -*) shift ;;
    *) break ;;
  esac
done
host="${1:-}"
[ $# -gt 0 ] && shift
# This machine's names: localhost and those of private/site.env, copied here with the code.
names=(localhost 127.0.0.1)
site="$(dirname "$0")/../synth/private/site.env"
if [ -f "$site" ]; then
  while IFS='=' read -r k v; do
    case "$k" in WORLDSYNTH_APPLIANCE_SSH|WORLDSYNTH_APPLIANCE_NAME|WORLDSYNTH_APPLIANCE_IP) names+=("$v") ;; esac
  done < "$site"
fi
for name in "${names[@]}"; do
  if [ "$host" = "$name" ] || [ "${host#*@}" = "${name#*@}" ]; then exec /bin/bash -c "$*"; fi
done
exec /usr/bin/ssh "${original[@]}"
SHIM

    ssh -o BatchMode=yes "${HOST}" "cat > ${ROOT}/chain.sh && chmod +x ${ROOT}/chain.sh" <<'CHAIN'
#!/bin/bash
ROOT="$1"; MODE="$2"; shift 2
OUT=$ROOT/out
export PATH="$ROOT/bin:$PATH"
cd "$ROOT/synth" || exit 1
QUIET=$(sed -n "s/^WORLDSYNTH_SUITES_QUIET=//p" private/site.env 2>/dev/null || true)
# The engine writes every recording to /srv/ears, and nothing took them
# away: 17 585 files and a disk at 84 % on 2026-11-22. What is older than
# two days goes before a chain starts (the results and logs of the runs
# are fetched to the laptop; the raw recordings are needed while a run is
# looked into, not after).
find /srv/ears -maxdepth 1 -type f -mtime +2 -delete 2>/dev/null || true
echo "START $(date +%F\ %T) on $(hostname), path $MODE: $*" >> "$OUT/chain.log"
for entry in "$@"; do
  # `suite` or `suite:Test[,Test]`: the suite whole, or only the tests named
  # (for filters and oscillators: their groups, as `--groups` takes them).
  s="${entry%%:*}"
  only=""; tag="$s"
  if [ "$entry" != "$s" ]; then
    only="${entry#*:}"
    tag="$s.$(printf '%s' "$only" | tr -c 'A-Za-z0-9_.-' '_')"
  fi
  # No suite starts in the quiet window, if the setup names one:
  # WORLDSYNTH_SUITES_QUIET="HHMM-HHMM ZONE" in private/site.env.
  if [ -n "$QUIET" ]; then
    zone="${QUIET#* }"; from="${QUIET%%-*}"; until="${QUIET#*-}"; until="${until%% *}"
    now=$(TZ=$zone date +%H%M)
    if [ "$now" -ge "$from" ] && [ "$now" -lt "$until" ]; then
      sleep $(( $(TZ=$zone date -d "${until:0:2}:${until:2}" +%s) - $(date +%s) ))
    fi
  fi
  t=$(date +%s)
  # The summary and the report of this suite are written by this run or not at
  # all: the one checked in (the oscillators' was of April) was copied out as
  # the result of a run that had broken off (audit 2026-11-25, H2).
  rm -f "quality_results/${s}_summary.json" "quality_results/${s}_report.html"
  if [ "$MODE" = ui ]; then
    # Through the UI a suite records every test on all three paths and sets
    # the UI's controls for each: the filters took more than the 50 minutes
    # of the internal path (stopped at 137 of 177 on 2026-11-25).
    # The window is not on this machine: whether it was late of itself is judged where its machine was watched (`fetch DIR STALLS`).
    WORLDSYNTH_WINDOW_ELSEWHERE=1 timeout 10800 python3 -m audio_ears --suite "$s" ${only:+--groups "$only"} --via-ui --path ui < /dev/null > "$OUT/$tag-$MODE.log" 2>&1
  else
    timeout 3000 python3 -m audio_ears_appliance --suite "$s" ${only:+--groups "$only"} < /dev/null > "$OUT/$tag-$MODE.log" 2>&1
  fi
  rc=$?
  cp "quality_results/${s}_summary.json" "$OUT/$tag-$MODE.json" 2>/dev/null || echo "$tag: no summary written (rc=$rc)" >> "$OUT/chain.log"
  # The report with each test on its paths, before the next line takes it away.
  cp "quality_results/${s}_report.html" "$OUT/$tag-$MODE.html" 2>/dev/null || echo "$tag: no report written (rc=$rc)" >> "$OUT/chain.log"
  # Every suite starts from the committed results (on the laptop: git checkout -- quality_results).
  rsync -a --delete --exclude=/wav/ "$ROOT/quality_results.pristine/" quality_results/
  echo "$tag rc=$rc $(( $(date +%s) - t )) s | $(grep -a 'OVERALL' "$OUT/$tag-$MODE.log" | tail -1 | cut -c1-240) | $(grep -a 'Gate D' "$OUT/$tag-$MODE.log" | tail -1 | cut -c1-70) | $(grep -a 'UR22 stream' "$OUT/$tag-$MODE.log" | tail -1 | cut -c1-110)" >> "$OUT/chain.log"
done
echo "CHAIN DONE $(date +%F\ %T)" >> "$OUT/chain.log"
CHAIN

    quoted=$(printf ' %q' "$@")
    ssh -o BatchMode=yes "${HOST}" "(nohup ${ROOT}/chain.sh ${ROOT} ${mode}${quoted} > /dev/null 2>&1 < /dev/null &); sleep 2; cat ${ROOT}/out/chain.log"
    ;;
  status)
    ssh -o BatchMode=yes "${HOST}" "cat ${ROOT}/out/chain.log 2>/dev/null || echo 'no chain has run'; pgrep -af '[a]udio_ears(_appliance)? --suite' | cut -c1-120 || true"
    [[ "$(chain_state)" != died ]] || echo "THE CHAIN DIED: it ended before its last suite"
    ;;
  fetch)
    [[ -n "${2:-}" ]] || { echo "name a directory" >&2; exit 2; }
    mkdir -p "$2"
    rsync -a "${HOST}:${ROOT}/out/" "$2/"
    ls "$2" | wc -l
    if grep -qas "WINDOW LATE" "$2"/*-ui.log; then
      [[ -n "${3:-}" ]] || { echo "the window was late in a recording: give the stalls of its machine too (scripts/ui-lateness.py)" >&2; exit 2; }
      python3 "${HERE}/scripts/ui-lateness.py" "$3" "$2"/*-ui.log
    fi
    ;;
  *)
    sed -n '4,17p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
    ;;
esac
