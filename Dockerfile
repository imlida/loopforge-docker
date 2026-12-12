# syntax=docker/dockerfile:1

# ---------------------------------------------------------------------------
# LoopForge platform (https://github.com/Tencent/LoopForge), built from source
# at a pinned release and run under supervisord.
#
# Build:
#   docker build -t aigood/loopforge .
#   docker build --build-arg LOOPFORGE_REF=<branch or commit> \
#       --build-arg LOOPFORGE_BROWSER_RELEASE_IMAGE= -t loopforge:try .
#
# Run: docker-compose.yml (or ./deploy.sh, which writes .env first). The
# platform needs MySQL 8.4 and the host's Docker socket; see the README.
#
# Multi-arch: builds natively on amd64 and arm64 (Apple Silicon / OrbStack).
#
# What is upstream and what is ours
#   Stages `chatbot` and `build` and the first half of `runtime` reproduce the
#   upstream Dockerfile of the pinned release, line for line where possible.
#   The image doubles as LoopForge's default sandbox image
#   (AGENTFLOW_ISOLATED_IMAGE): every LOOP run and conversation workspace is a
#   container started from it with `--entrypoint sh`. Hence three rules for
#   everything this repository adds:
#     - no ENV for the platform (it would leak into every sandbox); its
#       settings live in docker-compose.yml and loopforge-start,
#     - no VOLUME (every sandbox would get anonymous volumes),
#     - no HEALTHCHECK (it would run inside every sandbox as a docker exec,
#       which LoopForge counts as activity); compose defines it instead.
#
# Upstream drift guard
#   UPSTREAM_*_SHA256 are the sha256 of the upstream files this repository
#   reproduces, at the pinned release: Dockerfile (the image), compose.yaml
#   (the services, their settings, the pre-start migrations; its own
#   `loopforge:X.Y.Z` pins masked) and start.sh (what an upgrade runs). When a
#   version bump changes one of them, the build stops and says so: read
#   upstream's diff, port what applies here, then record the new sum. Pass an
#   empty value to skip a check.
#
# Layer order, from rarely to often changed:
#   1. upstream's runtime packages and CLIs, then our system packages
#   2. LoopForge itself: binaries, migrations, seed scripts (each version bump)
#   3. this repository's scripts and config, a few kB in total
# ---------------------------------------------------------------------------

ARG LOOPFORGE_VERSION=0.4.5
ARG LOOPFORGE_REPO=https://github.com/Tencent/LoopForge.git
ARG LOOPFORGE_REF=v${LOOPFORGE_VERSION}

# --- Source of the pinned release ------------------------------------------
# BuildKit resolves the ref to a commit, so the cache follows the code. The
# .git directory is kept for the commit stamp and the commit date.
FROM scratch AS source
ARG LOOPFORGE_REPO
ARG LOOPFORGE_REF
ADD --keep-git-dir=true ${LOOPFORGE_REPO}#${LOOPFORGE_REF} /

# --- Upstream: web chat bundle ----------------------------------------------
FROM --platform=$BUILDPLATFORM node:22-bookworm-slim AS chatbot
WORKDIR /src
COPY --from=source /chatbot/package.json /chatbot/package-lock.json chatbot/
RUN --mount=type=cache,target=/root/.npm npm --prefix chatbot ci --include=dev --no-audit --no-fund
COPY --from=source /chatbot/ chatbot/
COPY --from=source /web/app/ web/app/
RUN npm --prefix chatbot run build && test -f web/native-chat/index.html

# --- Upstream: Go binaries (cross-compiled for TARGETARCH) ------------------
FROM --platform=$BUILDPLATFORM golang:1.26.11-bookworm AS build
ARG TARGETOS
ARG TARGETARCH
WORKDIR /src
# Empty lets build-binaries.sh size parallelism from the builder's CPUs and memory.
ARG LOOPFORGE_BUILD_JOBS=
ENV LOOPFORGE_BUILD_JOBS=${LOOPFORGE_BUILD_JOBS}
COPY --from=source /go.mod /go.sum ./
RUN --mount=type=cache,target=/go/pkg/mod go mod download
# Upstream's .dockerignore keeps .git and the retired `local/` edition out.
COPY --from=source --exclude=.git --exclude=local / .

