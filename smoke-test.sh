#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Smoke test for a running LoopForge installation. Run it on the Docker host.
#
#   ./smoke-test.sh [--full] [container]
#
# Without options it changes nothing, so it is safe on a live installation:
# is the platform up and ready, did the starter catalog install, is MySQL
# set up the way the platform expects, and can the platform start sandboxes
# on the host's Docker that see the same workspace files and reach the
# platform back. For the last two it starts short-lived containers of the
# platform image (with --rm), as the platform does for every LOOP run.
#
#   --full   also prove that the installation recovers: kill the platform
#            process, restart the container, then kill it outright. This
#            interrupts running LOOP runs and conversations; use it on test
#            instances and in CI, not on a live installation.
#
# The container defaults to the compose service next to this script, then to
# `loopforge`. Exit status is 0 when nothing failed; a "skip" is a check that
# does not apply to this setup.
#
# Written for bash 3.2, which is what macOS ships.
# ---------------------------------------------------------------------------
set -u

full=false
container=""

usage() { sed -n '2,/^# ----.*$/{/^# ---/d;s/^# \{0,1\}//;p;}' "$0"; }

while [ $# -gt 0 ]; do
    case $1 in
        --full) full=true ;;
        -h | --help) usage; exit 0 ;;
        -*) echo "smoke-test: unknown option $1 (see --help)" >&2; exit 2 ;;
        *) container=$1 ;;
    esac
    shift
done

if [ -e /.dockerenv ] && [ -x /usr/local/bin/loopforge-start ]; then
    echo "smoke-test: this is the inside of a LoopForge container. Run it on the Docker host." >&2
    exit 2
fi
command -v docker >/dev/null 2>&1 || { echo "smoke-test: docker is not installed" >&2; exit 2; }

here=$(cd "$(dirname "$0")" && pwd)
if [ -z "$container" ] && [ -f "$here/docker-compose.yml" ]; then
    container=$(cd "$here" && docker compose ps -q loopforge 2>/dev/null | head -n 1)
fi
container=${container:-loopforge}

passed=0 failed=0 skipped=0
ok()      { passed=$((passed + 1));   printf '  ok    %s\n' "$*"; }
bad()     { failed=$((failed + 1));   printf '  FAIL  %s\n' "$*"; }
skip()    { skipped=$((skipped + 1)); printf '  skip  %s\n' "$*"; }
section() { printf '\n%s\n' "$*"; }
detail()  { sed 's/^/          /' | tail -n 12; }

in_c() { docker exec "$container" "$@"; }
sql()  { in_c loopforge-mysql --batch --skip-column-names -e "$1"; }

# check <description> <command...>: ok when the command succeeds; on failure
# the end of its output is shown.
check() {
    local desc=$1 out
    shift
    if out=$("$@" 2>&1); then
        ok "$desc"
    else
        bad "$desc"
        [ -z "$out" ] || printf '%s\n' "$out" | detail
    fi
}

# version <name> <command...>: like check, with the first output line shown.
version() {
    local name=$1 out
    shift
    if out=$("$@" 2>&1); then
        ok "$name: $(printf '%s\n' "$out" | head -n 1)"
    else
        bad "$name does not run"
        printf '%s\n' "$out" | detail
    fi
}

# retry <seconds> <command...>: run until it succeeds or the time is up.
retry() {
    local deadline=$(($(date +%s) + $1))
    shift
    until "$@" >/dev/null 2>&1; do
        [ "$(date +%s)" -lt "$deadline" ] || return 1
        sleep 1
    done
}

is_ready() { in_c curl -fsS -o /dev/null --max-time 4 'http://127.0.0.1:8080/api/health?ready=1'; }
program_state() { in_c supervisorctl status "$1" 2>/dev/null | awk '{print $2}'; }
# RUNNING within 30 seconds. A program is STARTING for its first 5 seconds
# (startsecs) and in BACKOFF between attempts, and right after a restart
# supervisord does not answer yet; any other state is final.
program_runs() {
    local deadline=$(($(date +%s) + 30))
    while :; do
        case $(program_state "$1") in
            RUNNING) return 0 ;;
            STARTING | BACKOFF | "") ;;
            *) return 1 ;;
        esac
        [ "$(date +%s)" -lt "$deadline" ] || return 1
        sleep 1
    done
}
# The outcome of loopforge-seed (see loopforge-seed.sh), once it has one.
seed_status() {
    local deadline=$(($(date +%s) + $1)) status
    while :; do
        status=$(in_c cat /run/loopforge/seed-status 2>/dev/null)
        case $status in
            ok* | failed* | off*) break ;;
        esac
        [ "$(date +%s)" -lt "$deadline" ] || break
        sleep 2
    done
    printf '%s' "${status:-not started}"
}

