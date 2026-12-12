#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Deploy or update LoopForge on this machine, in one command.
#
#   ./deploy.sh [--build] [--no-pull] [--no-browser]
#
# Steps, each of them safe to repeat:
#   1. check that Docker and Compose v2 are installed and running
#   2. create .env with this installation's own secrets, or add what an older
#      .env lacks (lines that are there are never changed); create the data
#      directory
#   3. pull the images (or build this checkout: --build)
#   4. find the Docker socket path for the sandboxes (see below)
#   5. start MySQL and the platform and wait until the platform is ready
#   6. wait for the schema extensions and the starter catalog
#   7. fetch the agent browser image (Chromium + Playwright MCP)
#   8. print the address, and whether the first account still has to be made
#
# Options:
#   --build       build the platform image from this checkout instead of
#                 pulling it (MySQL is still pulled unless --no-pull)
#   --no-pull     use the images that are already on this machine as they are
#   --no-browser  skip step 7; the first run that uses the browser fetches it
#   -h, --help
#
# Run it again to update. .env, the data directory and the volumes are kept,
# so accounts, projects and workspaces stay. A new image restarts the
# platform, which first gives running agent turns up to a minute to finish.
#
# Docker socket: the platform starts the workspace sandboxes on this
# machine's Docker, through the socket mounted into its container. The mount
# source is a path as the Docker daemon sees it: /var/run/docker.sock for
# Docker Desktop, OrbStack, Colima and rootful Docker, but
# $XDG_RUNTIME_DIR/docker.sock for rootless Docker. Step 4 tries the default
# and the current docker context's socket with a throwaway container, and
# writes the one that works to .env (LOOPFORGE_DOCKER_SOCKET) if it is not
# the default.
#
# Written for bash 3.2, which is what macOS ships.
# ---------------------------------------------------------------------------
set -u

build=false
pull=true
browser=true

usage() { sed -n '2,/^# ----.*$/{/^# ---/d;s/^# \{0,1\}//;p;}' "$0"; }
die()   { printf 'deploy: %s\n' "$*" >&2; exit 1; }
step()  { printf '\n==> %s\n' "$*"; }
note()  { printf '    %s\n' "$*"; }

while [ $# -gt 0 ]; do
    case $1 in
        --build) build=true ;;
        --no-pull) pull=false ;;
        --no-browser) browser=false ;;
        -h | --help) usage; exit 0 ;;
        *) die "unknown option $1 (see --help)" ;;
    esac
    shift
done

# A LoopForge sandbox is a container of the same image. Deploying from one
# would at best start a second installation next to the first.
if [ -e /.dockerenv ] && [ -x /usr/local/bin/loopforge-start ]; then
    die "this is the inside of a LoopForge container. Run deploy.sh on the Docker host."
fi

here=$(cd "$(dirname "$0")" && pwd)
cd "$here" || die "cannot enter $here"
[ -f docker-compose.yml ] \
    || die "docker-compose.yml is not next to this script; run it from a checkout of the repository"

# --- 1. Docker ---------------------------------------------------------------
step "Checking Docker"
command -v docker >/dev/null 2>&1 \
    || die "Docker is not installed. macOS: OrbStack (https://orbstack.dev) or Docker Desktop. Linux: https://docs.docker.com/engine/install/"
docker info >/dev/null 2>&1 \
    || die "the Docker daemon does not answer. Start OrbStack or Docker Desktop; on Linux: sudo systemctl start docker (and check that this user may use Docker)"
docker compose version >/dev/null 2>&1 \
    || die "Docker Compose v2 is missing ('docker compose'). See https://docs.docker.com/compose/install/"
note "Docker $(docker version -f '{{.Server.Version}}' 2>/dev/null), Compose $(docker compose version --short 2>/dev/null)"

# --- 2. .env and the data directory --------------------------------------------
step "Preparing .env and the data directory"