ARG UPSTREAM_DOCKERFILE_SHA256=98ff7a2d9ff0df568d19dcece4b682930b8ed098dbec24dc2d4706442c1bd068
ARG UPSTREAM_COMPOSE_SHA256=3453b122f7ee1402dadf3b8d6e23ff29b19087f923481491ba33314d43cf3277
ARG UPSTREAM_START_SHA256=2c54104057163a90659d07d24725e6763b6b799ef52c416e1799159985885a03
RUN check() { \
      [ -n "$2" ] || return 0; \
      sum=$(sed -E 's#(/loopforge:)[0-9][0-9A-Za-z.+-]*#\1PIN#g' "$1" | sha256sum | cut -d' ' -f1); \
      [ "$sum" = "$2" ] && return 0; \
      echo "Upstream $1 is not the one this Dockerfile was written against" >&2; \
      echo "(sha256 $sum, expected $2). Port upstream's changes, then update" >&2; \
      echo "the matching UPSTREAM_*_SHA256 build arg." >&2; \
      return 1; \
    } \
 && check Dockerfile "$UPSTREAM_DOCKERFILE_SHA256" \
 && check compose.yaml "$UPSTREAM_COMPOSE_SHA256" \
 && check start.sh "$UPSTREAM_START_SHA256"

# Helpers do not embed the web UI, so they compile while the chatbot stage builds.
RUN --mount=type=cache,target=/go/pkg/mod --mount=type=cache,target=/root/.cache/go-build \
    GOOS=${TARGETOS} GOARCH=${TARGETARCH} bash scripts/build-binaries.sh --helpers /out
COPY --from=chatbot /src/web/native-chat/ web/native-chat/
RUN --mount=type=cache,target=/go/pkg/mod --mount=type=cache,target=/root/.cache/go-build \
    GOOS=${TARGETOS} GOARCH=${TARGETARCH} bash scripts/build-binaries.sh --platform /out

# --- Release metadata and the database files the container applies itself ---
# /meta becomes /app: the commit stamp (upstream's script), the commit date
# (stable per release, unlike a build timestamp, so a cached rebuild keeps its
# digest) and share/loopforge, what loopforge-seed and loopforge-server run:
#   - migrations/ and the two upstream scripts that install the schema
#     extensions and the starter catalog, unmodified,
#   - pre-start-migrations: what upstream's compose runs before the platform
#     starts (its artifact-migration service), read from compose.yaml,
#   - tests/test-runtime-image.sh: upstream's check that the image still has
#     every tool its sandboxes rely on (smoke-test.sh and CI run it).
# The greps stop the build if upstream's scripts start calling Docker in a way
# the shim (seed/docker-access.sh) does not translate.
FROM --platform=$BUILDPLATFORM golang:1.26.11-bookworm AS meta
ARG LOOPFORGE_COMMIT=
RUN --mount=type=bind,from=source,target=/ctx \
    mkdir -p /meta/share/loopforge/scripts \
 && LOOPFORGE_COMMIT="$LOOPFORGE_COMMIT" sh /ctx/scripts/image-commit.sh /ctx /meta/loopforge-commit \
 && test -s /meta/loopforge-commit \
 && git -C /ctx log -1 --format=%cs > /meta/loopforge-build-date \
 && grep -Eqx '[0-9]{4}-[0-9]{2}-[0-9]{2}' /meta/loopforge-build-date \
 && cp -R /ctx/migrations /meta/share/loopforge/ \
 && cp /ctx/scripts/install-schema-extensions.sh /ctx/scripts/install-observability-schema.sh \
       /meta/share/loopforge/scripts/ \
 && mkdir -p /meta/share/loopforge/tests \
 && cp /ctx/scripts/test-runtime-image.sh /meta/share/loopforge/tests/ \
 && ! grep -h 'docker_access' /meta/share/loopforge/scripts/*.sh \
      | grep -v '^ *#' | grep -v "docker_access compose exec -T mysql sh -c '" \
      | grep -v '^source ' \
 && sed -n 's#.*< */\(migrations/[0-9A-Za-z_.-]*\.sql\).*#\1#p' /ctx/compose.yaml \
      > /meta/share/loopforge/pre-start-migrations \
 && test -s /meta/share/loopforge/pre-start-migrations \
 && (cd /meta/share/loopforge && xargs ls -l < pre-start-migrations) \
 && echo "LoopForge $(cat /meta/loopforge-commit) from $(cat /meta/loopforge-build-date)"

