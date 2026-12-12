#!/bin/bash
# ---------------------------------------------------------------------------
# Container start: check the settings, fill in defaults, look at how the
# container was started, then hand over to supervisord.
#
# Defaults. docker-compose.yml sets all of these explicitly; the defaults make
# a plain `docker run` behave the same. They are exported here, not in the
# Dockerfile, because the image is also LoopForge's sandbox image and an ENV
# would end up in every sandbox (see the Dockerfile header).
#
# Docker. LOOP runs and conversation workspaces are containers that the
# platform starts on the host's Docker daemon, with host paths in their bind
# mounts. Three things have to hold, and each is checked with the daemon's own
# view of this container:
#   - the daemon answers on /var/run/docker.sock,
#   - LOOPFORGE_DATA_DIR is a bind mount of the same path on the host,
#   - the sandbox image (AGENTFLOW_ISOLATED_IMAGE) is on the daemon.
# A failed check is a warning, not an error: the platform itself runs, only
# work that needs a sandbox fails. Where a value is missing it is taken from
# this container: its image, and its network when it has exactly one.
# ---------------------------------------------------------------------------
set -euo pipefail

log() { printf 'loopforge-start: %s\n' "$*"; }
warn() { printf 'loopforge-start: WARNING: %s\n' "$*" >&2; }
die() {
    printf 'loopforge-start: %s\n' "$*" >&2
    exit 1
}

# --- Required settings -------------------------------------------------------
[ -n "${AGENTFLOW_SESSION_SECRET:-}" ] \
    || die "AGENTFLOW_SESSION_SECRET is not set. ./deploy.sh writes it to .env; for docker run use: -e AGENTFLOW_SESSION_SECRET=\$(openssl rand -hex 32)"
[ -n "${AGENTFLOW_MYSQL_DSN:-}" ] \
    || die "AGENTFLOW_MYSQL_DSN is not set, e.g. loopforge:<password>@tcp(mysql:3306)/loopforge"
data=${LOOPFORGE_DATA_DIR:-}
[ -n "$data" ] \
    || die "LOOPFORGE_DATA_DIR is not set: a host directory, bind-mounted at the same path (-v /srv/loopforge:/srv/loopforge)"
case $data in
    /*) ;;
    *) die "LOOPFORGE_DATA_DIR must be an absolute path, not '$data'" ;;
esac
data=${data%/}
export LOOPFORGE_DATA_DIR=$data

# --- Defaults ------------------------------------------------------------------
# Docker's default HOME for root is /root; LoopForge keeps the CLIs' state
# (HOME) with the workspaces, where sandboxes can mount it.
[ "${HOME:-/root}" != /root ] || export HOME=$data/home
export AGENTFLOW_HTTP_PORT=${AGENTFLOW_HTTP_PORT:-8080}
export AGENTFLOW_AUTH_REQUIRED=${AGENTFLOW_AUTH_REQUIRED:-true}
export AGENTFLOW_ASSISTANT_SESSION_DIR=${AGENTFLOW_ASSISTANT_SESSION_DIR:-/data/assistant}
export AGENTFLOW_CLARIFY_SESSION_DIR=${AGENTFLOW_CLARIFY_SESSION_DIR:-/data/clarify}
export AGENTFLOW_CONVERSATION_DIR=${AGENTFLOW_CONVERSATION_DIR:-$data/conversations}
export AGENTFLOW_RUNTIME_CLI_DIR=${AGENTFLOW_RUNTIME_CLI_DIR:-$data/cli}
export AGENTFLOW_RUNNER_BINARY=${AGENTFLOW_RUNNER_BINARY:-/app/bin/agentflow-runner-{os}-{arch}}
export AGENTFLOW_GATE_MCP_BINARY=${AGENTFLOW_GATE_MCP_BINARY:-/app/bin/agentflow-gate-mcp-{os}-{arch}}
# On SIGTERM the platform stops taking work and waits for what is running,
# 120 minutes by default. Keep that below supervisord's stopwaitsecs (75s)
# and compose's stop_grace_period (90s), so it exits on its own terms.
export AGENTFLOW_DRAIN_TIMEOUT=${AGENTFLOW_DRAIN_TIMEOUT:-60s}
# The pinned commit's date, shown in the profile menu with the version.
if [ -z "${LOOPFORGE_BUILD_DATE:-}" ] && [ -s /app/loopforge-build-date ]; then
    LOOPFORGE_BUILD_DATE=$(cat /app/loopforge-build-date)
    export LOOPFORGE_BUILD_DATE
fi

mkdir -p "$HOME" "$data/workspaces" "$AGENTFLOW_CONVERSATION_DIR" "$AGENTFLOW_RUNTIME_CLI_DIR" \
    "$AGENTFLOW_ASSISTANT_SESSION_DIR" "$AGENTFLOW_CLARIFY_SESSION_DIR" \
    || die "cannot create the directories under $data and /data"

# --- Docker --------------------------------------------------------------------
# This container's ID, as the daemon knows it: Docker bind-mounts
# .../containers/<id>/hostname over /etc/hostname, whatever --hostname says.
self_id() {
    sed -n 's#.*/containers/\([0-9a-f]\{64\}\)/hostname .*#\1#p' /proc/self/mountinfo | head -n 1
}

