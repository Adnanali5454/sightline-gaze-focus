#!/bin/bash
# Average CPU usage of the running Sightline process over N seconds (default 60), sampled once per
# second with top. The first top sample is discarded because it has no baseline.
set -euo pipefail
secs=${1:-60}
pid=$(pgrep -x Sightline | head -1 || true)
if [ -z "$pid" ]; then
    echo "Sightline is not running" >&2
    exit 1
fi
top -l $((secs + 1)) -s 1 -pid "$pid" -stats pid,cpu | awk -v pid="$pid" '
    $1 == pid { n++; if (n > 1) { sum += $2; count++; if ($2 > max) max = $2 } }
    END {
        if (count) printf "Sightline (pid %s): average CPU %.2f%%, max %.1f%% over %d one-second samples\n", pid, sum / count, max, count
        else print "no samples collected"
    }'
