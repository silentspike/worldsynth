# shellcheck shell=bash
# The machines of the development setup for the scripts: private/site.env
# (KEY=VALUE, a local file), never over what the environment already
# says. Without the file every value stays unset and the scripts use this
# machine. Sourced: . "$(dirname "$0")/site.sh"
_ws_site="${WORLDSYNTH_SITE_FILE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/private/site.env}"
if [ -f "$_ws_site" ]; then
  while IFS='=' read -r _k _v; do
    case "$_k" in ''|\#*) continue ;; esac
    _k="${_k//[[:space:]]/}"
    [ -z "${!_k:-}" ] && export "$_k=$_v"
  done < "$_ws_site"
fi
unset _ws_site _k _v