# ---------------------------------------------------------------------------
running=$(docker inspect -f '{{.State.Running}}' "$container" 2>/dev/null)
if [ "$running" != true ]; then
    echo "smoke-test: container '$container' is not running (docker ps -a)" >&2
    exit 1
fi
name=$(docker inspect -f '{{.Name}}' "$container" | sed 's|^/||')
container_id=$(docker inspect -f '{{.Id}}' "$container")
platform_image_id=$(docker inspect -f '{{.Image}}' "$container")

printf 'Container %s\n' "$name"
printf 'Image     %s (%s)\n' "$(docker inspect -f '{{.Config.Image}}' "$container")" \
    "$(printf '%s' "$platform_image_id" | sed 's/^sha256://' | cut -c1-12)"
printf 'LoopForge %s (%s)\n' "$(in_c printenv LOOPFORGE_RELEASE_VERSION 2>/dev/null)" \
    "$(in_c cut -c1-12 /app/loopforge-commit 2>/dev/null)"

# Settings as the platform sees them (docker exec gets the container's env).
data=$(in_c printenv LOOPFORGE_DATA_DIR 2>/dev/null)
data=${data%/}
sandbox_image=$(in_c printenv AGENTFLOW_ISOLATED_IMAGE 2>/dev/null)
sandbox_image=${sandbox_image:-$(docker inspect -f '{{.Config.Image}}' "$container")}
network=$(in_c printenv AGENTFLOW_DOCKER_NETWORK 2>/dev/null)
mcp_url=$(in_c printenv AGENTFLOW_PLATFORM_MCP_URL 2>/dev/null)

platform_checks() {
    if retry "${1:-120}" is_ready; then
        ok "platform is ready (answers and reaches MySQL)"
    else
        bad "platform was not ready within ${1:-120}s"
        docker logs --tail 20 "$container" 2>&1 | detail
    fi
    if program_runs loopforge; then
        ok "supervisord runs loopforge"
    else
        bad "supervisord does not run loopforge"
        in_c supervisorctl status loopforge 2>&1 | detail
    fi
    case $(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$container") in
        healthy) ok "Docker reports the container healthy" ;;
        starting) skip "Docker health (its first check is still to come)" ;;
        none) skip "Docker health (no health check; docker-compose.yml defines one)" ;;
        *)
            bad "Docker reports the container unhealthy"
            docker inspect -f '{{range .State.Health.Log}}{{.Output}}{{end}}' "$container" 2>&1 | detail
            ;;
    esac
}

seed_check() {
    local status
    status=$(seed_status "${1:-120}")
    case $status in
        ok*) ok "schema extensions and starter catalog: ${status#ok }" ;;
        off*) skip "starter catalog (LOOPFORGE_SEED=0)" ;;
        *)
            bad "schema extensions and starter catalog: ${status#failed }"
            docker logs "$container" 2>&1 | grep '^loopforge-seed:' | detail
            ;;
    esac
}

# ---------------------------------------------------------------------------
section "Platform"
platform_checks 120
seed_check 120
host_port=$(docker port "$container" 8080/tcp 2>/dev/null | head -n 1 | sed 's/.*://')
if [ -z "$host_port" ]; then
    skip "published port (8080 is not published)"
elif ! command -v curl >/dev/null 2>&1; then
    skip "published port $host_port (no curl on this host)"
else
    check "web UI and API answer on the host at 127.0.0.1:$host_port" sh -c "
        curl -fsS --max-time 10 http://127.0.0.1:$host_port/ | grep -qi '<html' &&
        curl -fsS -o /dev/null --max-time 10 'http://127.0.0.1:$host_port/api/health?ready=1'"
fi

section "Database"
version "MySQL" sql 'SELECT CONCAT(VERSION(), " at ", @@hostname)'
out=$(sql 'SELECT @@character_set_server, @@collation_server' 2>&1)
case $out in
    "utf8mb4	utf8mb4_unicode_ci") ok "server character set utf8mb4 / utf8mb4_unicode_ci" ;;
    *) bad "server character set: $out (expected utf8mb4 / utf8mb4_unicode_ci)" ;;
