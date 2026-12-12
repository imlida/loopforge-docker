#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Stand-in for upstream's scripts/docker-access.sh, installed next to the two
# upstream scripts the image runs unmodified (install-schema-extensions.sh and
# install-observability-schema.sh, see loopforge-seed).
#
# Upstream runs them on the Docker host, where they reach the database through
# the Compose service:
#   docker_access compose exec -T mysql sh -c 'MYSQL_PWD="$MYSQL_PASSWORD" mysql -u loopforge loopforge'
# In the image they run inside the platform container instead, so the same
# shell command runs right here. Its `mysql` is seed/mysql, which connects to
# the database in AGENTFLOW_MYSQL_DSN. Anything else is refused; the
# Dockerfile also checks at build time that nothing else is used.
# ---------------------------------------------------------------------------

docker_access() {
  if [ "$#" -eq 7 ] && [ "$1 $2 $3 $4 $5 $6" = "compose exec -T mysql sh -c" ]; then
    PATH="/usr/local/lib/loopforge/mysql-shim:$PATH" sh -c "$7"
    return
  fi
  printf 'docker-access shim: cannot run "docker %s" inside the container\n' "$*" >&2
  return 1
}

docker_access_fail() {
  printf '\n✗ %s\n' "$1" >&2
  exit 1
}
