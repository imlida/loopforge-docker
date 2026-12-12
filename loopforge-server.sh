#!/bin/bash
# ---------------------------------------------------------------------------
# The platform, as supervisord runs it (program `loopforge`).
#
#   1. Wait for the database. Compose already waits for MySQL's health check
#      before it starts the container; this covers a database that restarts
#      while the container runs, and an external one. It waits as long as it
#      takes instead of exiting, so supervisord never gives up on the
#      platform just because MySQL was down for a while.
#   2. Apply the migrations upstream's compose runs before every platform
#      start (its artifact-migration service; the list is read from
#      upstream's compose.yaml at build time). They are safe to repeat.
#   3. Become agentflow. exec, so supervisord's SIGTERM reaches it directly:
#      it stops claiming work, drains for AGENTFLOW_DRAIN_TIMEOUT, then exits.
# ---------------------------------------------------------------------------
set -euo pipefail

log() { printf 'loopforge-server: %s\n' "$*"; }

started=$SECONDS
reported=0
until err=$(loopforge-mysql --connect-timeout=5 -e 'SELECT 1' 2>&1 >/dev/null); do
    waited=$((SECONDS - started))
    if [ $waited -ge $((reported + 30)) ]; then
        reported=$waited
        log "waiting for the database (${waited}s): ${err:-no answer}"
    fi
    sleep 2
done
[ $reported -eq 0 ] || log "the database answers after $((SECONDS - started))s"

cd /app/share/loopforge
while read -r migration; do
    [ -n "$migration" ] || continue
    if ! out=$(loopforge-mysql < "$migration" 2>&1); then
        log "$migration failed: $out"
        exit 1
    fi
done < pre-start-migrations

cd /app
exec /app/bin/agentflow -workspaces "$LOOPFORGE_DATA_DIR/workspaces"