esac
# The platform stores and reads DATETIME as UTC (loc=UTC in its DSN); MySQL's
# own clock, used by NOW() and column defaults, has to agree.
out=$(sql 'SELECT TIMESTAMPDIFF(MINUTE, UTC_TIMESTAMP(), NOW())' 2>&1)
if [ "$out" = 0 ]; then
    ok "MySQL's clock is UTC, as the platform expects"
else
    bad "MySQL's clock is $out minutes off UTC: do not give the mysql service a TZ"
fi
# The seeds are UTF-8 Chinese. Sent through a latin1 connection they come out
# double-encoded: 通 (E9 80 9A) becomes é€š, whose first byte pair is C3 A9.
if [ "$(sql 'SELECT COUNT(*) FROM generic_templates' 2>/dev/null)" -gt 0 ] 2>/dev/null; then
    names=$(sql 'SELECT name FROM generic_templates' 2>&1)
    if printf '%s' "$names" | LC_ALL=C grep -q "$(printf '\303[\244-\251]')"; then
        bad "starter LOOP names are double-encoded (latin1 mojibake)"
        printf '%s\n' "$names" | head -n 3 | detail
    elif printf '%s' "$names" | LC_ALL=C grep -q "$(printf '[\344-\351][\200-\277][\200-\277]')"; then
        ok "starter LOOPs are there, Chinese names stored as UTF-8"
    else
        skip "UTF-8 check (the starter LOOP names have no Chinese text)"
    fi
elif [ "$(in_c cat /run/loopforge/seed-status 2>/dev/null)" = off ]; then
    skip "starter LOOPs (LOOPFORGE_SEED=0)"
else
    bad "no starter LOOPs in generic_templates"
fi

section "Sandboxes on the host's Docker"
sandbox_checks() {
    local out mount probe
    if ! out=$(in_c docker version --format '{{.Server.Version}}' 2>&1); then
        bad "the platform cannot reach Docker through /var/run/docker.sock"
        printf '%s\n' "$out" | detail
        return
    fi
    if in_c docker inspect "$container_id" >/dev/null 2>&1; then
        ok "the platform reaches Docker $out, the daemon that runs this container"
    else
        bad "the socket in the container leads to another Docker daemon (set LOOPFORGE_DOCKER_SOCKET, see deploy.sh)"
        return
    fi
    mount=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "'"$data"'"}}{{.Type}} {{.Source}}{{end}}{{end}}' "$container")
    if [ -n "$data" ] && [ "$mount" = "bind $data" ]; then
        ok "LOOPFORGE_DATA_DIR $data is a bind mount of the same host path"
    else
        bad "LOOPFORGE_DATA_DIR ${data:-(unset)} is not a bind mount of the same host path (${mount:-not mounted})"
    fi
    if ! docker image inspect "$sandbox_image" >/dev/null 2>&1; then
        bad "sandbox image $sandbox_image is not on the Docker host"
        return
    elif [ "$(docker image inspect -f '{{.Id}}' "$sandbox_image")" = "$platform_image_id" ]; then
        ok "sandbox image $sandbox_image is the image the platform runs"
    else
        skip "sandbox image $sandbox_image is not the image the platform runs (newer pull? ./deploy.sh)"
    fi
    if [ -z "$network" ]; then
        bad "AGENTFLOW_DOCKER_NETWORK is not set: sandboxes cannot reach the platform"
        return
    elif docker inspect -f '{{range $n, $_ := .NetworkSettings.Networks}}{{$n}} {{end}}' "$container" \
        | grep -qw -- "$network"; then
        ok "the platform is on the sandbox network $network"
    else
        bad "the platform is not on the sandbox network $network"
        return
    fi
    # What a LOOP run does: a container of the sandbox image, started through
    # the platform's socket, on the sandbox network, with a workspace bind.
    # It writes a file the platform must see and calls the platform back.
    probe=".smoke-test-$$"
    if out=$(in_c docker run --rm --pull=never --network "$network" --entrypoint sh \
        -v "$data/workspaces:$data/workspaces" "$sandbox_image" -c "
            touch '$data/workspaces/$probe' &&
            curl -fsS -o /dev/null --max-time 10 '${mcp_url:-http://loopforge:8080}/api/health'" 2>&1) \
        && in_c test -e "$data/workspaces/$probe"; then
        ok "a sandbox container shares the workspace files and reaches ${mcp_url:-the platform}"
    else
        bad "a sandbox container does not share the workspace files or cannot reach ${mcp_url:-the platform}"
        printf '%s\n' "$out" | detail
    fi
    in_c rm -f "$data/workspaces/$probe" >/dev/null 2>&1
    # Upstream's own contract for the image as a sandbox: every tool its LOOPs
    # use, compilers that work, no bundled Claude Code. Shipped in the image.
    local test_script
    test_script=$(in_c cat /app/share/loopforge/tests/test-runtime-image.sh 2>/dev/null)
    if [ -z "$test_script" ]; then
        skip "upstream's sandbox runtime checks (not in this image)"
    elif out=$(printf '%s\n' "$test_script" | bash -s -- "$sandbox_image" 2>&1); then
        ok "upstream's sandbox runtime checks pass (test-runtime-image.sh)"
    else
        bad "upstream's sandbox runtime checks fail (test-runtime-image.sh)"
        printf '%s\n' "$out" | detail
    fi
}
sandbox_checks

