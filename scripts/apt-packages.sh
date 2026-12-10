#!/bin/bash
# Install Ubuntu packages on a CI runner, from another server when one is slow.
#
#   scripts/apt-packages.sh PACKAGE...
#
# The mirror a runner comes with sends 86 MB in 2 to 5 s, or at 0.1 to 1 MB/s
# from the first package to the last: 21 of 108 jobs waited longer than 90 s
# here, one was stopped after 13 minutes, still receiving. Asking the same server again does
# not help. So each attempt has a limit, and the next one asks another server;
# what has arrived stays, so no attempt starts from nothing.
#
# The limits, in seconds: the official archive needed 20 and 34 for all of it
# in the two jobs that asked it, so a server that has not sent everything after
# 60 is slower than the next one should be. Then 120 for that one. If both are
# slow, 600 for the rest: twice what the slowest job that came through needed.
set -u
root=${APT_ROOT:-}
read -r -a limits <<< "${APT_LIMITS:-60 120 600}"
update_limit=60   # 2 to 14 s in 37 jobs
pause=${APT_PAUSE:-5}

# 1: the server the machine came with. 2: the official archive in its place.
# 3: that one again, with what is left.
official() {
  local files=()
  for f in "$root"/etc/apt/apt-mirrors.txt "$root"/etc/apt/sources.list "$root"/etc/apt/sources.list.d/*; do
    [ -f "$f" ] && files+=("$f")
  done
  [ ${#files[@]} = 0 ] || sudo sed -i -E 's#//[a-z0-9.-]+\.archive\.ubuntu\.com#//archive.ubuntu.com#' "${files[@]}"
}

for n in "${!limits[@]}"; do
  limit=${limits[$n]}
  # A runner can come up without its package sources. apt-get update may then
  # only warn and return 0, so the download decides whether to try again.
  sudo timeout -k 10 "$update_limit" apt-get update || true
  sudo timeout -k 10 "$limit" apt-get install -y --download-only "$@"
  rc=$?
  if [ $rc = 0 ]; then
    # Everything is here. Without a limit: an installation is not cut in half.
    sudo apt-get install -y "$@"
    exit
  fi
  why="exit code $rc"
  [ $rc != 124 ] || why="not all there after $limit s"
  echo "packages not fetched (attempt $((n + 1)) of ${#limits[@]}): $why"
  if [ $((n + 1)) -lt ${#limits[@]} ]; then
    official
    sleep "$pause"
  fi
done
echo "::error::The Ubuntu packages could not be fetched in ${#limits[@]} attempts. Nothing was built or tested; re-run this job."
exit 1
