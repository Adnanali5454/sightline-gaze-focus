#!/bin/bash
# Installs build/Sightline.app into /Applications and relaunches it.
#   scripts/install.sh                 quit, replace, relaunch
#   scripts/install.sh --relaunch-only quit and relaunch the installed copy
set -euo pipefail
cd "$(dirname "$0")/.."

BUNDLE_ID=dev.sightline.app
DEST=/Applications/Sightline.app

quit_running() {
    if pgrep -x Sightline >/dev/null; then
        osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
        for _ in $(seq 1 50); do
            pgrep -x Sightline >/dev/null || return 0
            sleep 0.1
        done
        pkill -x Sightline || true
        sleep 0.3
    fi
}

quit_running
if [ "${1:-}" != "--relaunch-only" ]; then
    if [ ! -d build/Sightline.app ]; then
        echo "error: build/Sightline.app not found; run 'make app' first" >&2
        exit 1
    fi
    rm -rf "$DEST"
    ditto build/Sightline.app "$DEST"
    echo "Installed $DEST"
fi
# SIGHTLINE_ARGS passes launch arguments, e.g. SIGHTLINE_ARGS="--record 3600".
if [ -n "${SIGHTLINE_ARGS:-}" ]; then
    # shellcheck disable=SC2086
    open "$DEST" --args $SIGHTLINE_ARGS
else
    open "$DEST"
fi
echo "Launched Sightline"