section "Command line tools"
version "agentflow" in_c sh -c 'test -x /app/bin/agentflow && echo "/app/bin/agentflow ($(du -h /app/bin/agentflow | cut -f1))"'
check "runner and gate binaries for linux and darwin, amd64 and arm64" in_c sh -c '
    for os in linux darwin; do for arch in amd64 arm64; do
        test -x /app/bin/agentflow-runner-$os-$arch && test -x /app/bin/agentflow-gate-mcp-$os-$arch || exit 1
    done; done'
version "codex" in_c codex --version
if in_c sh -c 'command -v codebuddy' >/dev/null 2>&1; then
    version "codebuddy" in_c codebuddy --version
else
    skip "codebuddy (built without it: CODEBUDDY_PACKAGE=)"
fi
version "dsh" in_c dsh --version
version "wecom-cli" in_c wecom-cli --version
version "node" in_c node --version
version "git" in_c git --version
version "gh" in_c gh --version
version "python3" in_c python3 --version
version "bundled python (for sandbox images without one)" in_c /app/python/bin/python3 --version
version "docker cli" in_c docker --version
version "mysql client" in_c mysql --version

section "Agent browser"
browser_image=$(in_c sh -c 'printf %s "${AGENTFLOW_BROWSER_IMAGE:-$LOOPFORGE_BROWSER_RELEASE_IMAGE}"' 2>/dev/null)
if [ -z "$browser_image" ]; then
    skip "browser image (built on the Docker host when a run first needs it)"
elif docker image inspect "$browser_image" >/dev/null 2>&1; then
    ok "browser image $browser_image is on the Docker host"
else
    skip "browser image $browser_image (fetched when a run first needs it, or by ./deploy.sh)"
fi

# ---------------------------------------------------------------------------
if $full; then
    section "Recovery: kill the platform process"
    old_pid=$(in_c supervisorctl pid loopforge 2>/dev/null)
    in_c kill -9 "$old_pid" >/dev/null 2>&1
    respawned() {
        local pid
        pid=$(in_c supervisorctl pid loopforge 2>/dev/null)
        [ -n "$pid" ] && [ "$pid" != 0 ] && [ "$pid" != "$old_pid" ] && is_ready
    }
    if retry 60 respawned; then
        ok "supervisord restarted the platform (pid $old_pid -> $(in_c supervisorctl pid loopforge 2>/dev/null))"
    else
        bad "the platform did not come back within 60s"
        in_c supervisorctl status 2>&1 | detail
    fi

    section "Recovery: docker restart"
    check "docker restart (the platform drains first)" docker restart -t 90 "$container"
    platform_checks 120
    # Same image, same database: nothing to install again.
    status=$(seed_status 120)
    case $status in
        "ok up to date") ok "the restart did not replay the starter catalog" ;;
        off*) skip "starter catalog (LOOPFORGE_SEED=0)" ;;
        *) bad "after the restart the starter catalog says: $status" ;;
    esac

    section "Recovery: SIGKILL the container, then start it"
    # No clean shutdown: supervisord leaves its pid file and socket behind.
    check "docker kill" docker kill "$container"
    check "docker start" docker start "$container"
    platform_checks 120
    seed_check 120
    sandbox_checks
fi

printf '\n%d passed, %d failed, %d skipped\n' "$passed" "$failed" "$skipped"
[ "$failed" -eq 0 ]