# --- Runtime -----------------------------------------------------------------
FROM node:22-bookworm AS runtime

# pipefail: without it `curl ... | sh` succeeds when curl fails.
SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# Upstream: tools of the default sandbox and the bundled agent CLIs.
ARG CODEBUDDY_PACKAGE=@tencent-ai/codebuddy-code@2.167.0
RUN --mount=type=cache,target=/root/.npm apt-get update && apt-get install -y --no-install-recommends ca-certificates gh git openssh-client bash curl python3 ripgrep \
 && rm -rf /var/lib/apt/lists/* \
 && npm install -g @openai/codex@0.162.1 @deepseek-ai/dsh@0.2.2-rc.1 @wecom/cli@1.3.4 \
 && wecom-cli --version \
 && if [ -n "$CODEBUDDY_PACKAGE" ]; then npm install -g "$CODEBUDDY_PACKAGE"; fi

# Upstream: a relocatable Python that sandboxes of images without python3
# mount for the native CLI hooks.
ARG TARGETARCH
ARG PYTHON_STANDALONE=20261110/cpython-3.12.16+20261110
ARG PYTHON_STANDALONE_SHA256_AMD64=6a9e62dad033790aef722dbd370e0ce76ce17b73627ba3ae679f537049350b39
ARG PYTHON_STANDALONE_SHA256_ARM64=b6a41defec4975d94b4ff1950236e7383e5c02ba40ea48c9ec33c66087a35aab
RUN case "${TARGETARCH:-amd64}" in \
      amd64) arch=x86_64 sum="${PYTHON_STANDALONE_SHA256_AMD64}" ;; \
      arm64) arch=aarch64 sum="${PYTHON_STANDALONE_SHA256_ARM64}" ;; \
      *) echo "unsupported arch ${TARGETARCH}" >&2; exit 1 ;; \
    esac \
 && curl -fsSL -o /tmp/python.tar.gz "https://github.com/astral-sh/python-build-standalone/releases/download/${PYTHON_STANDALONE}-${arch}-unknown-linux-gnu-install_only_stripped.tar.gz" \
 && echo "${sum}  /tmp/python.tar.gz" | sha256sum -c - \
 && mkdir -p /app \
 && tar -xzf /tmp/python.tar.gz -C /app \
 && rm -f /tmp/python.tar.gz \
 && rm -rf /app/python/share/terminfo \
 && /app/python/bin/python3 -c 'import json,urllib.request,ctypes'

# Upstream: the Docker CLI the platform drives the host's daemon with.
COPY --from=docker:27-cli /usr/local/bin/docker /usr/local/bin/docker
COPY --from=docker:27-cli /usr/local/libexec/docker/cli-plugins/docker-buildx /usr/local/libexec/docker/cli-plugins/docker-buildx

# Ours: process supervision and a MySQL client.
#   tini              PID 1: reaps zombies, forwards signals to supervisord.
#   supervisor        keeps the platform running, runs the one-shot seeding.
#   default-mysql-client  (MariaDB's client on bookworm) applies upstream's
#                     migrations and seeds from inside the container, which
#                     upstream does from the host with `docker compose exec`.
RUN apt-get update \
 && apt-get install -y --no-install-recommends tini supervisor default-mysql-client \
 && rm -rf /var/lib/apt/lists/* \
 && tini --version && supervisord --version && mysql --version

# Upstream: LoopForge itself.
WORKDIR /app
COPY --from=build /out/ /app/bin/
COPY --from=source /LICENSE /THIRD_PARTY_NOTICES.md /app/
COPY --from=source /third_party/go/ /app/third_party/go/
COPY --from=meta /meta/ /app/
ENV PATH="/app/bin:${PATH}"

# Upstream's release metadata, set the way upstream's release workflow sets
# it. The platform shows the version and build date in the profile menu and
# checks GitHub for newer releases (see the README). LOOPFORGE_BUILD_DATE is
# not an ENV here: loopforge-start reads it from /app/loopforge-build-date,
# the pinned commit's date.
# LOOPFORGE_BROWSER_RELEASE_IMAGE is the agent browser sidecar (Chromium +
# Playwright MCP) that upstream publishes with each release, built from the
# same browser_assets that are compiled into agentflow; the platform pulls it
# on first use. Empty makes the platform build it on the Docker host from
# those assets instead, which is what a build of another LOOPFORGE_REF needs.
ARG LOOPFORGE_VERSION
ARG LOOPFORGE_RELEASE_VERSION=v${LOOPFORGE_VERSION}
ARG LOOPFORGE_BROWSER_RELEASE_IMAGE=ghcr.io/tencent/loopforge:browser-${LOOPFORGE_VERSION}
ENV LOOPFORGE_RELEASE_VERSION=${LOOPFORGE_RELEASE_VERSION} \
    LOOPFORGE_BROWSER_RELEASE_IMAGE=${LOOPFORGE_BROWSER_RELEASE_IMAGE}

# ---------------------------------------------------------------------------
# This repository's own files. Last on purpose: see "Layer order" at the top.
# .dockerignore is an allowlist, so a new file has to be added there as well.
# ---------------------------------------------------------------------------
# supervisord configuration: the platform and the one-shot seeding.
COPY supervisord.conf /etc/supervisor/supervisord.conf
# Translates upstream's `docker compose exec mysql` into the local client.
COPY seed/docker-access.sh /app/share/loopforge/scripts/docker-access.sh
COPY --chmod=755 seed/mysql /usr/local/lib/loopforge/mysql-shim/mysql
COPY --chmod=755 loopforge-mysql.sh /usr/local/bin/loopforge-mysql
COPY --chmod=755 loopforge-seed.sh /usr/local/bin/loopforge-seed
COPY --chmod=755 loopforge-server.sh /usr/local/bin/loopforge-server
COPY --chmod=755 loopforge-start.sh /usr/local/bin/loopforge-start

# Where this image comes from. Static on purpose: a label that changes with
# every build gives the image a new digest even when nothing in it changed,
# and every `docker compose pull` would then restart the container for nothing.
# io.loopforge.*: upstream's labels; its upgrade scripts read them.
LABEL org.opencontainers.image.title="LoopForge" \
      org.opencontainers.image.description="LoopForge platform built from Tencent/LoopForge, supervised by supervisord" \
      org.opencontainers.image.source="https://github.com/imlida/loopforge-docker" \
      org.opencontainers.image.version="${LOOPFORGE_VERSION}" \
      org.opencontainers.image.licenses="MIT" \
      io.loopforge.sandbox-catalog="inline" \
      io.loopforge.browser-image="${LOOPFORGE_BROWSER_RELEASE_IMAGE}"

EXPOSE 8080

# tini reaps zombies; loopforge-start checks the settings and execs
# supervisord. Sandboxes override the entrypoint, so none of this runs there.
ENTRYPOINT ["/usr/bin/tini", "--"]
CMD ["/usr/local/bin/loopforge-start"]
