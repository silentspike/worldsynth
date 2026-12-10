#!/bin/bash
# WorldSynth UI Launcher — garantiert nur EINE Instanz
# Usage: ./start-ui.sh [ws://HOST:9090]   (default: the appliance of private/site.env, else 127.0.0.1)

HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/scripts/site.sh"
BINARY="$HERE/zig-out/bin/worldsynth"
UI_PATH="$HERE/ui/dist"
WS_URL="${1:-ws://${WORLDSYNTH_APPLIANCE_IP:-127.0.0.1}:9090}"

# Kill ALL existing UI binary instances (match only the binary, not shell scripts)
EXISTING=$(pgrep -x worldsynth 2>/dev/null)
if [ -n "$EXISTING" ]; then
    # Filter to only --ui-only instances
    UI_PIDS=""
    for pid in $EXISTING; do
        if grep -q "\-\-ui-only" /proc/$pid/cmdline 2>/dev/null; then
            UI_PIDS="$UI_PIDS $pid"
        fi
    done
    if [ -n "$UI_PIDS" ]; then
        echo "[start-ui] Killing existing UI instances:$UI_PIDS"
        kill $UI_PIDS 2>/dev/null
        sleep 1
        # Force-kill if still alive
        for pid in $UI_PIDS; do
            if kill -0 $pid 2>/dev/null; then
                echo "[start-ui] Force-killing: $pid"
                kill -9 $pid 2>/dev/null
            fi
        done
        sleep 0.5
    fi
fi

# The engine lets in only who brings its token (#536). It keeps it on its
# own host; the UI reads a copy on this one, taken fresh at every start.
WS_HOST=$(printf '%s' "$WS_URL" | sed -E 's#^wss?://([^:/]+).*#\1#')
case "$WS_HOST" in
    localhost|127.0.0.1) ;;
    *)
        ( cd "$(dirname "$0")" && python3 -c 'from audio_ears.core.engine_token import fetch; import sys; sys.exit(0 if fetch() else 1)' ) \
            || echo "[start-ui] Could not fetch the engine's token over ssh; the UI uses the copy it has, if any"
        ;;
esac

echo "[start-ui] Starting UI: $BINARY --ui-only --ui-path $UI_PATH --ws-url $WS_URL"
exec "$BINARY" --ui-only --ui-path "$UI_PATH" --ws-url "$WS_URL"