docker_checks() {
    local self image networks mount
    if ! docker version >/dev/null 2>&1; then
        warn "no Docker daemon answers on /var/run/docker.sock. LOOP runs and conversation"
        warn "workspaces will fail until the host's socket is mounted (docker-compose.yml does)."
        return
    fi
    self=$(self_id)
    if [ -z "$self" ] || ! docker inspect "$self" >/dev/null 2>&1; then
        warn "this container is not on the Docker daemon behind /var/run/docker.sock;"
        warn "sandboxes would run on a daemon that does not see LOOPFORGE_DATA_DIR."
        return
    fi

    mount=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "'"$data"'"}}{{.Type}} {{.Source}}{{end}}{{end}}' "$self")
    if [ "$mount" != "bind $data" ]; then
        warn "LOOPFORGE_DATA_DIR=$data is not a bind mount of the same host path (${mount:-not mounted})."
        warn "The Docker daemon resolves sandbox mounts on the host, so they would see other files."
        warn "Mount it with -v $data:$data, as docker-compose.yml does."
    fi

    if [ -z "${AGENTFLOW_ISOLATED_IMAGE:-}" ]; then
        image=$(docker inspect -f '{{.Config.Image}}' "$self")
        export AGENTFLOW_ISOLATED_IMAGE=$image
        log "sandbox image: $image (this container's, AGENTFLOW_ISOLATED_IMAGE is not set)"
    fi
    if ! docker image inspect "$AGENTFLOW_ISOLATED_IMAGE" >/dev/null 2>&1; then
        warn "the sandbox image $AGENTFLOW_ISOLATED_IMAGE is not on the Docker daemon;"
        warn "LOOP runs fail until it is pulled there."
    fi

    networks=$(docker inspect -f '{{range $name, $_ := .NetworkSettings.Networks}}{{$name}} {{end}}' "$self")
    if [ -z "${AGENTFLOW_DOCKER_NETWORK:-}" ]; then
        set -- $networks
        if [ $# -eq 1 ] && [ "$1" != bridge ] && [ "$1" != host ]; then
            export AGENTFLOW_DOCKER_NETWORK=$1
            log "sandbox network: $1 (this container's, AGENTFLOW_DOCKER_NETWORK is not set)"
        fi
    elif [[ " $networks" != *" $AGENTFLOW_DOCKER_NETWORK "* ]]; then
        warn "sandboxes join the network $AGENTFLOW_DOCKER_NETWORK, which this container is not on"
        warn "(it is on: ${networks% }). They will not reach the platform."
    fi
    if [ -z "${AGENTFLOW_PLATFORM_MCP_URL:-}" ] && [ -n "${AGENTFLOW_DOCKER_NETWORK:-}" ]; then
        export AGENTFLOW_PLATFORM_MCP_URL="http://$(docker inspect -f '{{.Name}}' "$self" | sed 's#^/##'):$AGENTFLOW_HTTP_PORT"
    fi
}
docker_checks

log "LoopForge ${LOOPFORGE_RELEASE_VERSION:-} ($(cut -c1-12 /app/loopforge-commit 2>/dev/null)), data in $data"
# /run is part of the container, so a restart would still show the previous
# start's seed status until loopforge-seed writes its first line.
rm -f /run/loopforge/seed-status
exec /usr/bin/supervisord -c /etc/supervisor/supervisord.conf -n