# The value of KEY in .env (the last one wins, as in compose), unquoted.
env_value() {
    [ -f .env ] || return 0
    sed -n "s/^[[:space:]]*\(export[[:space:]]\{1,\}\)\{0,1\}$1=//p" .env | tail -n 1 \
        | sed "s/^'\(.*\)'\$/\1/; s/^\"\(.*\)\"\$/\1/"
}
env_has() { [ -f .env ] && grep -Eq "^[[:space:]]*(export[[:space:]]+)?$1=" .env; }
# A setting as compose sees it: the shell's environment wins over .env.
setting() {
    local value=${!1:-}
    [ -n "$value" ] || value=$(env_value "$1")
    printf '%s' "$value"
}
# Append KEY=value to .env unless the key is there already or the value is empty.
env_add() {
    env_has "$1" && return 1
    [ -n "$2" ] || return 1
    [ ! -s .env ] || [ -z "$(tail -c 1 .env)" ] || echo >> .env
    printf '%s=%s\n' "$1" "$2" >> .env || die "cannot write to .env"
}
env_default() { if env_add "$1" "$2"; then note ".env: added $1=$2"; fi; }
env_secret()  { if env_add "$1" "$2"; then note ".env: added $1 (generated)"; fi; }

random_hex()    { od -An -tx1 -N"$1" /dev/urandom | tr -d ' \n'; }
random_base64() { head -c "$1" /dev/urandom | base64 | tr -d '\n'; }

host_tz() {
    if [ -n "${TZ:-}" ]; then
        printf '%s' "$TZ"
    elif [ -L /etc/localtime ]; then
        # macOS: /var/db/timezone/zoneinfo/<zone>, Linux: /usr/share/zoneinfo/<zone>
        readlink /etc/localtime | sed -n 's|.*/zoneinfo/||p'
    elif [ -f /etc/timezone ]; then
        head -n 1 /etc/timezone
    fi
}

# The database keeps the password it was created with, and stored
# credentials stay sealed with the keys of that time. A new .env next to an
# old database would lock the platform out of both. (Volume names follow
# LOOPFORGE_NAME, see docker-compose.yml.)
instance=$(setting LOOPFORGE_NAME)
instance=${instance:-loopforge}
if ! env_has LOOPFORGE_DB_PASSWORD && docker volume inspect "$instance-mysql" >/dev/null 2>&1; then
    die "the database volume $instance-mysql exists, but .env has no LOOPFORGE_DB_PASSWORD. Put back the .env it was created with (it also holds the keys of stored credentials). To start over with an empty database instead: docker volume rm $instance-mysql $instance-data"
fi
if [ ! -e .env ]; then
    (umask 077 && printf '# Settings for docker-compose.yml, see the README. Keep a copy with your backups.\n' > .env) \
        || die "cannot create .env in $here"
    note ".env: created (readable by you only)"
fi
env_secret LOOPFORGE_DB_PASSWORD "$(random_hex 24)"
env_secret LOOPFORGE_DB_ROOT_PASSWORD "$(random_hex 24)"
env_secret AGENTFLOW_SESSION_SECRET "$(random_hex 32)"
# AES-256 keys: Bot secrets (id:key, the id names the month it was made) and
# project credentials.
env_secret AGENTFLOW_CREDENTIAL_KEYS "k$(date +%Y%m):$(random_base64 32)"
env_secret AGENTFLOW_PROJECT_CREDENTIAL_KEY "$(random_base64 32)"
env_default LOOPFORGE_DATA_DIR "${LOOPFORGE_DATA_DIR:-$HOME/loopforge-data}"
env_default TZ "$(host_tz)"

