#!/usr/bin/env bash
set -euo pipefail

# Check and build the UI on a build server instead of this machine. The
# sources go there, node_modules stay there, and dist/ comes back into
# ui/dist.
#
#   scripts/ui-remote.sh check    svelte-check
#   scripts/ui-remote.sh build    svelte-check, then vite build; dist/ back
#
# The packages come from the registry the builder's ~/.npmrc names.
# Nothing may be built there while a suite measures.

. "$(dirname "$0")/site.sh"   # private/site.env: the machines of the setup
HOST="${UI_BUILD_HOST:-${WORLDSYNTH_BUILD_SSH:-localhost}}"
DIR="${UI_BUILD_DIR:-ui-build}"
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cmd="${1:-build}"

case "$cmd" in
  check|build) ;;
  *) sed -n '4,11p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac

# A package mirror serves its packages under paths of its own; pnpm writes
# those into the lockfile when it resolves anew, and the CI (public registry)
# cannot reach them. The lockfile names no host but the public registry.
hosts="$(grep -oE "https?://[^/[:space:]'\"]+" "$HERE/ui/pnpm-lock.yaml" | grep -vx "https://registry.npmjs.org" | sort -u || true)"
if [[ -n "$hosts" ]]; then
  echo "ui-remote: ui/pnpm-lock.yaml names another host than registry.npmjs.org; remove the ', tarball: …' entries" >&2
  exit 1
fi

ssh -o BatchMode=yes "$HOST" "mkdir -p $DIR/ui"
rsync -a --delete \
  --exclude=/node_modules/ --exclude=/dist/ --exclude=/.svelte-kit/ \
  "$HERE/ui/" "$HOST:$DIR/ui/"

# One install for the lockfile as it is; it changes nothing when the
# lockfile has not changed.
remote="cd $DIR/ui && export PATH=\$HOME/.local/bin:\$PATH && pnpm install --frozen-lockfile --reporter=append-only && pnpm run check"
if [[ "$cmd" == build ]]; then
  remote="$remote && pnpm run build"
fi
ssh -o BatchMode=yes "$HOST" "$remote"

if [[ "$cmd" == build ]]; then
  rsync -a --delete "$HOST:$DIR/ui/dist/" "$HERE/ui/dist/"
  echo "ui-remote: dist/ copied back ($(find "$HERE/ui/dist" -type f | wc -l) files)"
fi
