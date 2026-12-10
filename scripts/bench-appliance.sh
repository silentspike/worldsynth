#!/usr/bin/env bash
set -euo pipefail

# Measure every test with a timing budget on the audio appliance, the
# hardware the budgets are written for. This replaces the benchmark job of
# the CI: a shared runner measures itself, not the code.
#
#   scripts/bench-appliance.sh            build, measure, report
#   scripts/bench-appliance.sh --no-build measure the test binary that is there
#
# The engine must not run on the appliance while this measures (it holds a
# core at real-time priority); the script refuses to start otherwise.
# A benchmark that misses its budget is measured again, up to three times:
# other guests of the host share the cores, and a single measurement was up
# to 2.8 times too high. Every extra measurement is printed.

. "$(dirname "$0")/site.sh"   # private/site.env: the machines of the setup
HOST="${WS_APPLIANCE:-${WORLDSYNTH_APPLIANCE_NAME:-localhost}}"
DIR="${WS_APPLIANCE_DIR:-/tmp/worldsynth/synth}"
ATTEMPTS="${WS_BENCH_ATTEMPTS:-3}"

if [[ "${1:-}" != "--no-build" ]]; then
  # private/site.env names a build that also puts the binary on the appliance; without it this machine builds.
  ${WORLDSYNTH_BUILD_CMD:-zig} build compile-tests -Doptimize=ReleaseFast
fi

ssh -o BatchMode=yes "${HOST}" bash -s -- "${DIR}" "${ATTEMPTS}" <<'REMOTE'
set -uo pipefail
cd "$1"
if pgrep -x worldsynth >/dev/null; then
  echo "The engine is running on this machine; stop it before measuring." >&2
  exit 2
fi
status=0
# Pinned to one core: the scheduler does not move the measurement around.
taskset -c 1 ./zig-out/bin/test --test-filter=bench "--benchmark-attempts=$2" > /tmp/ws-bench.log 2>&1 || status=1
grep -a -B4 "^FAIL (Test" /tmp/ws-bench.log || true
tail -2 /tmp/ws-bench.log
# The scaling of the thread pool needs four cores and skips itself above.
./zig-out/bin/test --test-filter="thread-pool scaling" > /tmp/ws-bench-pool.log 2>&1 || status=1
grep -a "speedup (1->4" /tmp/ws-bench-pool.log || true
tail -1 /tmp/ws-bench-pool.log
exit "${status}"
REMOTE