data=$(setting LOOPFORGE_DATA_DIR)
case $data in
    /*) ;;
    *) die "LOOPFORGE_DATA_DIR in .env must be an absolute path, not '$data'" ;;
esac
# Created here, as this user: Docker would create a missing bind-mount source
# itself, owned by root.
mkdir -p "$data" || die "cannot create the data directory $data"
note "Data directory: $data"

# --- 3. Images -----------------------------------------------------------------
images=$(docker compose config --images 2>/dev/null)
[ -n "$images" ] || die "docker compose cannot read the configuration: run 'docker compose config' to see why"
platform_image=$(setting LOOPFORGE_IMAGE)
platform_image=${platform_image:-aigood/loopforge:latest}
if $build; then
    if $pull; then
        step "Pulling MySQL"
        docker compose pull mysql || note "The pull failed; carrying on with the local copy, if there is one."
    fi
    step "Building $platform_image from this checkout"
    docker compose build loopforge || die "the build failed"
elif ! $pull; then
    step "Using the local images (--no-pull)"
else
    step "Pulling $(printf '%s' "$images" | tr '\n' ' ')"
    if ! docker compose pull; then
        note "The pull failed; carrying on with the local copies, if they are there."
    fi
fi
for image in $images; do
    docker image inspect "$image" >/dev/null 2>&1 \
        || die "$image is not on this machine. Pull it (./deploy.sh) or build the platform here (./deploy.sh --build)"
done

# --- 4. Docker socket for the sandboxes --------------------------------------------
step "Finding the Docker socket for the sandboxes"
# Mount $1 into a throwaway container of the platform image and see whether
# the daemon behind it is this one: it has to know the container asking.
socket_works() {
    docker run --rm --pull=never --network none --entrypoint sh \
        --mount "type=bind,source=$1,target=/var/run/docker.sock" \
        "$platform_image" -c 'docker inspect "$(hostname)"' >/dev/null 2>&1
}
socket=$(setting LOOPFORGE_DOCKER_SOCKET)
if [ -n "$socket" ]; then
    if socket_works "$socket"; then
        note "LOOPFORGE_DOCKER_SOCKET=$socket works."
    else
        note "LOOPFORGE_DOCKER_SOCKET=$socket does not reach this Docker daemon"
        note "from a container. Sandboxes will fail until it does: fix or remove the line."
    fi
else
    endpoint=${DOCKER_HOST:-$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)}
    context_socket=""
    case $endpoint in
        unix://*) context_socket=${endpoint#unix://} ;;
    esac
    if socket_works /var/run/docker.sock; then
        note "/var/run/docker.sock works (the default)."
    elif [ -n "$context_socket" ] && [ "$context_socket" != /var/run/docker.sock ] \
        && socket_works "$context_socket"; then
        env_default LOOPFORGE_DOCKER_SOCKET "$context_socket"
    else
        note "Neither /var/run/docker.sock nor ${context_socket:-the docker context socket} reaches this"
        note "Docker daemon from a container. The platform runs, but LOOP runs and"
        note "conversations need sandboxes: set LOOPFORGE_DOCKER_SOCKET in .env to the"
        note "daemon's socket path, as the daemon sees it, and run ./deploy.sh again."
    fi
fi

# --- 5. Start ------------------------------------------------------------------
step "Starting MySQL and the platform"
if ! docker compose up -d; then
    docker compose logs --tail 30 mysql 2>&1 | sed 's/^/    | /'
    die "docker compose up failed (the end of the MySQL log is above; docker compose ps -a shows the state)"
fi
cid=$(docker compose ps -q loopforge 2>/dev/null | head -n 1)
[ -n "$cid" ] || die "the platform container is not there after 'docker compose up' (docker compose ps -a)"
name=$(docker inspect -f '{{.Name}}' "$cid" | sed 's|^/||')

# Ready: the platform answers and reaches MySQL (what the health check asks,
# without waiting for its next turn).
is_ready() {
    docker exec "$cid" curl -fsS -o /dev/null --max-time 4 'http://127.0.0.1:8080/api/health?ready=1' >/dev/null 2>&1
}
show_logs_and_die() {
    printf '\n'
    docker logs --tail 40 "$cid" 2>&1 | sed 's/^/    | /'
    die "$1 (the end of 'docker logs $name' is above)"
}
if is_ready; then
    note "The platform is ready."
else
    started=$(date +%s)
    printf '    Waiting for the platform '
    until is_ready; do
        [ "$(docker inspect -f '{{.State.Running}}' "$cid" 2>/dev/null)" = true ] \
            || show_logs_and_die "the container stopped"
        case $(docker exec "$cid" supervisorctl status loopforge 2>/dev/null) in
            *FATAL*) show_logs_and_die "the platform keeps exiting, supervisord gave up" ;;
        esac
        [ $(($(date +%s) - started)) -lt 420 ] \
            || show_logs_and_die "the platform was not ready within 7 minutes"
        printf '.'
        sleep 3
    done
    printf ' ready after %ss\n' $(($(date +%s) - started))
fi

# --- 6. Starter catalog ------------------------------------------------------------
step "Installing the schema extensions and the starter catalog"
started=$(date +%s)
seed=""
while :; do
    seed=$(docker exec "$cid" cat /run/loopforge/seed-status 2>/dev/null)
    case $seed in
        ok* | failed* | off*) break ;;
    esac
    if [ $(($(date +%s) - started)) -ge 960 ]; then
        seed="failed still ${seed:-not started} after 16 minutes"
        break
    fi
    sleep 2
done
seed_failed=false
case $seed in
    ok*) note "Done (${seed#ok })." ;;
    off*) note "Skipped (LOOPFORGE_SEED=0)." ;;
    *)
        seed_failed=true
        docker logs "$cid" 2>&1 | grep '^loopforge-seed:' | tail -n 20 | sed 's/^/    | /'
        note "It did not work: ${seed#failed }. The platform runs, but parts of the run"
        note "details and the starter LOOPs depend on it. Try again with:"
        note "  docker exec $name loopforge-seed --force"
        ;;
esac

# --- 7. Agent browser image ----------------------------------------------------------
if $browser; then
    step "Fetching the agent browser image"
    note "LOOP runs that use the browser start it next to their sandbox. Fetched once"
    note "(a 450 MB download), so the first such run does not wait (skip: --no-browser)."
    if out=$(docker exec "$cid" agentflow -browser-image 2>&1); then
        note "Ready: $(printf '%s\n' "$out" | tail -n 1)"
    else
        printf '%s\n' "$out" | tail -n 5 | sed 's/^/    | /'
        note "Not available right now; the first run that needs it tries again."
    fi
fi

# --- 8. Summary ------------------------------------------------------------------
step "LoopForge $(docker exec "$cid" printenv LOOPFORGE_RELEASE_VERSION 2>/dev/null) is running (container $name)"
binding=$(docker port "$cid" 8080/tcp 2>/dev/null | head -n 1)
port=${binding##*:}
lan_ip=""
case $(uname -s) in
    Darwin)
        iface=$(route -n get default 2>/dev/null | awk '/interface:/{print $2}')
        [ -z "$iface" ] || lan_ip=$(ipconfig getifaddr "$iface" 2>/dev/null)
        ;;
    *)
        lan_ip=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n 1)
        ;;
esac
if [ -n "$port" ]; then
    note "Open on this machine:   http://localhost:$port"
    case $binding in
        127.0.0.1:* | "[::1]:"*) ;;
        *) [ -z "$lan_ip" ] || note "From another device:    http://$lan_ip:$port  (plain HTTP: a trusted network only)" ;;
    esac
fi
case $(docker exec "$cid" curl -fsS --max-time 5 http://127.0.0.1:8080/api/auth/setup 2>/dev/null) in
    *'"needsSetup":true'*)
        echo
        note "No account exists yet. The first account created becomes the administrator,"
        note "so create yours now, before anyone else can reach the address."
        ;;
esac
echo
note "After signing in, the guide on the home page walks through adding a model"
note "key, connecting a repository and choosing a LOOP."
note "Logs: docker compose logs -f loopforge    Check everything: ./smoke-test.sh"
! $seed_failed || exit 1
