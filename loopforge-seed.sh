#!/bin/bash
# ---------------------------------------------------------------------------
# Install the schema extensions and the starter catalog: the generated
# columns run details read, the built-in sandbox, the public LOOPs, the
# welcome project, and upstream's rewrites of the built-in LOOPs.
#
#   loopforge-seed           what supervisord runs once at container start
#   loopforge-seed --force   run again although nothing changed
#
# This is upstream's own scripts/install-schema-extensions.sh, unmodified,
# from the pinned release (see seed/docker-access.sh for how it reaches the
# database). Upstream runs it from the host after `./start.sh` and
# `./start.sh pull`, once the platform has created its tables. Here the
# container does the same, at the same moment:
#   - it waits until the platform answers /api/health?ready=1,
#   - then runs the script once per image and database: the key is the
#     image's LoopForge commit plus the server's @@server_uuid, which MySQL
#     generates with a new data directory. So a restart does not replay the
#     catalog (an entry you deleted stays deleted, as with upstream), while
#     a new image or a new database gets it.
#
# LOOPFORGE_SEED=0 turns it off (a database you manage yourself).
# The outcome is in /run/loopforge/seed-status for deploy.sh and
# smoke-test.sh: "ok <what>", "running <since>", "failed <why>" or "off".
# ---------------------------------------------------------------------------
set -uo pipefail

STATUS=/run/loopforge/seed-status
MARKER=/data/.loopforge-seed
READY_TIMEOUT=${LOOPFORGE_SEED_TIMEOUT:-900}

log() { printf 'loopforge-seed: %s\n' "$*"; }
status() {
    mkdir -p "${STATUS%/*}"
    printf '%s\n' "$*" > "$STATUS.tmp" && mv "$STATUS.tmp" "$STATUS"
}
fail() {
    log "$*"
    status "failed $*"
    exit 1
}

force=false
case ${1:-} in
    --force) force=true ;;
    '') ;;
    *) echo "usage: loopforge-seed [--force]" >&2; exit 2 ;;
esac

if [ "${LOOPFORGE_SEED:-1}" = 0 ]; then
    log "off (LOOPFORGE_SEED=0)"
    status "off"
    exit 0
fi
status "running $(date -u +%FT%TZ)"

url="http://127.0.0.1:${AGENTFLOW_HTTP_PORT:-8080}/api/health?ready=1"
started=$SECONDS
until curl -fsS -o /dev/null --max-time 5 "$url" 2>/dev/null; do
    [ $((SECONDS - started)) -lt "$READY_TIMEOUT" ] \
        || fail "the platform was not ready within ${READY_TIMEOUT}s"
    sleep 2
done

commit=$(cat /app/loopforge-commit 2>/dev/null)
server=$(loopforge-mysql --batch --skip-column-names -e 'SELECT @@server_uuid' 2>&1) \
    || fail "cannot read @@server_uuid: $server"
key="$commit $server"

if ! $force && [ -f "$MARKER" ] && [ "$(cat "$MARKER")" = "$key" ]; then
    log "already installed for this image and database"
    status "ok up to date"
    exit 0
fi

log "installing the schema extensions and the starter catalog"
cd /app/share/loopforge || fail "missing /app/share/loopforge"
if ! bash scripts/install-schema-extensions.sh 2>&1 | sed 's/^/loopforge-seed: /'; then
    fail "install-schema-extensions.sh failed (the lines above say why)"
fi
mkdir -p "${MARKER%/*}" && printf '%s\n' "$key" > "$MARKER" \
    || log "could not write $MARKER; the next start installs again (harmless)"
log "done"
status "ok installed $(date -u +%FT%TZ)"
