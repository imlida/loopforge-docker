#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# End-to-end test with upstream's own API tests: LOOP runs with script nodes,
# approval gates, retries, pauses, cancellation, child LOOPs and parallel
# branches, every run in a Docker sandbox of this image (the built-in
# generic-docker sandbox). No model key is needed.
#
#   ./e2e-test.sh [test file...]
#
# Test files are relative to upstream's e2e/ directory; the default is
# api/00-smoke.test.mjs api/10-catalog.test.mjs api/30-runs.test.mjs.
# Add api/56-sandbox-preview.test.mjs with LOOPFORGE_E2E_DOCKER=1 for a
# sandbox with its own Dockerfile (built on the Docker host).
#
# FOR A NEW, EMPTY TEST INSTALLATION ONLY. The tests sign up the first
# account, which becomes the administrator (its password is random and not
# kept), create an API token, an e2e project, LOOPs and runs. On an
# installation that has an account already, the script refuses to start.
#
# The tests are fetched from Tencent/LoopForge (LOOPFORGE_REPO overrides) at
# the commit the image was built from, and run in a throwaway container of
# the image on the sandbox network: the host needs nothing but Docker.
#
# Written for bash 3.2, which is what macOS ships.
# ---------------------------------------------------------------------------
set -u

usage() { sed -n '2,/^# ----.*$/{/^# ---/d;s/^# \{0,1\}//;p;}' "$0"; }
die() { printf 'e2e-test: %s\n' "$*" >&2; exit 2; }

case ${1:-} in
    -h | --help) usage; exit 0 ;;
esac
tests=${*:-api/00-smoke.test.mjs api/10-catalog.test.mjs api/30-runs.test.mjs}

if [ -e /.dockerenv ] && [ -x /usr/local/bin/loopforge-start ]; then
    die "this is the inside of a LoopForge container. Run it on the Docker host."
fi
command -v docker >/dev/null 2>&1 || die "docker is not installed"

here=$(cd "$(dirname "$0")" && pwd)
container=$(cd "$here" && docker compose ps -q loopforge 2>/dev/null | head -n 1)
container=${container:-loopforge}
[ "$(docker inspect -f '{{.State.Running}}' "$container" 2>/dev/null)" = true ] \
    || die "the LoopForge container is not running (./deploy.sh starts it)"

in_c() { docker exec "$container" "$@"; }
setup=$(in_c curl -fsS --max-time 10 http://127.0.0.1:8080/api/auth/setup 2>&1) \
    || die "the platform does not answer: $setup"
case $setup in
    *'"needsSetup":true'*) ;;
    *) die "this installation has accounts already. The tests create the administrator, so they only run on a new, empty test installation." ;;
esac

network=$(in_c printenv AGENTFLOW_DOCKER_NETWORK)
base=$(in_c printenv AGENTFLOW_PLATFORM_MCP_URL)
commit=$(in_c cat /app/loopforge-commit)
image=$(docker inspect -f '{{.Image}}' "$container")
[ -n "$network" ] && [ -n "$base" ] && [ -n "$commit" ] \
    || die "cannot read AGENTFLOW_DOCKER_NETWORK, AGENTFLOW_PLATFORM_MCP_URL or the commit from the container"

printf 'LoopForge %s at %s, tests: %s\n' "$(printf '%s' "$commit" | cut -c1-12)" "$base" "$tests"
# Everything below runs in the throwaway container. The password and the
# token never leave it.
docker run --rm --network "$network" --entrypoint bash \
    -e BASE="$base" -e COMMIT="$commit" -e TESTS="$tests" \
    -e REPO="${LOOPFORGE_REPO:-https://github.com/Tencent/LoopForge.git}" \
    -e AGENTFLOW_E2E_BASE="$base" \
    -e AGENTFLOW_E2E_SANDBOX=generic-docker \
    -e AGENTFLOW_E2E_MODEL=0 \
    -e AGENTFLOW_E2E_DOCKER="${LOOPFORGE_E2E_DOCKER:-0}" \
    "$image" -euo pipefail -c '
        cd /tmp
        echo "Fetching upstream e2e/ at $COMMIT"
        git init -q src && cd src
        git remote add origin "$REPO"
        git sparse-checkout set e2e
        git fetch -q --depth 1 --filter=blob:none origin "$COMMIT"
        git checkout -q FETCH_HEAD
        cd e2e

        password=$(od -An -tx1 -N24 /dev/urandom | tr -d " \n")
        status=$(curl -sS -o /tmp/register.json -w "%{http_code}" -X POST "$BASE/api/auth/register" \
            -H "Origin: $BASE" -H "Content-Type: application/json" \
            --data "{\"login\":\"admin\",\"password\":\"$password\"}")
        [ "$status" = 200 ] || { echo "sign-up failed: HTTP $status $(cat /tmp/register.json)" >&2; exit 1; }
        LOOPFORGE_TEST_PASSWORD=$password AGENTFLOW_E2E_TOKEN_FILE=/tmp/token node setup-auth.mjs
        AGENTFLOW_E2E_TOKEN_FILE=/tmp/token node --test --test-concurrency=1 --test-reporter=spec $TESTS
    '
